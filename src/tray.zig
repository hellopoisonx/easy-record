//! StatusNotifierItem tray (waybar renders it): shows recording state, toggles on click,
//! and pops a wofi menu for the explicit start/cancel actions.
//! The sd-bus primitives are reused from portal.zig; only the extra entry points live here.

const std = @import("std");
const portal = @import("portal.zig");

const Message = portal.Message;
const Bus = portal.Bus;
const BusError = portal.BusError;

const item_path = "/StatusNotifierItem";
const item_iface = "org.kde.StatusNotifierItem";
const watcher_name = "org.kde.StatusNotifierWatcher";
const watcher_path = "/StatusNotifierWatcher";
const watcher_iface = "org.kde.StatusNotifierWatcher";
const props_iface = "org.freedesktop.DBus.Properties";

pub extern "c" fn sd_bus_add_object(bus: *Bus, ret_slot: ?*?*anyopaque, path: [*:0]const u8, callback: *const fn (*Message, ?*anyopaque, *BusError) callconv(.c) c_int, userdata: ?*anyopaque) c_int;
pub extern "c" fn sd_bus_call_method(bus: *Bus, destination: [*:0]const u8, path: [*:0]const u8, interface: [*:0]const u8, member: [*:0]const u8, ret_error: *BusError, ret_reply: *?*Message, types: [*:0]const u8, ...) c_int;
extern "c" fn sd_bus_message_new_method_return(call: *Message, ret: *?*Message) c_int;
extern "c" fn sd_bus_message_new_signal(bus: *Bus, ret: *?*Message, path: [*:0]const u8, interface: [*:0]const u8, member: [*:0]const u8) c_int;
extern "c" fn sd_bus_send(bus: *Bus, m: *Message, ret_cookie: ?*u64) c_int;
extern "c" fn sd_bus_reply_method_return(call: *Message, types: [*:0]const u8, ...) c_int;
extern "c" fn sd_bus_reply_method_errorf(call: *Message, name: [*:0]const u8, format: [*:0]const u8, ...) c_int;
extern "c" fn sd_bus_message_append_array(m: *Message, t: c_char, ptr: *const anyopaque, size: usize) c_int;
extern "c" fn sd_bus_message_get_member(m: *Message) ?[*:0]const u8;
extern "c" fn sd_bus_message_get_interface(m: *Message) ?[*:0]const u8;

pub const Hooks = struct {
    ctx: *anyopaque,
    toggle: *const fn (*anyopaque) void,
    start: *const fn (*anyopaque) void,
    stop: *const fn (*anyopaque) void,
    busy: *const fn (*anyopaque) bool,
};

const icon_size = 22;

/// ARGB32 (network byte order) filled dot, as `IconPixmap` wants it.
fn dot(comptime rgb: [3]u8) [icon_size * icon_size * 4]u8 {
    var pixels: [icon_size * icon_size * 4]u8 = undefined;
    for (0..icon_size) |y| {
        for (0..icon_size) |x| {
            const dx: i32 = @as(i32, @intCast(x)) * 2 + 1 - icon_size;
            const dy: i32 = @as(i32, @intCast(y)) * 2 + 1 - icon_size;
            const inside = dx * dx + dy * dy <= (icon_size - 4) * (icon_size - 4);
            const i = (y * icon_size + x) * 4;
            pixels[i] = if (inside) 0xff else 0;
            pixels[i + 1] = if (inside) rgb[0] else 0;
            pixels[i + 2] = if (inside) rgb[1] else 0;
            pixels[i + 3] = if (inside) rgb[2] else 0;
        }
    }
    return pixels;
}

const idle_icon = dot(.{ 0x9a, 0xa0, 0xa6 });
const busy_icon = dot(.{ 0xe0, 0x1b, 0x24 });

