#define _POSIX_C_SOURCE 200809L

#include <pipewire/pipewire.h>
#include <spa/buffer/buffer.h>
#include <spa/param/video/format-utils.h>
#include <spa/param/video/raw.h>
#include <spa/pod/builder.h>

#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <time.h>
#include <unistd.h>

enum er_pixel_format {
    ER_FMT_UNKNOWN = 0,
    ER_FMT_BGRX = 1,
    ER_FMT_BGRA = 2,
    ER_FMT_RGBX = 3,
    ER_FMT_RGBA = 4,
};

typedef struct er_pw_callbacks {
    bool (*on_format)(void *userdata, uint32_t width, uint32_t height, uint32_t format);
    bool (*on_frame)(void *userdata, const uint8_t *data, uint32_t stride, uint32_t size);
} er_pw_callbacks;

typedef struct er_pw_ctx {
    struct pw_main_loop *loop;
    struct pw_stream *stream;
    struct spa_hook core_listener;
    struct spa_hook stream_listener;
    struct spa_source *timer;
    struct spa_source *stop_timer;
    er_pw_callbacks cbs;
    void *userdata;
    uint32_t width;
    uint32_t height;
    uint32_t format;
    uint32_t duration_sec;
    bool format_ready;
    int exit_code;
} er_pw_ctx;

static uint32_t map_spa_format(uint32_t spa_fmt) {
    switch (spa_fmt) {
    case SPA_VIDEO_FORMAT_BGRx: return ER_FMT_BGRX;
    case SPA_VIDEO_FORMAT_BGRA: return ER_FMT_BGRA;
    case SPA_VIDEO_FORMAT_RGBx: return ER_FMT_RGBX;
    case SPA_VIDEO_FORMAT_RGBA: return ER_FMT_RGBA;
    default: return ER_FMT_UNKNOWN;
    }
}

static atomic_int stop_requested;

/* Called from the Zig side, including from its signal handler: only touches a lock-free atomic. */
void er_pw_poke_stop(void) { atomic_store_explicit(&stop_requested, 1, memory_order_relaxed); }
void er_pw_reset_stop(void) { atomic_store_explicit(&stop_requested, 0, memory_order_relaxed); }

/* A static screen may stop delivering frames, so poll the flag on a timer as well. */
static void on_stop_timer(void *userdata, uint64_t expirations) {
    (void)expirations;
    er_pw_ctx *ctx = userdata;
    if (atomic_load_explicit(&stop_requested, memory_order_relaxed)) pw_main_loop_quit(ctx->loop);
}

static void on_timer(void *userdata, uint64_t expirations) {
    (void)expirations;
    er_pw_ctx *ctx = userdata;
    pw_main_loop_quit(ctx->loop);
}

static void on_core_error(void *userdata, uint32_t id, int seq, int res, const char *message) {
    (void)seq;
    er_pw_ctx *ctx = userdata;
    if (id == PW_ID_CORE) {
        fprintf(stderr, "pipewire core error (%d): %s\n", res, message ? message : "unknown");
        ctx->exit_code = -1;
        pw_main_loop_quit(ctx->loop);
    }
}

static void on_stream_state_changed(
    void *userdata,
    enum pw_stream_state old,
    enum pw_stream_state state,
    const char *error
) {
    er_pw_ctx *ctx = userdata;
    if (state == PW_STREAM_STATE_ERROR) {
        fprintf(stderr, "pipewire stream error: %s\n", error ? error : "unknown");
        ctx->exit_code = -1;
        pw_main_loop_quit(ctx->loop);
    } else if (state == PW_STREAM_STATE_UNCONNECTED && old != PW_STREAM_STATE_UNCONNECTED) {
        pw_main_loop_quit(ctx->loop);
    }
}

