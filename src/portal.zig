//! Minimal org.freedesktop.portal.ScreenCast client over sd-bus.
//! Zig 0.17 has no @cImport, so the libsystemd symbols used here are declared by hand.
//! The bus primitives here are also reused by tray.zig.

const std = @import("std");
const region = @import("region.zig");

pub const portal_name = "org.freedesktop.portal.Desktop";
const portal_path = "/org/freedesktop/portal/desktop";
const screencast_iface = "org.freedesktop.portal.ScreenCast";
const request_prefix = "/org/freedesktop/portal/desktop/request/";
const request_iface = "org.freedesktop.portal.Request";

pub const Bus = opaque {};
pub const Message = opaque {};

pub const BusError = extern struct {
    name: ?[*:0]const u8,
    message: ?[*:0]const u8,
    need_free: c_int,
};

const Method = enum { CreateSession, SelectSources, Start };

pub extern "c" fn sd_bus_open_user(ret: *?*Bus) c_int;
pub extern "c" fn sd_bus_flush_close_unref(bus: *Bus) ?*Bus;
pub extern "c" fn sd_bus_get_unique_name(bus: *Bus, ret: *[*:0]const u8) c_int;
pub extern "c" fn sd_bus_call(bus: *Bus, m: *Message, usec: u64, ret_error: *BusError, ret_reply: *?*Message) c_int;
pub extern "c" fn sd_bus_process(bus: *Bus, ret: *?*Message) c_int;
pub extern "c" fn sd_bus_wait(bus: *Bus, timeout_usec: u64) c_int;
pub extern "c" fn sd_bus_error_free(e: *BusError) void;
extern "c" fn sd_bus_match_signal(bus: *Bus, ret_slot: ?*?*anyopaque, sender: [*:0]const u8, path: [*:0]const u8, interface: [*:0]const u8, member: [*:0]const u8, callback: *const fn (*Message, ?*anyopaque, *BusError) callconv(.c) c_int, userdata: ?*anyopaque) c_int;
extern "c" fn sd_bus_slot_unref(slot: *anyopaque) ?*anyopaque;
pub extern "c" fn sd_bus_message_new_method_call(bus: *Bus, ret: *?*Message, destination: [*:0]const u8, path: [*:0]const u8, interface: [*:0]const u8, member: [*:0]const u8) c_int;
pub extern "c" fn sd_bus_message_ref(m: *Message) *Message;
pub extern "c" fn sd_bus_message_unref(m: *Message) ?*Message;
pub extern "c" fn sd_bus_message_append_basic(m: *Message, t: c_char, p: *const anyopaque) c_int;
pub extern "c" fn sd_bus_message_read_basic(m: *Message, t: c_char, ret: *anyopaque) c_int;
extern "c" fn sd_bus_message_peek_type(m: *Message, ret_type: *c_char, ret_contents: *?[*:0]const u8) c_int;
pub extern "c" fn sd_bus_message_enter_container(m: *Message, t: c_char, contents: [*:0]const u8) c_int;
pub extern "c" fn sd_bus_message_exit_container(m: *Message) c_int;
pub extern "c" fn sd_bus_message_open_container(m: *Message, t: c_char, contents: [*:0]const u8) c_int;
pub extern "c" fn sd_bus_message_close_container(m: *Message) c_int;
extern "c" fn sd_bus_message_skip(m: *Message, types: [*:0]const u8) c_int;

pub fn check(r: c_int) !void {
    if (r < 0) return error.BusFailed;
}

/// Unlike the append side, sd_bus_message_enter_container returns 0 at the end of a container.
pub fn enter(m: *Message, t: c_char, contents: [*:0]const u8) !void {
    if (sd_bus_message_enter_container(m, t, contents) <= 0) return error.BadReply;
}

fn str(p: ?[*:0]const u8, fallback: []const u8) []const u8 {
    return if (p) |v| std.mem.span(v) else fallback;
}

const Pending = struct { response: ?*Message = null };

fn onResponse(m: *Message, userdata: ?*anyopaque, ret_error: *BusError) callconv(.c) c_int {
    _ = ret_error;
    const pending: *Pending = @ptrCast(@alignCast(userdata.?));
    // Signal messages are only borrowed for the callback, so keep our own reference.
    pending.response = sd_bus_message_ref(m);
    return 0;
}