const introspect_xml: [*:0]const u8 =
    "<node>" ++
    "<interface name='org.kde.StatusNotifierItem'>" ++
    "<method name='Activate'><arg type='i' direction='in'/><arg type='i' direction='in'/></method>" ++
    "<method name='SecondaryActivate'><arg type='i' direction='in'/><arg type='i' direction='in'/></method>" ++
    "<method name='ContextMenu'><arg type='i' direction='in'/><arg type='i' direction='in'/></method>" ++
    "<method name='Scroll'><arg type='i' direction='in'/><arg type='s' direction='in'/></method>" ++
    "<signal name='NewIcon'/><signal name='NewStatus'><arg type='s'/></signal><signal name='NewToolTip'/>" ++
    "</interface>" ++
    "<interface name='org.freedesktop.DBus.Properties'>" ++
    "<method name='Get'><arg type='s' direction='in'/><arg type='s' direction='in'/><arg type='v' direction='out'/></method>" ++
    "<method name='GetAll'><arg type='s' direction='in'/><arg type='a{sv}' direction='out'/></method>" ++
    "</interface>" ++
    "</node>";

pub const Server = struct {
    bus: *Bus,
    unique: [*:0]const u8,
    hooks: Hooks,
    io: std.Io,
    gpa: std.mem.Allocator,
    quit: *const std.atomic.Value(bool),
    registered: bool = false,
    ticks: u32 = 0,
    shown_busy: bool = false,

    pub fn open(gpa: std.mem.Allocator, io: std.Io, hooks: Hooks, quit: *const std.atomic.Value(bool)) !*Server {
        const server = try gpa.create(Server);
        errdefer gpa.destroy(server);
        var bus: ?*Bus = null;
        if (portal.sd_bus_open_user(&bus) < 0) return error.NoSessionBus;
        errdefer _ = portal.sd_bus_flush_close_unref(bus.?);
        var unique: [*:0]const u8 = undefined;
        if (portal.sd_bus_get_unique_name(bus.?, &unique) < 0) return error.NoSessionBus;
        server.* = .{ .bus = bus.?, .unique = unique, .hooks = hooks, .io = io, .gpa = gpa, .quit = quit };
        try portal.check(sd_bus_add_object(bus.?, null, item_path, onItem, server));
        return server;
    }

    pub fn close(s: *Server) void {
        _ = portal.sd_bus_flush_close_unref(s.bus);
        const gpa = s.gpa;
        gpa.destroy(s);
    }

    pub fn run(s: *Server) !void {
        while (!s.quit.load(.acquire)) {
            var stray: ?*Message = null;
            const rc = portal.sd_bus_process(s.bus, &stray);
            if (rc < 0) {
                std.debug.print("easy-record: tray bus error {d}\n", .{rc});
                return error.BusFailed;
            }
            if (stray) |m| _ = portal.sd_bus_message_unref(m);

            // The watcher (waybar) may show up later, so keep retrying until it answered.
            if (!s.registered) {
                s.ticks += 1;
                if (s.ticks % 5 == 1) s.registered = s.register();
            }
            const busy = s.hooks.busy(s.hooks.ctx);
            if (busy != s.shown_busy) {
                s.shown_busy = busy;
                s.emit("NewIcon");
                s.emit("NewToolTip");
            }
            _ = portal.sd_bus_wait(s.bus, 200_000);
        }
    }

    fn register(s: *Server) bool {
        var err = BusError{ .name = null, .message = null, .need_free = 0 };
        defer portal.sd_bus_error_free(&err);
        var reply: ?*Message = null;
        const r = sd_bus_call_method(s.bus, watcher_name, watcher_path, watcher_iface, "RegisterStatusNotifierItem", &err, &reply, "s", s.unique);
        if (reply) |m| _ = portal.sd_bus_message_unref(m);
        return r >= 0;
    }

    fn emit(s: *Server, member: [*:0]const u8) void {
        var m: ?*Message = null;
        if (sd_bus_message_new_signal(s.bus, &m, item_path, item_iface, member) < 0) return;
        defer _ = portal.sd_bus_message_unref(m.?);
        _ = sd_bus_send(s.bus, m.?, null);
    }

    /// waybar does not render dbusmenu, so the menu is a wofi dmenu run on demand.
    fn showMenu(s: *Server) void {
        var arena = std.heap.ArenaAllocator.init(s.gpa);
        defer arena.deinit();
        const script = "printf '开始录制\\n取消录制\\n' | wofi --dmenu --prompt easy-record";
        const result = std.process.run(arena.allocator(), s.io, .{ .argv = &.{ "sh", "-c", script } }) catch return;
        switch (actionFor(result.stdout) orelse return) {
            .start => s.hooks.start(s.hooks.ctx),
            .stop => s.hooks.stop(s.hooks.ctx),
        }
    }

    fn onGet(s: *Server, m: *Message) c_int {
        var iface: [*:0]const u8 = undefined;
        var prop: [*:0]const u8 = undefined;
        if (portal.sd_bus_message_read_basic(m, 's', @ptrCast(&iface)) <= 0) return 0;
        if (portal.sd_bus_message_read_basic(m, 's', @ptrCast(&prop)) <= 0) return 0;

        var reply: ?*Message = null;
        if (sd_bus_message_new_method_return(m, &reply) < 0) return 0;
        defer _ = portal.sd_bus_message_unref(reply.?);
        const known = s.appendProp(reply.?, std.mem.span(prop), true) catch false;
        if (!known) {
            _ = sd_bus_reply_method_errorf(m, "org.freedesktop.DBus.Error.InvalidArgs", "no property %s", prop);
            return 1;
        }
        // No manual seal: sd_bus_send assigns the serial, and a zero serial would be a protocol error.
        if (sd_bus_send(s.bus, reply.?, null) < 0) return 0;
        return 1;
    }

    fn onGetAll(s: *Server, m: *Message) c_int {
        var iface: [*:0]const u8 = undefined;
        if (portal.sd_bus_message_read_basic(m, 's', @ptrCast(&iface)) <= 0) return 0;

        var reply: ?*Message = null;
        if (sd_bus_message_new_method_return(m, &reply) < 0) return 0;
        defer _ = portal.sd_bus_message_unref(reply.?);
        s.allProps(reply.?) catch |err| {
            std.debug.print("easy-record: tray properties: {s}\n", .{@errorName(err)});
            return 0;
        };
        if (sd_bus_send(s.bus, reply.?, null) < 0) return 0;
        return 1;
    }

    fn allProps(s: *Server, m: *Message) !void {
        try portal.check(portal.sd_bus_message_open_container(m, 'a', "{sv}"));
        defer _ = portal.sd_bus_message_close_container(m);
        const names = [_][:0]const u8{ "Category", "Id", "Title", "Status", "IconName", "IconPixmap", "ItemIsMenu", "WindowId", "ToolTip" };
        for (names) |name| {
            try portal.check(portal.sd_bus_message_open_container(m, 'e', "sv"));
            defer _ = portal.sd_bus_message_close_container(m);
            try portal.check(portal.sd_bus_message_append_basic(m, 's', name.ptr));
            _ = try s.appendProp(m, name, true);
        }
    }

    /// Appends one property value, optionally wrapped in the variant `Get` requires.
    fn appendProp(s: *Server, m: *Message, name: []const u8, as_variant: bool) !bool {
        const sig: ?[*:0]const u8 =
            if (eql(name, "IconPixmap")) "a(iiay)" else if (eql(name, "ItemIsMenu")) "b" else if (eql(name, "WindowId")) "i" else if (eql(name, "ToolTip")) "(sa(iiay)ss)" else if (eql(name, "Category") or eql(name, "Id") or eql(name, "Title") or eql(name, "Status") or eql(name, "IconName")) "s" else null;
        if (sig == null) return false;

        if (as_variant) try portal.check(portal.sd_bus_message_open_container(m, 'v', sig.?));
        defer if (as_variant) {
            _ = portal.sd_bus_message_close_container(m);
        };

        const busy = s.hooks.busy(s.hooks.ctx);
        if (eql(name, "Category")) {
            try appendString(m, "ApplicationStatus");
        } else if (eql(name, "Id") or eql(name, "Title")) {
            try appendString(m, "easy-record");
        } else if (eql(name, "Status")) {
            try appendString(m, "Active");
        } else if (eql(name, "IconName")) {
            // Empty name: waybar then renders IconPixmap, whose colour carries the state.
            try appendString(m, "");
        } else if (eql(name, "IconPixmap")) {
            try appendPixmap(m, busy);
        } else if (eql(name, "ItemIsMenu")) {
            var no: c_int = 0;
            try portal.check(portal.sd_bus_message_append_basic(m, 'b', @ptrCast(&no)));
        } else if (eql(name, "WindowId")) {
            var zero: i32 = 0;
            try portal.check(portal.sd_bus_message_append_basic(m, 'i', @ptrCast(&zero)));
        } else if (eql(name, "ToolTip")) {
            try appendToolTip(m, busy);
        }
        return true;
    }
};