static void on_stream_param_changed(void *userdata, uint32_t id, const struct spa_pod *param) {
    er_pw_ctx *ctx = userdata;
    if (param == NULL || id != SPA_PARAM_Format) return;

    struct spa_video_info info = {0};
    if (spa_format_parse(param, &info.media_type, &info.media_subtype) < 0) return;
    if (info.media_type != SPA_MEDIA_TYPE_video || info.media_subtype != SPA_MEDIA_SUBTYPE_raw) return;
    if (spa_format_video_raw_parse(param, &info.info.raw) < 0) return;

    uint32_t fmt = map_spa_format(info.info.raw.format);
    if (fmt == ER_FMT_UNKNOWN) {
        fprintf(stderr, "unsupported pipewire pixel format: %u\n", info.info.raw.format);
        ctx->exit_code = -2;
        pw_main_loop_quit(ctx->loop);
        return;
    }

    // Re-assert the fixated format and ask for CPU-mappable SHM/MemFd buffers, so frames can be
    // cropped directly without an EGL/DMA-BUF import path.
    uint8_t pod_buf[512];
    struct spa_pod_builder b = SPA_POD_BUILDER_INIT(pod_buf, sizeof(pod_buf));
    const struct spa_pod *params[2];
    params[0] = spa_format_video_raw_build(&b, SPA_PARAM_Format, &info.info.raw);
    params[1] = spa_pod_builder_add_object(
        &b,
        SPA_TYPE_OBJECT_ParamBuffers, SPA_PARAM_Buffers,
        SPA_PARAM_BUFFERS_buffers, SPA_POD_CHOICE_RANGE_Int(8, 1, 16),
        SPA_PARAM_BUFFERS_blocks, SPA_POD_Int(1),
        SPA_PARAM_BUFFERS_dataType, SPA_POD_CHOICE_FLAGS_Int(
            (1 << SPA_DATA_MemPtr) | (1 << SPA_DATA_MemFd)
        )
    );
    pw_stream_update_params(ctx->stream, params, 2);

    ctx->width = info.info.raw.size.width;
    ctx->height = info.info.raw.size.height;
    ctx->format = fmt;
    ctx->format_ready = true;

    if (!ctx->cbs.on_format(ctx->userdata, ctx->width, ctx->height, ctx->format)) {
        ctx->exit_code = -3;
        pw_main_loop_quit(ctx->loop);
        return;
    }
}

static void on_stream_process(void *userdata) {
    er_pw_ctx *ctx = userdata;
    if (atomic_load_explicit(&stop_requested, memory_order_relaxed)) {
        pw_main_loop_quit(ctx->loop);
        return;
    }
    struct pw_buffer *b = NULL;
    struct pw_buffer *next;

    // Drain backlog so we always encode the newest compositor frame.
    while ((next = pw_stream_dequeue_buffer(ctx->stream)) != NULL) {
        if (b != NULL) pw_stream_queue_buffer(ctx->stream, b);
        b = next;
    }
    if (b == NULL) return;

    struct spa_buffer *buf = b->buffer;
    if (ctx->format_ready && buf->n_datas > 0) {
        struct spa_data *d = &buf->datas[0];
        if (d->data != NULL && d->chunk != NULL && d->chunk->size > 0 &&
            !(d->chunk->flags & SPA_CHUNK_FLAG_CORRUPTED)) {
            uint32_t offset = d->chunk->offset;
            uint32_t size = d->chunk->size;
            uint32_t stride = d->chunk->stride > 0 ? (uint32_t)d->chunk->stride : ctx->width * 4;
            if (offset <= d->maxsize && size <= d->maxsize - offset) {
                const uint8_t *pixels = (const uint8_t *)d->data + offset;
                if (!ctx->cbs.on_frame(ctx->userdata, pixels, stride, size)) {
                    ctx->exit_code = -4;
                    pw_main_loop_quit(ctx->loop);
                }
            }
        }
    }

    pw_stream_queue_buffer(ctx->stream, b);
}

static const struct pw_core_events core_events = {
    PW_VERSION_CORE_EVENTS,
    .error = on_core_error,
};

static const struct pw_stream_events stream_events = {
    PW_VERSION_STREAM_EVENTS,
    .state_changed = on_stream_state_changed,
    .param_changed = on_stream_param_changed,
    .process = on_stream_process,
};