const Entry = struct { key: [*:0]const u8, sig: [*:0]const u8 };

/// Read cursor over one `a{sv}` value.
const Dict = struct {
    m: *Message,

    fn open(m: *Message) !Dict {
        try enter(m, 'a', "{sv}");
        return .{ .m = m };
    }

    fn close(self: Dict) void {
        _ = sd_bus_message_exit_container(self.m);
    }

    /// Next entry, with the cursor parked on its unread variant. Null once exhausted.
    fn next(self: *Dict) !?Entry {
        var t: c_char = 0;
        var sig: ?[*:0]const u8 = null;
        if (sd_bus_message_peek_type(self.m, &t, &sig) <= 0) return null;
        if (t != 'e') return error.BadReply;
        try enter(self.m, 'e', "sv");
        var key: [*:0]const u8 = undefined;
        if (sd_bus_message_read_basic(self.m, 's', @ptrCast(&key)) <= 0) return error.BadReply;
        if (sd_bus_message_peek_type(self.m, &t, &sig) <= 0 or t != 'v') return error.BadReply;
        return .{ .key = key, .sig = sig.? };
    }

    /// Leaves the current entry, skipping a variant the caller did not read.
    fn end(self: Dict) void {
        var t: c_char = 0;
        var sig: ?[*:0]const u8 = null;
        if (sd_bus_message_peek_type(self.m, &t, &sig) > 0 and t == 'v') _ = sd_bus_message_skip(self.m, "v");
        _ = sd_bus_message_exit_container(self.m);
    }

    /// String or object-path variant; the result is borrowed from the message.
    fn readString(self: Dict, e: Entry) ![*:0]const u8 {
        if (e.sig[0] != 's' and e.sig[0] != 'o') return error.BadReply;
        try enter(self.m, 'v', e.sig);
        defer _ = sd_bus_message_exit_container(self.m);
        var v: [*:0]const u8 = undefined;
        if (sd_bus_message_read_basic(self.m, @intCast(e.sig[0]), @ptrCast(&v)) <= 0) return error.BadReply;
        return v;
    }

    fn readPair(self: Dict, e: Entry) ![2]i32 {
        var v: [2]i32 = .{ 0, 0 };
        try enter(self.m, 'v', e.sig);
        defer _ = sd_bus_message_exit_container(self.m);
        try enter(self.m, 'r', "ii");
        defer _ = sd_bus_message_exit_container(self.m);
        if (sd_bus_message_read_basic(self.m, 'i', &v[0]) <= 0 or sd_bus_message_read_basic(self.m, 'i', &v[1]) <= 0) return error.BadReply;
        return v;
    }
};

/// Appends one `{key: <t> value}` entry to an open `a{sv}` container.
pub fn put(m: *Message, key: [*:0]const u8, t: c_char, value: *const anyopaque) !void {
    try check(sd_bus_message_open_container(m, 'e', "sv"));
    defer _ = sd_bus_message_close_container(m);
    try check(sd_bus_message_append_basic(m, 's', key));
    const sig = [1:0]u8{@intCast(t)};
    try check(sd_bus_message_open_container(m, 'v', &sig));
    defer _ = sd_bus_message_close_container(m);
    try check(sd_bus_message_append_basic(m, t, value));
}

/// `<request_prefix><unique sender name without ':' and with '_' for '.'>/<token>`
fn requestPath(buf: []u8, sender: []const u8, token: []const u8) ![:0]u8 {
    if (buf.len < request_prefix.len + sender.len + 1 + token.len + 1) return error.NameTooLong;
    @memcpy(buf[0..request_prefix.len], request_prefix);
    var n = request_prefix.len;
    for (sender) |ch| {
        if (ch == ':') continue;
        buf[n] = if (ch == '.') '_' else ch;
        n += 1;
    }
    buf[n] = '/';
    n += 1;
    @memcpy(buf[n .. n + token.len], token);
    n += token.len;
    buf[n] = 0;
    return buf[0..n :0];
}

pub const Stream = struct {
    node_id: u32,
    geometry: region.StreamGeometry = .{},
};

