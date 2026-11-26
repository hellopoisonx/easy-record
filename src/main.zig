const std = @import("std");
const encoder = @import("encoder.zig");
const portal = @import("portal.zig");
const region = @import("region.zig");
const tray = @import("tray.zig");

const PwCallbacks = extern struct {
    on_format: *const fn (?*anyopaque, c_uint, c_uint, c_uint) callconv(.c) bool,
    on_frame: *const fn (?*anyopaque, [*c]const u8, c_uint, c_uint) callconv(.c) bool,
};

extern "c" fn er_pw_run(pw_fd: c_int, node_id: u32, duration_sec: u32, cbs: PwCallbacks, userdata: ?*anyopaque) c_int;
extern "c" fn er_pw_poke_stop() void;
extern "c" fn er_pw_reset_stop() void;

/// Set by SIGINT/SIGTERM; the tray loop and the PipeWire stop timer both watch it.
var quit = std.atomic.Value(bool).init(false);

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    quit.store(true, .release);
    er_pw_poke_stop();
}

const Options = struct {
    geometry: ?[]const u8 = null,
    duration: u32 = 0,
    out: ?[]const u8 = null,
    dir: []const u8 = ".",
    tray: bool = false,
};

/// State shared with the PipeWire callbacks in pw_bridge.c.
const Capture = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    out: []const u8,
    selection: region.Region,
    geometry: region.StreamGeometry,
    crop: region.CropRect = undefined,
    encoder: ?encoder.Encoder = null,

    fn onFormat(userdata: ?*anyopaque, width: c_uint, height: c_uint, fmt: c_uint) callconv(.c) bool {
        const self: *Capture = @ptrCast(@alignCast(userdata.?));
        self.crop = region.computeCrop(self.selection, self.geometry, width, height) catch |err| {
            explain(err);
            return false;
        };
        // A renegotiated format would change the frame layout under the running encoder.
        if (self.encoder != null) return false;
        self.encoder = encoder.Encoder.start(self.io, self.arena, self.out, self.crop, @fromBackingInt(@intCast(fmt))) catch |err| {
            explain(err);
            return false;
        };
        return true;
    }

    fn onFrame(userdata: ?*anyopaque, data: [*c]const u8, stride: c_uint, size: c_uint) callconv(.c) bool {
        const self: *Capture = @ptrCast(@alignCast(userdata.?));
        const enc = &(self.encoder orelse return true);
        const plane: []const u8 = data[0..size];
        enc.write(plane, stride) catch |err| {
            explain(err);
            return false;
        };
        return true;
    }
};

pub fn main(init: std.process.Init) !u8 {
    installSignalHandlers();
    return run(init) catch |err| {
        explain(err);
        return 1;
    };
}

fn installSignalHandlers() void {
    const stop: std.posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(std.posix.SIG.INT, &stop, null);
    std.posix.sigaction(std.posix.SIG.TERM, &stop, null);
    // If ffmpeg dies first, the write to its stdin must fail instead of killing us.
    const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(std.posix.SIG.PIPE, &ignore, null);
}

fn run(init: std.process.Init) !u8 {
    const io = init.io;
    var opts = Options{};
    var args = std.process.Args.iterate(init.minimal.args);
    _ = args.skip();
    while (args.next()) |flag| {
        if (std.mem.eql(u8, flag, "--tray")) {
            opts.tray = true;
            continue;
        }
        const value = args.next() orelse return error.Usage;
        if (std.mem.eql(u8, flag, "-g")) {
            opts.geometry = value;
        } else if (std.mem.eql(u8, flag, "-d")) {
            opts.dir = value;
        } else if (std.mem.eql(u8, flag, "-t")) {
            opts.duration = std.fmt.parseInt(u32, value, 10) catch return error.Usage;
        } else if (std.mem.eql(u8, flag, "-o")) {
            opts.out = value;
        } else {
            return error.Usage;
        }
    }
    // Tray recordings name their own files, so an explicit file only fits one-shot mode.
    if (opts.tray and opts.out != null) return error.Usage;

    std.Io.Dir.cwd().createDirPath(io, opts.dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };

    if (opts.tray) return runTray(init, opts);

    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    try record(io, arena.allocator(), opts);
    return 0;
}