int er_pw_run(int pw_fd, uint32_t node_id, uint32_t duration_sec, er_pw_callbacks cbs, void *userdata) {
    pw_init(NULL, NULL);

    er_pw_ctx ctx = {
        .cbs = cbs,
        .userdata = userdata,
        .duration_sec = duration_sec,
        .exit_code = 0,
    };

    ctx.loop = pw_main_loop_new(NULL);
    if (!ctx.loop) {
        close(pw_fd);
        pw_deinit();
        return -10;
    }

    struct pw_loop *pw_loop = pw_main_loop_get_loop(ctx.loop);
    struct pw_context *pw_ctx = pw_context_new(pw_loop, NULL, 0);
    if (!pw_ctx) {
        close(pw_fd);
        pw_main_loop_destroy(ctx.loop);
        pw_deinit();
        return -11;
    }

    // pw_context_connect_fd takes ownership of pw_fd on success.
    struct pw_core *core = pw_context_connect_fd(pw_ctx, pw_fd, NULL, 0);
    if (!core) {
        close(pw_fd);
        pw_context_destroy(pw_ctx);
        pw_main_loop_destroy(ctx.loop);
        pw_deinit();
        return -12;
    }
    pw_core_add_listener(core, &ctx.core_listener, &core_events, &ctx);

    struct pw_properties *props = pw_properties_new(
        PW_KEY_MEDIA_TYPE, "Video",
        PW_KEY_MEDIA_CATEGORY, "Capture",
        PW_KEY_MEDIA_ROLE, "Screen",
        NULL
    );
    ctx.stream = pw_stream_new(core, "easy-record", props);
    if (!ctx.stream) {
        pw_core_disconnect(core);
        pw_context_destroy(pw_ctx);
        pw_main_loop_destroy(ctx.loop);
        pw_deinit();
        return -13;
    }
    pw_stream_add_listener(ctx.stream, &ctx.stream_listener, &stream_events, &ctx);

    ctx.stop_timer = pw_loop_add_timer(pw_loop, on_stop_timer, &ctx);
    if (ctx.stop_timer != NULL) {
        struct timespec tick = { .tv_nsec = 100 * 1000 * 1000 };
        pw_loop_update_timer(pw_loop, ctx.stop_timer, &tick, &tick, false);
    }
    if (duration_sec > 0) {
        ctx.timer = pw_loop_add_timer(pw_loop, on_timer, &ctx);
    }

    uint8_t pod_buf[1024];
    struct spa_pod_builder b = SPA_POD_BUILDER_INIT(pod_buf, sizeof(pod_buf));
    const struct spa_pod *params[2];
    params[0] = spa_pod_builder_add_object(
        &b,
        SPA_TYPE_OBJECT_Format, SPA_PARAM_EnumFormat,
        SPA_FORMAT_mediaType, SPA_POD_Id(SPA_MEDIA_TYPE_video),
        SPA_FORMAT_mediaSubtype, SPA_POD_Id(SPA_MEDIA_SUBTYPE_raw),
        SPA_FORMAT_VIDEO_format, SPA_POD_CHOICE_ENUM_Id(
            4,
            SPA_VIDEO_FORMAT_BGRx,
            SPA_VIDEO_FORMAT_BGRA,
            SPA_VIDEO_FORMAT_RGBx,
            SPA_VIDEO_FORMAT_RGBA
        ),
        SPA_FORMAT_VIDEO_size, SPA_POD_CHOICE_RANGE_Rectangle(
            &SPA_RECTANGLE(1920, 1080),
            &SPA_RECTANGLE(1, 1),
            &SPA_RECTANGLE(8192, 8192)
        ),
        SPA_FORMAT_VIDEO_framerate, SPA_POD_CHOICE_RANGE_Fraction(
            &SPA_FRACTION(60, 1),
            &SPA_FRACTION(0, 1),
            &SPA_FRACTION(144, 1)
        )
    );
    // The data type must be known at connect time, or the producer may pick DMA-BUF.
    params[1] = spa_pod_builder_add_object(
        &b,
        SPA_TYPE_OBJECT_ParamBuffers, SPA_PARAM_Buffers,
        SPA_PARAM_BUFFERS_dataType, SPA_POD_CHOICE_FLAGS_Int(
            (1 << SPA_DATA_MemPtr) | (1 << SPA_DATA_MemFd)
        )
    );

    if (pw_stream_connect(
            ctx.stream,
            PW_DIRECTION_INPUT,
            node_id,
            PW_STREAM_FLAG_AUTOCONNECT | PW_STREAM_FLAG_MAP_BUFFERS,
            params,
            2
        ) < 0) {
        ctx.exit_code = -14;
    } else {
        if (ctx.timer != NULL) {
            struct timespec val = { .tv_sec = (time_t)duration_sec, .tv_nsec = 0 };
            pw_loop_update_timer(pw_loop, ctx.timer, &val, NULL, false);
        }
        pw_main_loop_run(ctx.loop);
    }

    pw_stream_destroy(ctx.stream);
    pw_core_disconnect(core);
    pw_context_destroy(pw_ctx);
    pw_main_loop_destroy(ctx.loop);
    pw_deinit();
    return ctx.exit_code;
}