pub const Session = struct {
    bus: *Bus,
    sender: [*:0]const u8,
    /// Borrowed from `reply`, which therefore outlives the session.
    handle: ?[*:0]const u8 = null,
    reply: ?*Message = null,
    requests: u32 = 0,

    pub fn open() !Session {
        var bus: ?*Bus = null;
        if (sd_bus_open_user(&bus) < 0) return error.NoSessionBus;
        errdefer _ = sd_bus_flush_close_unref(bus.?);
        var sender: [*:0]const u8 = undefined;
        if (sd_bus_get_unique_name(bus.?, &sender) < 0) return error.NoSessionBus;
        return .{ .bus = bus.?, .sender = sender };
    }

    pub fn create(s: *Session) !void {
        s.reply = try s.call(.CreateSession);
        var dict = try Dict.open(s.reply.?);
        defer dict.close();
        while (try dict.next()) |e| {
            defer dict.end();
            if (std.mem.eql(u8, std.mem.span(e.key), "session_handle")) s.handle = try dict.readString(e);
        }
        if (s.handle == null) return error.BadReply;
    }

    /// Exactly one monitor with the cursor embedded.
    pub fn selectSources(s: *Session) !void {
        const reply = try s.call(.SelectSources);
        _ = sd_bus_message_unref(reply);
    }

    pub fn start(s: *Session) !Stream {
        const reply = try s.call(.Start);
        defer _ = sd_bus_message_unref(reply);
        var stream = Stream{ .node_id = 0 };
        var streams = try Dict.open(reply);
        defer streams.close();
        while (try streams.next()) |e| {
            defer streams.end();
            if (!std.mem.eql(u8, std.mem.span(e.key), "streams")) continue;

            // a(ua{sv}); one monitor was requested, so only the first entry is read.
            var t: c_char = 0;
            var sig: ?[*:0]const u8 = null;
            try enter(reply, 'v', e.sig);
            defer _ = sd_bus_message_exit_container(reply);
            try enter(reply, 'a', "(ua{sv})");
            defer _ = sd_bus_message_exit_container(reply);
            if (sd_bus_message_peek_type(reply, &t, &sig) <= 0) return error.BadReply;
            try enter(reply, 'r', "ua{sv}");
            defer _ = sd_bus_message_exit_container(reply);
            if (sd_bus_message_read_basic(reply, 'u', &stream.node_id) <= 0) return error.BadReply;

            var props = try Dict.open(reply);
            defer props.close();
            while (try props.next()) |p| {
                defer props.end();
                const key = std.mem.span(p.key);
                if (std.mem.eql(u8, key, "position")) {
                    const v = try props.readPair(p);
                    stream.geometry.pos_x = v[0];
                    stream.geometry.pos_y = v[1];
                } else if (std.mem.eql(u8, key, "size")) {
                    const v = try props.readPair(p);
                    stream.geometry.logical_w = @intCast(v[0]);
                    stream.geometry.logical_h = @intCast(v[1]);
                    stream.geometry.has_geometry = true;
                }
            }
        }
        if (stream.node_id == 0) return error.BadReply;
        return stream;
    }

    /// PipeWire socket to the portal's remote; owned by the caller.
    pub fn openPipeWire(s: *Session) !std.posix.fd_t {
        const m = try s.newCall(portal_path, screencast_iface, "OpenPipeWireRemote");
        defer _ = sd_bus_message_unref(m);
        const handle = s.handle.?;
        try check(sd_bus_message_append_basic(m, 'o', handle));
        try check(sd_bus_message_open_container(m, 'a', "{sv}"));
        try check(sd_bus_message_close_container(m));

        const reply = try s.transact(m);
        defer _ = sd_bus_message_unref(reply);
        var fd: c_int = -1;
        if (sd_bus_message_read_basic(reply, 'h', &fd) <= 0) return error.BadReply;
        // The fd belongs to `reply`; make a copy that outlives it.
        const owned = std.c.fcntl(fd, @intCast(std.os.linux.F.DUPFD_CLOEXEC), @as(c_int, 0));
        if (owned < 0) return error.FdDupFailed;
        return @intCast(owned);
    }

    pub fn close(s: *Session) void {
        if (s.handle) |h| {
            if (s.newCall(h, "org.freedesktop.portal.Session", "Close")) |m| {
                defer _ = sd_bus_message_unref(m);
                if (s.transact(m)) |reply| _ = sd_bus_message_unref(reply) else |_| {}
            } else |_| {}
        }
        if (s.reply) |r| _ = sd_bus_message_unref(r);
        _ = sd_bus_flush_close_unref(s.bus);
    }

    fn newCall(s: *Session, object_path: [*:0]const u8, iface: [*:0]const u8, member: [*:0]const u8) !*Message {
        var m: ?*Message = null;
        try check(sd_bus_message_new_method_call(s.bus, &m, portal_name, object_path, iface, member));
        return m.?;
    }

    /// Sends `m` and returns its reply; the caller owns both.
    fn transact(s: *Session, m: *Message) !*Message {
        var err = BusError{ .name = null, .message = null, .need_free = 0 };
        defer sd_bus_error_free(&err);
        var reply: ?*Message = null;
        if (sd_bus_call(s.bus, m, 0, &err, &reply) < 0) {
            std.debug.print("easy-record: D-Bus call failed: {s} {s}\n", .{ str(err.name, "?"), str(err.message, "") });
            return error.BusFailed;
        }
        return reply.?;
    }

    /// Runs a request-style method and returns its `Response` signal, owned by the caller.
    fn call(s: *Session, method: Method) !*Message {
        // The portal replies on a request object whose path is predictable from the
        // handle token, so the match is in place before it can possibly answer.
        s.requests += 1;
        var token_buf: [64]u8 = undefined;
        const token = std.fmt.bufPrint(&token_buf, "easy_record_{d}_{d}", .{ std.c.getpid(), s.requests }) catch return error.NameTooLong;
        token_buf[token.len] = 0;
        const token_z: [*:0]const u8 = @ptrCast(token.ptr);
        var path_buf: [256]u8 = undefined;
        const req_path = try requestPath(&path_buf, std.mem.span(s.sender), token);

        var pending = Pending{};
        var slot: ?*anyopaque = null;
        if (sd_bus_match_signal(s.bus, &slot, portal_name, req_path.ptr, request_iface, "Response", onResponse, &pending) < 0) return error.BusFailed;
        defer _ = sd_bus_slot_unref(slot.?);

        const m = try s.newCall(portal_path, screencast_iface, @tagName(method));
        defer _ = sd_bus_message_unref(m);
        if (method != .CreateSession) {
            const handle = s.handle.?;
            try check(sd_bus_message_append_basic(m, 'o', handle));
            if (method == .Start) {
                const parent_window: [*:0]const u8 = "";
                try check(sd_bus_message_append_basic(m, 's', parent_window));
            }
        }
        try check(sd_bus_message_open_container(m, 'a', "{sv}"));
        try put(m, "handle_token", 's', token_z);
        // Session and request objects are named by separate tokens.
        if (method == .CreateSession) try put(m, "session_handle_token", 's', token_z);
        if (method == .SelectSources) {
            const types: u32 = 1; // monitor
            const cursor_mode: u32 = 2; // embedded
            try put(m, "types", 'u', &types);
            try put(m, "cursor_mode", 'u', &cursor_mode);
        }
        try check(sd_bus_message_close_container(m));

        const reply = try s.transact(m);
        _ = sd_bus_message_unref(reply);

        while (pending.response == null) {
            var stray: ?*Message = null;
            if (sd_bus_process(s.bus, &stray) < 0) return error.BusFailed;
            if (stray) |msg| _ = sd_bus_message_unref(msg);
            if (pending.response == null and sd_bus_wait(s.bus, std.math.maxInt(u64)) < 0) return error.BusFailed;
        }
        const response = pending.response.?;
        errdefer _ = sd_bus_message_unref(response);
        var code: u32 = 0;
        if (sd_bus_message_read_basic(response, 'u', &code) <= 0) return error.BadReply;
        if (code != 0) std.debug.print("easy-record: portal refused {s} (response {d})\n", .{ @tagName(method), code });
        return switch (code) {
            0 => response,
            1 => error.Cancelled,
            else => error.PortalRefused,
        };
    }
};

test "requestPath mirrors the portal's request object naming" {
    var buf: [128]u8 = undefined;
    const p = try requestPath(&buf, ":1.42", "easy_record_7_1");
    try std.testing.expectEqualStrings("/org/freedesktop/portal/desktop/request/1_42/easy_record_7_1", p);
    try std.testing.expectError(error.NameTooLong, requestPath(buf[0..40], ":1.42", "easy_record_7_1"));
}
