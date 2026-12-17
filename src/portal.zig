//! The desktop portal's dialogs, asked on a thread of their own so the
//! window keeps drawing while one is open: the file chooser to open
//! pictures (FileChooser.OpenFile) or save one (FileChooser.SaveFile), and
//! the application chooser to open one in another program
//! (OpenURI.OpenFile, asking). One request runs at a time; when it ends,
//! `wake_fd` is written and `take` gives its result.

const std = @import("std");
const c = @import("c");
const files = @import("files.zig");

const gpa = std.heap.c_allocator;

pub const Kind = enum { open, save, open_with };

/// Requests made, for unique handle tokens.
var requests: u32 = 0;

pub const Portal = struct {
    wake_fd: i32,
    busy: bool = false,
    kind: Kind = .open,
    /// save: the name and folder to start with; open_with: the file.
    name: ?[:0]u8 = null,
    folder: ?[:0]u8 = null,
    paths: std.ArrayList([:0]u8) = .empty,
    err: ?[]const u8 = null,
    done: std.atomic.Value(bool) = .init(false),

    pub const Result = struct { kind: Kind, paths: std.ArrayList([:0]u8), err: ?[]const u8 };

    /// Starts a request. `a` is the name to save as or the file to open
    /// with; `b` the folder to save in. False while one is open.
    pub fn open(p: *Portal, kind: Kind, a: ?[]const u8, b: ?[]const u8) bool {
        if (p.busy) return false;
        p.busy = true;
        p.kind = kind;
        p.err = null;
        p.name = if (a) |s| gpa.dupeSentinel(u8, s, 0) catch null else null;
        p.folder = if (b) |s| gpa.dupeSentinel(u8, s, 0) catch null else null;
        p.done.store(false, .release);
        const th = std.Thread.spawn(.{}, run, .{p}) catch {
            p.busy = false;
            return false;
        };
        th.detach();
        return true;
    }

    /// The result once the request has ended, the first time asked; the
    /// caller frees the paths and the list.
    pub fn take(p: *Portal) ?Result {
        if (!p.busy or !p.done.load(.acquire)) return null;
        p.busy = false;
        if (p.name) |n| gpa.free(n);
        if (p.folder) |f| gpa.free(f);
        p.name = null;
        p.folder = null;
        const r: Result = .{ .kind = p.kind, .paths = p.paths, .err = p.err };
        p.paths = .empty;
        return r;
    }

    fn run(p: *Portal) void {
        p.err = p.request() catch |e| switch (e) {
            error.NoBus => "There is no session bus for the desktop portal.",
            error.NoPortal => switch (p.kind) {
                .open, .save => "The desktop portal's file chooser is not available.",
                .open_with => "The desktop portal's application chooser is not available.",
            },
            else => "The desktop portal failed.",
        };
        p.done.store(true, .release);
        const one: u64 = 1;
        _ = c.write(p.wake_fd, &one, 8);
    }

    fn request(p: *Portal) !?[]const u8 {
        // DBusError has bit fields, which Zig cannot declare; libdbus
        // takes NULL instead of one.
        const conn = c.dbus_bus_get_private(c.DBUS_BUS_SESSION, null) orelse return error.NoBus;
        defer {
            c.dbus_connection_close(conn);
            c.dbus_connection_unref(conn);
        }
        // The Request object the portal makes, known in advance from our
        // name and a token, so its Response cannot be missed.
        var token_buf: [48]u8 = undefined;
        requests += 1;
        const token = try std.fmt.bufPrintSentinel(&token_buf, "waystep_iv_{d}_{d}", .{ c.getpid(), requests }, 0);
        const unique = std.mem.span(c.dbus_bus_get_unique_name(conn));
        var handle_buf: [160]u8 = undefined;
        var handle = try std.fmt.bufPrintSentinel(&handle_buf, "/org/freedesktop/portal/desktop/request/{s}/{s}", .{ unique[1..], token }, 0);
        for (handle[40..]) |*b| if (b.* == '.') {
            b.* = '_';
        };
        try addMatch(conn, handle);

        const iface: [:0]const u8 = if (p.kind == .open_with) "org.freedesktop.portal.OpenURI" else "org.freedesktop.portal.FileChooser";
        const method: [:0]const u8 = switch (p.kind) {
            .open, .open_with => "OpenFile",
            .save => "SaveFile",
        };
        const msg = c.dbus_message_new_method_call("org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop", iface.ptr, method.ptr) orelse return error.OutOfMemory;
        defer c.dbus_message_unref(msg);
        var fd: c_int = -1;
        defer if (fd >= 0) {
            _ = c.close(fd);
        };
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(msg, &it);
        try appendString(&it, "");
        var opts: c.DBusMessageIter = undefined;
        switch (p.kind) {
            .open_with => {
                fd = c.open((p.name orelse return error.NoFile).ptr, c.O_RDONLY | c.O_CLOEXEC);
                if (fd < 0) return "The picture could not be opened.";
                if (c.dbus_message_iter_append_basic(&it, c.DBUS_TYPE_UNIX_FD, &fd) == 0) return error.OutOfMemory;
                if (c.dbus_message_iter_open_container(&it, c.DBUS_TYPE_ARRAY, "{sv}", &opts) == 0) return error.OutOfMemory;
                try option(&opts, "handle_token", "s", token);
                try option(&opts, "ask", "b", true);
            },
            .open => {
                try appendString(&it, "Open Images");
                if (c.dbus_message_iter_open_container(&it, c.DBUS_TYPE_ARRAY, "{sv}", &opts) == 0) return error.OutOfMemory;
                try option(&opts, "handle_token", "s", token);
                try option(&opts, "modal", "b", true);
                try option(&opts, "multiple", "b", true);
                try option(&opts, "accept_label", "s", @as([:0]const u8, "Open"));
                try imageFilter(&opts);
            },
            .save => {
                try appendString(&it, "Save Image");
                if (c.dbus_message_iter_open_container(&it, c.DBUS_TYPE_ARRAY, "{sv}", &opts) == 0) return error.OutOfMemory;
                try option(&opts, "handle_token", "s", token);
                try option(&opts, "modal", "b", true);
                if (p.name) |n| try option(&opts, "current_name", "s", n);
                if (p.folder) |f| try bytesOption(&opts, "current_folder", f);
            },
        }
        _ = c.dbus_message_iter_close_container(&it, &opts);

        const reply = c.dbus_connection_send_with_reply_and_block(conn, msg, c.DBUS_TIMEOUT_USE_DEFAULT, null) orelse return error.NoPortal;
        defer c.dbus_message_unref(reply);
        if (fd >= 0) {
            _ = c.close(fd);
            fd = -1;
        }
        // An older portal may name another Request object.
        var path_c: [*c]const u8 = null;
        if (c.dbus_message_get_args(reply, null, c.DBUS_TYPE_OBJECT_PATH, &path_c, c.DBUS_TYPE_INVALID) == 0) return error.Reply;
        var other_buf: [160]u8 = undefined;
        if (!std.mem.eql(u8, std.mem.span(path_c), handle)) {
            handle = try std.fmt.bufPrintSentinel(&other_buf, "{s}", .{std.mem.span(path_c)}, 0);
            try addMatch(conn, handle);
        }
        while (c.dbus_connection_read_write(conn, -1) != 0) {
            while (c.dbus_connection_pop_message(conn)) |m| {
                defer c.dbus_message_unref(m);
                if (c.dbus_message_is_signal(m, "org.freedesktop.portal.Request", "Response") == 0) continue;
                if (!std.mem.eql(u8, std.mem.span(c.dbus_message_get_path(m)), handle)) continue;
                try p.readResponse(m);
                return null;
            }
        }
        return error.Disconnected;
    }

    /// Response(u response, a{sv} results): the "uris" chosen when
    /// response is 0.
    fn readResponse(p: *Portal, m: *c.DBusMessage) !void {
        var it: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(m, &it) == 0 or c.dbus_message_iter_get_arg_type(&it) != c.DBUS_TYPE_UINT32) return error.Reply;
        var response: u32 = 0;
        c.dbus_message_iter_get_basic(&it, &response);
        if (response != 0 or c.dbus_message_iter_next(&it) == 0) return;
        var dict: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(&it, &dict);
        while (c.dbus_message_iter_get_arg_type(&dict) == c.DBUS_TYPE_DICT_ENTRY) : (_ = c.dbus_message_iter_next(&dict)) {
            var entry: c.DBusMessageIter = undefined;
            c.dbus_message_iter_recurse(&dict, &entry);
            var key: [*c]const u8 = null;
            c.dbus_message_iter_get_basic(&entry, @ptrCast(&key));
            if (!std.mem.eql(u8, std.mem.span(key), "uris")) continue;
            _ = c.dbus_message_iter_next(&entry);
            var variant: c.DBusMessageIter = undefined;
            c.dbus_message_iter_recurse(&entry, &variant);
            if (c.dbus_message_iter_get_arg_type(&variant) != c.DBUS_TYPE_ARRAY) continue;
            var uris: c.DBusMessageIter = undefined;
            c.dbus_message_iter_recurse(&variant, &uris);
            while (c.dbus_message_iter_get_arg_type(&uris) == c.DBUS_TYPE_STRING) : (_ = c.dbus_message_iter_next(&uris)) {
                var u: [*c]const u8 = null;
                c.dbus_message_iter_get_basic(&uris, @ptrCast(&u));
                const path = files.filePath(std.mem.span(u)) orelse continue;
                p.paths.append(gpa, path) catch gpa.free(path);
            }
        }
    }
};