const Action = enum { start, stop };

fn actionFor(stdout: []const u8) ?Action {
    if (std.mem.indexOf(u8, stdout, "开始") != null) return .start;
    if (std.mem.indexOf(u8, stdout, "取消") != null) return .stop;
    return null;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn appendString(m: *Message, s: [*:0]const u8) !void {
    try portal.check(portal.sd_bus_message_append_basic(m, 's', s));
}

fn appendPixmap(m: *Message, busy: bool) !void {
    const icon = if (busy) busy_icon else idle_icon;
    const size: i32 = icon_size;
    try portal.check(portal.sd_bus_message_open_container(m, 'a', "(iiay)"));
    defer _ = portal.sd_bus_message_close_container(m);
    try portal.check(portal.sd_bus_message_open_container(m, 'r', "iiay"));
    defer _ = portal.sd_bus_message_close_container(m);
    try portal.check(portal.sd_bus_message_append_basic(m, 'i', @ptrCast(&size)));
    try portal.check(portal.sd_bus_message_append_basic(m, 'i', @ptrCast(&size)));
    try portal.check(sd_bus_message_append_array(m, 'y', &icon, icon.len));
}

fn appendToolTip(m: *Message, busy: bool) !void {
    try portal.check(portal.sd_bus_message_open_container(m, 'r', "sa(iiay)ss"));
    defer _ = portal.sd_bus_message_close_container(m);
    try appendString(m, "");
    try portal.check(portal.sd_bus_message_open_container(m, 'a', "(iiay)"));
    try portal.check(portal.sd_bus_message_close_container(m));
    try appendString(m, "easy-record");
    try appendString(m, if (busy) "录制中，点击停止" else "空闲，点击开始");
}

fn onItem(m: *Message, userdata: ?*anyopaque, ret_error: *BusError) callconv(.c) c_int {
    _ = ret_error;
    const s: *Server = @ptrCast(@alignCast(userdata.?));
    const iface = if (sd_bus_message_get_interface(m)) |p| std.mem.span(p) else "";
    const member = if (sd_bus_message_get_member(m)) |p| std.mem.span(p) else "";

    if (eql(iface, item_iface)) {
        if (eql(member, "Activate") or eql(member, "SecondaryActivate")) {
            s.hooks.toggle(s.hooks.ctx);
            _ = sd_bus_reply_method_return(m, "");
            return 1;
        }
        if (eql(member, "ContextMenu")) {
            // Reply first, so waybar is not blocked while wofi waits for the user.
            _ = sd_bus_reply_method_return(m, "");
            s.showMenu();
            return 1;
        }
        if (eql(member, "Scroll")) {
            _ = sd_bus_reply_method_return(m, "");
            return 1;
        }
    } else if (eql(iface, props_iface)) {
        if (eql(member, "Get")) return s.onGet(m);
        if (eql(member, "GetAll")) return s.onGetAll(m);
    } else if (eql(iface, "org.freedesktop.DBus.Introspectable")) {
        _ = sd_bus_reply_method_return(m, "s", introspect_xml);
        return 1;
    } else if (eql(iface, "org.freedesktop.DBus.Peer")) {
        _ = sd_bus_reply_method_return(m, "");
        return 1;
    }
    return 0;
}

test "tray icon: centred dot, transparent corners" {
    try std.testing.expectEqual(@as(u8, 0), idle_icon[0]);
    try std.testing.expectEqual(@as(u8, 0), busy_icon[busy_icon.len - 1]);
    const centre = (11 * icon_size + 11) * 4;
    try std.testing.expectEqual(@as(u8, 0xff), busy_icon[centre]);
    try std.testing.expectEqual(@as(u8, 0xe0), busy_icon[centre + 1]);
}

test "menu selection maps to an action" {
    try std.testing.expectEqual(Action.start, actionFor("开始录制\n").?);
    try std.testing.expectEqual(Action.stop, actionFor("取消录制\n").?);
    try std.testing.expect(actionFor("") == null);
}
