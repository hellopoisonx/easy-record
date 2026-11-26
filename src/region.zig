const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Region = struct {
    x: i32,
    y: i32,
    w: u32,
    h: u32,
};

pub const StreamGeometry = struct {
    pos_x: i32 = 0,
    pos_y: i32 = 0,
    logical_w: u32 = 0,
    logical_h: u32 = 0,
    has_geometry: bool = false,
};

pub const CropRect = struct {
    x: u32,
    y: u32,
    w: u32,
    h: u32,
};

pub const Error = error{
    InvalidGeometry,
    SelectionCancelled,
    SlurpFailed,
    RegionOutsideStream,
};

/// Parses `"X,Y WxH"` (standard slurp/grim geometry format).
pub fn parseGeometry(raw: []const u8) Error!Region {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    const space = std.mem.indexOfScalar(u8, text, ' ') orelse return error.InvalidGeometry;
    const pos_part = text[0..space];
    const size_part = std.mem.trimStart(u8, text[space + 1 ..], " ");

    const comma = std.mem.indexOfScalar(u8, pos_part, ',') orelse return error.InvalidGeometry;
    const x_sep = std.mem.indexOfScalar(u8, size_part, 'x') orelse return error.InvalidGeometry;

    const x = std.fmt.parseInt(i32, pos_part[0..comma], 10) catch return error.InvalidGeometry;
    const y = std.fmt.parseInt(i32, pos_part[comma + 1 ..], 10) catch return error.InvalidGeometry;
    const w = std.fmt.parseInt(u32, size_part[0..x_sep], 10) catch return error.InvalidGeometry;
    const h = std.fmt.parseInt(u32, size_part[x_sep + 1 ..], 10) catch return error.InvalidGeometry;
    if (w == 0 or h == 0) return error.InvalidGeometry;

    return .{ .x = x, .y = y, .w = w, .h = h };
}

/// Lets the user drag a rectangle; `arena` keeps slurp's answer alive.
pub fn selectWithSlurp(arena: Allocator, io: Io) !Region {
    const result = try std.process.run(arena, io, .{
        .argv = &.{ "slurp", "-f", "%x,%y %wx%h" },
    });

    switch (result.term) {
        .exited => |code| {
            if (code == 1) return error.SelectionCancelled;
            if (code != 0) return error.SlurpFailed;
        },
        else => return error.SlurpFailed,
    }
    return parseGeometry(result.stdout);
}

/// Maps logical compositor coordinates into physical PipeWire buffer pixels,
/// clamped to the buffer bounds and aligned to even dimensions for yuv420p.
pub fn computeCrop(sel: Region, stream: StreamGeometry, buf_w: u32, buf_h: u32) Error!CropRect {
    if (buf_w < 2 or buf_h < 2) return error.RegionOutsideStream;

    const scale_x: f64 = if (stream.has_geometry and stream.logical_w > 0)
        @as(f64, @floatFromInt(buf_w)) / @as(f64, @floatFromInt(stream.logical_w))
    else
        1.0;
    const scale_y: f64 = if (stream.has_geometry and stream.logical_h > 0)
        @as(f64, @floatFromInt(buf_h)) / @as(f64, @floatFromInt(stream.logical_h))
    else
        1.0;

    const origin_x: i64 = if (stream.has_geometry) stream.pos_x else 0;
    const origin_y: i64 = if (stream.has_geometry) stream.pos_y else 0;

    const rx0 = @as(f64, @floatFromInt(@as(i64, sel.x) - origin_x)) * scale_x;
    const ry0 = @as(f64, @floatFromInt(@as(i64, sel.y) - origin_y)) * scale_y;
    const rx1 = @as(f64, @floatFromInt(@as(i64, sel.x) + @as(i64, sel.w) - origin_x)) * scale_x;
    const ry1 = @as(f64, @floatFromInt(@as(i64, sel.y) + @as(i64, sel.h) - origin_y)) * scale_y;

    const max_w: f64 = @floatFromInt(buf_w);
    const max_h: f64 = @floatFromInt(buf_h);

    const x0: u32 = @intFromFloat(@round(std.math.clamp(rx0, 0.0, max_w)));
    const y0: u32 = @intFromFloat(@round(std.math.clamp(ry0, 0.0, max_h)));
    const x1: u32 = @intFromFloat(@round(std.math.clamp(rx1, 0.0, max_w)));
    const y1: u32 = @intFromFloat(@round(std.math.clamp(ry1, 0.0, max_h)));

    if (x1 <= x0 or y1 <= y0) return error.RegionOutsideStream;

    const w = (x1 - x0) & ~@as(u32, 1);
    const h = (y1 - y0) & ~@as(u32, 1);
    if (w < 2 or h < 2) return error.RegionOutsideStream;

    return .{ .x = x0, .y = y0, .w = w, .h = h };
}

test "parseGeometry handles valid, negative, and invalid strings" {
    try std.testing.expectEqual(Region{ .x = 100, .y = 200, .w = 640, .h = 480 }, try parseGeometry("100,200 640x480\n"));
    try std.testing.expectEqual(Region{ .x = -1920, .y = 0, .w = 800, .h = 600 }, try parseGeometry("-1920,0 800x600"));
    try std.testing.expectError(error.InvalidGeometry, parseGeometry("100,200 0x480"));
    try std.testing.expectError(error.InvalidGeometry, parseGeometry("bad"));
}

test "computeCrop handles fractional HiDPI scaling and even alignment" {
    const stream = StreamGeometry{
        .pos_x = 0,
        .pos_y = 0,
        .logical_w = 1920,
        .logical_h = 1200,
        .has_geometry = true,
    };
    const crop = try computeCrop(.{ .x = 100, .y = 50, .w = 500, .h = 300 }, stream, 3072, 1920);
    try std.testing.expectEqual(CropRect{ .x = 160, .y = 80, .w = 800, .h = 480 }, crop);

    // Odd pixel dimensions round down to even for yuv420p.
    const odd = try computeCrop(.{ .x = 10, .y = 10, .w = 101, .h = 99 }, .{}, 1920, 1080);
    try std.testing.expectEqual(CropRect{ .x = 10, .y = 10, .w = 100, .h = 98 }, odd);
}

test "computeCrop maps negative monitor offsets and rejects outside regions" {
    const left_monitor = StreamGeometry{
        .pos_x = -1920,
        .pos_y = 0,
        .logical_w = 1920,
        .logical_h = 1080,
        .has_geometry = true,
    };
    const crop = try computeCrop(.{ .x = -1820, .y = 100, .w = 400, .h = 300 }, left_monitor, 1920, 1080);
    try std.testing.expectEqual(CropRect{ .x = 100, .y = 100, .w = 400, .h = 300 }, crop);

    try std.testing.expectError(
        error.RegionOutsideStream,
        computeCrop(.{ .x = 100, .y = 100, .w = 200, .h = 200 }, left_monitor, 1920, 1080),
    );
}