fn addMatch(conn: *c.DBusConnection, handle: []const u8) !void {
    var buf: [256]u8 = undefined;
    const rule = try std.fmt.bufPrintSentinel(&buf, "type='signal',interface='org.freedesktop.portal.Request',member='Response',path='{s}'", .{handle}, 0);
    c.dbus_bus_add_match(conn, rule.ptr, null);
}

/// filters a(sa(us)): one filter, by MIME type (1).
fn imageFilter(opts: *c.DBusMessageIter) !void {
    var entry: c.DBusMessageIter = undefined;
    var variant: c.DBusMessageIter = undefined;
    var filters: c.DBusMessageIter = undefined;
    var filter: c.DBusMessageIter = undefined;
    var rules: c.DBusMessageIter = undefined;
    if (c.dbus_message_iter_open_container(opts, c.DBUS_TYPE_DICT_ENTRY, null, &entry) == 0) return error.OutOfMemory;
    try appendString(&entry, "filters");
    if (c.dbus_message_iter_open_container(&entry, c.DBUS_TYPE_VARIANT, "a(sa(us))", &variant) == 0) return error.OutOfMemory;
    if (c.dbus_message_iter_open_container(&variant, c.DBUS_TYPE_ARRAY, "(sa(us))", &filters) == 0) return error.OutOfMemory;
    if (c.dbus_message_iter_open_container(&filters, c.DBUS_TYPE_STRUCT, null, &filter) == 0) return error.OutOfMemory;
    try appendString(&filter, "Supported image files");
    if (c.dbus_message_iter_open_container(&filter, c.DBUS_TYPE_ARRAY, "(us)", &rules) == 0) return error.OutOfMemory;
    var rule: c.DBusMessageIter = undefined;
    if (c.dbus_message_iter_open_container(&rules, c.DBUS_TYPE_STRUCT, null, &rule) == 0) return error.OutOfMemory;
    const kind: u32 = 1;
    if (c.dbus_message_iter_append_basic(&rule, c.DBUS_TYPE_UINT32, &kind) == 0) return error.OutOfMemory;
    try appendString(&rule, "image/*");
    _ = c.dbus_message_iter_close_container(&rules, &rule);
    _ = c.dbus_message_iter_close_container(&filter, &rules);
    _ = c.dbus_message_iter_close_container(&filters, &filter);
    _ = c.dbus_message_iter_close_container(&variant, &filters);
    _ = c.dbus_message_iter_close_container(&entry, &variant);
    _ = c.dbus_message_iter_close_container(opts, &entry);
}

