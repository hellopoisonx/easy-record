const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const region = @import("region.zig");

/// CPU-accessible pixel formats negotiated by pw_bridge.c (ER_FMT_*).
pub const PixelFormat = enum(u32) { bgrx = 1, bgra = 2, rgbx = 3, rgba = 4 };

/// Copies a 4-bytes-per-pixel `crop` out of a strided frame into `frame`.
pub fn pack(frame: []u8, data: []const u8, src_stride: usize, crop: region.CropRect) !void {
    const row: usize = @as(usize, crop.w) * 4;
    const top: usize = @as(usize, crop.y) * src_stride + @as(usize, crop.x) * 4;
    if (top + (@as(usize, crop.h) - 1) * src_stride + row > data.len) return error.TruncatedFrame;

    for (0..crop.h) |y| {
        @memcpy(frame[y * row ..][0..row], data[top + y * src_stride ..][0..row]);
    }
}

/// Feeds cropped raw frames to an `ffmpeg` child, which owns encoding and muxing.
pub const Encoder = struct {
    child: std.process.Child,
    io: Io,
    /// Packed newest frame, kept so it can be re-sent when recording stops.
    frame: []u8,
    crop: region.CropRect,
    frames: u64 = 0,

    pub fn start(io: Io, arena: Allocator, out: []const u8, crop: region.CropRect, fmt: PixelFormat) !Encoder {
        const pixel_format: []const u8 = switch (fmt) {
            .bgrx => "bgr0",
            .bgra => "bgra",
            .rgbx => "rgb0",
            .rgba => "rgba",
        };
        var child = try std.process.spawn(io, .{
            .argv = &.{
                "ffmpeg",                                        "-loglevel",                    "error",
                "-y",                                            "-f",                           "rawvideo",
                "-pixel_format",                                 pixel_format,                   "-video_size",
                try arena.print("{d}x{d}", .{ crop.w, crop.h }),
                // Frames arrive on compositor damage, so wall-clock VFR keeps real timing.
                "-use_wallclock_as_timestamps", "1",
                "-i",                                            "pipe:0",                       "-an",
                "-vf",                                           "setpts=PTS-STARTPTS",          "-c:v",
                "libx264",                                       "-preset",                      "ultrafast",
                "-pix_fmt",                                      "yuv420p",                      "-fps_mode",
                "vfr",                                           out,
            },
            .stdin = .pipe,
            // Own process group: Ctrl-C reaches only us, so ffmpeg gets EOF and finalizes the file.
            .pgid = 0,
        });
        errdefer child.kill(io);
        return .{
            .child = child,
            .io = io,
            .frame = try arena.alloc(u8, @as(usize, crop.w) * crop.h * 4),
            .crop = crop,
        };
    }

    pub fn write(self: *Encoder, data: []const u8, src_stride: u32) !void {
        try pack(self.frame, data, src_stride, self.crop);
        try self.send();
    }

    /// Re-sends the last frame so the final static period keeps its real duration.
    pub fn flush(self: *Encoder) !void {
        if (self.frames > 0) try self.send();
    }

    /// EOF lets ffmpeg write the trailer; killing it would leave a broken file.
    pub fn finish(self: *Encoder) !void {
        self.child.stdin.?.close(self.io);
        self.child.stdin = null;
        if (!(try self.child.wait(self.io)).success()) return error.EncoderFailed;
    }

    fn send(self: *Encoder) !void {
        try Io.File.writeStreamingAll(self.child.stdin.?, self.io, self.frame);
        self.frames += 1;
    }
};

test "pack crops a strided frame and rejects a truncated buffer" {
    // 4x3 pixels, 4 bytes each; every byte of a pixel holds the pixel's index.
    var data: [12 * 4]u8 = undefined;
    for (&data, 0..) |*p, i| p.* = @truncate(i / 4);
    var frame: [2 * 2 * 4]u8 = undefined;
    const crop = region.CropRect{ .x = 1, .y = 1, .w = 2, .h = 2 };

    try pack(&frame, &data, 4 * 4, crop);
    const expected = [_]u8{ 5, 5, 5, 5, 6, 6, 6, 6, 9, 9, 9, 9, 10, 10, 10, 10 };
    try std.testing.expectEqualSlices(u8, &expected, &frame);
    // The crop ends at byte 44 of the frame.
    try std.testing.expectError(error.TruncatedFrame, pack(&frame, data[0..43], 4 * 4, crop));
}
