//! waystep-image-viewer: GNOME's Image Viewer (Loupe) for WayStep, drawn
//! with WayStep's toolkit. It shows a picture and steps through the rest
//! of its folder, zooms and pans with the keys, the wheel and the
//! touchpad, turns, crops and mirrors pictures and saves them, and shows
//! what a picture says about itself.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const build_options = @import("build_options");
const ui = toolkit.ui;
const client = toolkit.client;
const App = @import("app.zig").App;
const files = @import("files.zig");

const gpa = std.heap.c_allocator;

fn usage() u8 {
    std.debug.print(
        \\Usage: waystep-image-viewer [FILE|FOLDER...]
        \\
        \\Shows pictures as GNOME's Image Viewer does. One picture opens with
        \\the rest of its folder; several are shown together.
        \\
    , .{});
    return 1;
}

pub fn main(init: std.process.Init) u8 {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 1;
    var paths: std.ArrayList([]const u8) = .empty;
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-v")) {
            std.debug.print("waystep-image-viewer {s}\n", .{build_options.version});
            return 0;
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            _ = usage();
            return 0;
        } else if (a.len > 1 and a[0] == '-') {
            return usage();
        }
        // file:// URIs, as desktop entries pass with %U.
        const p: []const u8 = if (std.mem.startsWith(u8, a, "file://")) (files.filePath(a) orelse continue) else a;
        paths.append(init.arena.allocator(), p) catch return 1;
    }
    run(init, paths.items) catch |e| {
        std.debug.print("waystep-image-viewer: {t}\n", .{e});
        return 1;
    };
    return 0;
}

fn run(init: std.process.Init, paths: []const []const u8) !void {
    // A fixed threshold: glibc otherwise raises it to the size of the
    // largest block freed, so a picture's pixels and the decoders' copies
    // of them come from the heap, and the heap keeps them after the
    // picture is gone. Mapped, they go back to the system when freed.
    _ = c.mallopt(c.M_MMAP_THRESHOLD, 128 << 10);
    const app = try gpa.create(App);
    const env = init.environ_map;
    const home = env.get("HOME") orelse "/";
    const cfg = toolkit.gtk_settings.fontConfig(gpa, init.io, env, home) orelse ui.FontConfig{};
    ui.scroller_arrows.* = .read(gpa, init.io, env);
    const lib = try gpa.create(toolkit.font.Library);
    lib.* = try toolkit.font.Library.init(gpa, .{});
    var u = try ui.Context.init(gpa, lib, cfg);
    u.theme.palette = .withAccent(ui.readAccent(gpa, init.io, env));
    const fd = struct {
        fn event() i32 {
            return c.eventfd(0, c.EFD_CLOEXEC | c.EFD_NONBLOCK);
        }
        fn timer() i32 {
            return c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_CLOEXEC | c.TFD_NONBLOCK);
        }
    };
    const portal_fd = fd.event();
    app.* = .{
        .disp = undefined,
        .win = undefined,
        .ui = u,
        .menus = undefined,
        .icons = .init(init.io, env, home),
        .env = env,
        .home = home,
        .trash = .init(env, home),
        .loader_fd = fd.event(),
        .portal = .{ .wake_fd = portal_fd },
        .portal_fd = portal_fd,
        .anim_fd = fd.timer(),
        .toast_fd = fd.timer(),
        .notify_fd = c.inotify_init1(c.IN_NONBLOCK | c.IN_CLOEXEC),
    };
    app.loader.init(app.loader_fd);
    app.icons.fg = app.ui.theme.palette.black;

    // Sized for a picture: 800 x 600 at a 20-pixel row, larger for a
    // larger font.
    const k = @as(f32, @floatFromInt(app.ui.theme.metrics.row_height)) / 20;
    const w: i32 = @intFromFloat(800 * k);
    const h: i32 = @intFromFloat(600 * k);
    app.disp = try client.Display.connect();
    app.menus = .init(app.disp, &app.ui.theme);
    app.win = try app.disp.window(.{
        .ctx = app,
        .paint = App.paint,
        .overlay = App.overlay,
        .ui = &app.ui,
        .input = App.input,
        .precise = App.precise,
        .close = App.onClose,
        .resized = App.onResized,
        .dnd = App.onDnd,
    }, "Image Viewer", "waystep-image-viewer", w, h);
    app.win.setMinSize(@intFromFloat(360 * k), @intFromFloat(240 * k));
    app.watch();
    if (paths.len > 0) app.openPaths(paths);
    app.disp.run();
}

test {
    _ = @import("exif.zig");
    _ = @import("view.zig");
    _ = @import("folder.zig");
    _ = @import("files.zig");
    _ = @import("picture.zig");
    _ = @import("render.zig");
    _ = @import("portal.zig");
    _ = @import("crop.zig");
    _ = @import("panels.zig");
    _ = @import("app.zig");
}