fn appendString(it: *c.DBusMessageIter, s: [:0]const u8) !void {
    var p: [*c]const u8 = s.ptr;
    if (c.dbus_message_iter_append_basic(it, c.DBUS_TYPE_STRING, @ptrCast(&p)) == 0) return error.OutOfMemory;
}

/// One {sv} entry: a string or a boolean.
fn option(opts: *c.DBusMessageIter, key: [:0]const u8, comptime sig: [:0]const u8, value: anytype) !void {
    var entry: c.DBusMessageIter = undefined;
    var variant: c.DBusMessageIter = undefined;
    if (c.dbus_message_iter_open_container(opts, c.DBUS_TYPE_DICT_ENTRY, null, &entry) == 0) return error.OutOfMemory;
    try appendString(&entry, key);
    if (c.dbus_message_iter_open_container(&entry, c.DBUS_TYPE_VARIANT, sig.ptr, &variant) == 0) return error.OutOfMemory;
    if (comptime std.mem.eql(u8, sig, "b")) {
        const b: c.dbus_bool_t = @intFromBool(value);
        if (c.dbus_message_iter_append_basic(&variant, c.DBUS_TYPE_BOOLEAN, &b) == 0) return error.OutOfMemory;
    } else try appendString(&variant, value);
    _ = c.dbus_message_iter_close_container(&entry, &variant);
    _ = c.dbus_message_iter_close_container(opts, &entry);
}

/// An {sv} entry holding a NUL-terminated byte array (ay), as the portal
/// takes paths.
fn bytesOption(opts: *c.DBusMessageIter, key: [:0]const u8, value: [:0]const u8) !void {
    var entry: c.DBusMessageIter = undefined;
    var variant: c.DBusMessageIter = undefined;
    var arr: c.DBusMessageIter = undefined;
    if (c.dbus_message_iter_open_container(opts, c.DBUS_TYPE_DICT_ENTRY, null, &entry) == 0) return error.OutOfMemory;
    try appendString(&entry, key);
    if (c.dbus_message_iter_open_container(&entry, c.DBUS_TYPE_VARIANT, "ay", &variant) == 0) return error.OutOfMemory;
    if (c.dbus_message_iter_open_container(&variant, c.DBUS_TYPE_ARRAY, "y", &arr) == 0) return error.OutOfMemory;
    const bytes = value[0 .. value.len + 1];
    var ptr: [*c]const u8 = bytes.ptr;
    if (c.dbus_message_iter_append_fixed_array(&arr, c.DBUS_TYPE_BYTE, @ptrCast(&ptr), @intCast(bytes.len)) == 0) return error.OutOfMemory;
    _ = c.dbus_message_iter_close_container(&variant, &arr);
    _ = c.dbus_message_iter_close_container(&entry, &variant);
    _ = c.dbus_message_iter_close_container(opts, &entry);
}