fn runTray(init: std.process.Init, opts: Options) !u8 {
    var recorder = Recorder{ .io = init.io, .gpa = init.gpa, .opts = opts };
    const server = try tray.Server.open(init.gpa, init.io, .{
        .ctx = &recorder,
        .toggle = hookToggle,
        .start = hookStart,
        .stop = hookStop,
        .busy = hookBusy,
    }, &quit);
    defer server.close();

    try server.run();
    recorder.stop();
    recorder.join();
    return 0;
}

fn record(io: std.Io, arena: std.mem.Allocator, opts: Options) !void {
    er_pw_reset_stop();

    const selection = if (opts.geometry) |g|
        try region.parseGeometry(g)
    else
        region.selectWithSlurp(arena, io) catch |err| switch (err) {
            error.SelectionCancelled => return,
            else => return err,
        };

    const file = opts.out orelse blk: {
        const name = try arena.print("record-{d}.mp4", .{
            @divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s),
        });
        break :blk try std.fs.path.join(arena, &.{ opts.dir, name });
    };
    std.debug.print("easy-record: recording {s}\n", .{file});

    var session = try portal.Session.open();
    defer session.close();
    try session.create();
    try session.selectSources();
    const stream = try session.start();
    const pw_fd = try session.openPipeWire();

    var capture = Capture{ .io = io, .arena = arena, .out = file, .selection = selection, .geometry = stream.geometry };
    const rc = er_pw_run(pw_fd, stream.node_id, opts.duration, .{ .on_format = Capture.onFormat, .on_frame = Capture.onFrame }, &capture);
    if (rc <= -10) explain(error.PipeWireInitFailed);

    if (capture.encoder) |*enc| {
        enc.flush() catch {};
        try enc.finish();
        std.debug.print("easy-record: saved {s}\n", .{file});
    }
    if (rc != 0) return error.CaptureFailed;
}

/// Starts each recording on its own thread so the tray keeps answering D-Bus.
const Recorder = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    opts: Options,
    state: std.atomic.Value(u32) = .init(0),
    thread: ?std.Thread = null,

    fn busy(r: *Recorder) bool {
        return r.state.load(.acquire) != 0;
    }

    fn toggle(r: *Recorder) void {
        if (r.busy()) r.stop() else r.start();
    }

    fn start(r: *Recorder) void {
        if (r.busy()) return;
        r.state.store(1, .release);
        r.thread = std.Thread.spawn(.{}, Recorder.work, .{r}) catch |err| {
            r.state.store(0, .release);
            explain(err);
            return;
        };
    }

    fn stop(r: *Recorder) void {
        if (r.busy()) er_pw_poke_stop();
    }

    fn join(r: *Recorder) void {
        if (r.thread) |t| {
            t.join();
            r.thread = null;
        }
    }

    fn work(r: *Recorder) void {
        defer r.state.store(0, .release);
        var arena = std.heap.ArenaAllocator.init(r.gpa);
        defer arena.deinit();
        record(r.io, arena.allocator(), r.opts) catch |err| explain(err);
    }
};

fn asRecorder(ctx: *anyopaque) *Recorder {
    return @ptrCast(@alignCast(ctx));
}

fn hookToggle(ctx: *anyopaque) void {
    asRecorder(ctx).toggle();
}

fn hookStart(ctx: *anyopaque) void {
    asRecorder(ctx).start();
}

fn hookStop(ctx: *anyopaque) void {
    asRecorder(ctx).stop();
}

fn hookBusy(ctx: *anyopaque) bool {
    return asRecorder(ctx).busy();
}

fn explain(err: anyerror) void {
    const reason: []const u8 = switch (err) {
        error.Usage => "usage: easy-record [--tray] [-g \"X,Y WxH\"] [-d DIR] [-t SECONDS] [-o FILE.mp4]; Ctrl-C stops",
        error.InvalidGeometry => "geometry must look like \"X,Y WxH\"",
        error.SlurpFailed => "slurp failed (is it installed?)",
        error.FileNotFound => "ffmpeg not found in PATH",
        error.NoSessionBus => "cannot connect to the user D-Bus session",
        error.RegionOutsideStream => "selection is outside the captured output",
        error.TruncatedFrame => "captured frame is smaller than the selected region",
        error.PipeWireInitFailed => "cannot open the PipeWire remote",
        error.EncoderFailed => "ffmpeg failed; recording is incomplete",
        error.CaptureFailed => "capture failed",
        else => @errorName(err),
    };
    std.debug.print("easy-record: {s}\n", .{reason});
}

test {
    _ = encoder;
    _ = portal;
    _ = region;
    _ = tray;
}
