//! The viewer's window: the picture, a toolbar over it, the properties
//! beside it, the editing view, and the dialogs and pop-up menus, with
//! Loupe's keys, pointer and touchpad gestures.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Ui = ui.Context;
const Id = ui.Id;
const Rect = ui.Rect;
const client = toolkit.client;
const menu = toolkit.menu;
const raster = toolkit.raster;
const view_mod = @import("view.zig");
const View = view_mod.View;
const picture = @import("picture.zig");
const Picture = picture.Picture;
const Folder = @import("folder.zig").Folder;
const files = @import("files.zig");
const render = @import("render.zig");
const crop = @import("crop.zig");
const Portal = @import("portal.zig").Portal;
const panels = @import("panels.zig");

const gpa = std.heap.c_allocator;

/// What the menus and keys do.
pub const Cmd = enum(usize) {
    none,
    open,
    new_window,
    open_with,
    edit,
    set_background,
    copy,
    trash,
    delete,
    properties,
    shortcuts,
    about,
    fullscreen,
    zoom_fit,
    zoom_100,
    zoom_200,
    zoom_300,
    zoom_in,
    zoom_out,
    rotate_cw,
    rotate_ccw,
    previous,
    next,
    close,
    quit,
};

/// A dialog over the window, which takes all input while it shows.
pub const Dialog = union(enum) {
    none,
    confirm_delete,
    message: struct { title: []const u8, text: []const u8 },
    shortcuts,
    about,
};

/// A note in the status bar for a few seconds, such as after moving a
/// picture to the Trash, which offers Undo.
const Toast = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,
    /// The picture moved to the Trash, and where it was (owned).
    trashed: ?files.Trash.Trashed = null,
    path: ?[:0]u8 = null,

    fn text(t: *const Toast) []const u8 {
        return t.buf[0..t.len];
    }

    fn deinit(t: *Toast) void {
        if (t.trashed) |x| x.deinit();
        if (t.path) |p| gpa.free(p);
    }
};

/// How long a toast shows.
const toast_ms = 8000;

/// The editing view: the picture turned, mirrored and cropped as it will
/// be saved.
pub const Edit = struct {
    turns: u2 = 0,
    mirror: bool = false,
    /// The picture's copies as edited.
    levels: std.ArrayList(*raster.Image) = .empty,
    crop: crop.Rect,
    ratio: usize = 0,
    view: View = .{ .margin = 28 },
    /// A drag of the crop: what it holds, and where it began.
    handle: crop.Handle = .none,
    start: crop.Rect = undefined,
    press: [2]f64 = .{ 0, 0 },
    /// Counts changes, for the rendered view.
    serial: u32 = 0,

    fn deinit(e: *Edit) void {
        for (e.levels.items) |l| l.release();
        e.levels.deinit(gpa);
    }

    /// The edited picture's size.
    pub fn size(e: *const Edit) [2]f64 {
        return .{ @floatFromInt(e.levels.items[0].width), @floatFromInt(e.levels.items[0].height) };
    }

    pub fn ratioValue(e: *const Edit) ?f64 {
        const s = e.size();
        return crop.ratioFor(e.ratio, s[0], s[1]);
    }
};

/// The last picture rendered for the view, kept while nothing changes.
const Rendered = struct {
    img: *raster.Image,
    key: Key,

    const Key = struct {
        pic: ?*const Picture,
        frame: u32,
        view: View,
        w: u32,
        h: u32,
        edit: ?u32,
        keep: ?[4]f64,
        background: [3]u8,
    };
};

pub const App = struct {
    disp: *client.Display,
    win: *client.Surface,
    ui: Ui,
    menus: menu.Menus,
    icons: panels.Icons,
    env: *const std.process.Environ.Map,
    home: []const u8,
    trash: files.Trash,

    folder: Folder = .{},
    index: ?usize = null,
    /// The picture shown or being loaded (owned).
    path: ?[:0]u8 = null,
    /// Decoded pictures: the one shown and its neighbours.
    cache: std.ArrayList(*Picture) = .empty,
    pic: ?*Picture = null,
    err: ?anyerror = null,
    view: View = .{},
    /// An animation's frames shown, for the rendered view.
    frame: u32 = 0,

    loader: picture.Loader = .{},
    loader_fd: i32,
    portal: Portal,
    portal_fd: i32,
    anim_fd: i32,
    toast_fd: i32,
    notify_fd: i32,
    notify_wd: i32 = -1,

    fullscreen: bool = false,
    show_props: bool = false,
    props_top: usize = 0,
    edit: ?Edit = null,
    dialog: Dialog = .none,
    toast: ?Toast = null,
    /// A press on the picture: where the pointer was last, and whether
    /// it has moved enough to be a drag.
    hold: ?struct { last: ui.Point, start: ui.Point, moved: bool } = null,
    /// Sideways touchpad scrolling on a picture that fits, which turns
    /// to the next or previous one.
    swipe: f64 = 0,
    /// A drag from another program is over the window.
    drop: bool = false,
    /// The picture is being dragged out, so a drag over the window may be
    /// its own.
    dragging_out: bool = false,
    rendered: ?Rendered = null,
    /// Where the picture was drawn last, and the buttons menus open
    /// under.
    area: Rect = .{},
    menu_button: Rect = .{},
    zoom_button: Rect = .{},

    /// While a pass paints: its paint, and the rectangle painted after
    /// the rest was flushed.
    paint_to: ?*ui.Paint = null,
    top_rect: ?Rect = null,
    message_buf: [512]u8 = undefined,

    // ---- pictures ----

    /// Opens `paths` from the command line, a drop or the file chooser:
    /// one picture with the rest of its folder, a folder's pictures, or
    /// several pictures together.
    pub fn openPaths(app: *App, paths: []const []const u8) void {
        var abs: std.ArrayList([]const u8) = .empty;
        defer {
            for (abs.items) |p| gpa.free(p);
            abs.deinit(gpa);
        }
        for (paths) |p| {
            const z = gpa.dupeSentinel(u8, p, 0) catch continue;
            defer gpa.free(z);
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const real = c.realpath(z.ptr, &buf) orelse {
                abs.append(gpa, gpa.dupe(u8, p) catch continue) catch {};
                continue;
            };
            abs.append(gpa, gpa.dupe(u8, std.mem.span(real)) catch continue) catch {};
        }
        if (abs.items.len == 0) return;
        app.leaveEdit();
        if (abs.items.len > 1) {
            app.folder.openList(abs.items);
            app.watchFolder();
            app.showIndex(app.folder.indexOf(abs.items[0]) orelse 0);
            return;
        }
        const p = abs.items[0];
        var st: c.struct_stat = undefined;
        const pz = gpa.dupeSentinel(u8, p, 0) catch return;
        defer gpa.free(pz);
        if (c.stat(pz.ptr, &st) == 0 and st.st_mode & c.S_IFMT == c.S_IFDIR) {
            app.folder.open(p, false) catch return;
            app.watchFolder();
            if (app.folder.names.items.len > 0) app.showIndex(0) else app.showNothing();
            return;
        }
        const name = std.fs.path.basename(p);
        app.folder.open(std.fs.path.dirname(p) orelse "/", name.len > 0 and name[0] == '.') catch return;
        app.watchFolder();
        // A picture named unlike one is still shown.
        if (app.folder.indexOf(name) == null) app.folder.add(name);
        app.showIndex(app.folder.indexOf(name) orelse 0);
    }

    fn showNothing(app: *App) void {
        if (app.path) |p| gpa.free(p);
        app.path = null;
        app.index = null;
        app.pic = null;
        app.err = null;
        app.win.setTitle("Image Viewer");
        app.stopAnimation();
        app.win.redraw();
    }

    /// Shows picture `i` of the folder, decoded now or when the loader
    /// has it, and asks for its neighbours.
    pub fn showIndex(app: *App, i: usize) void {
        if (i >= app.folder.names.items.len) return app.showNothing();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const p = app.folder.path(i, &buf) orelse return;
        const owned = gpa.dupeSentinel(u8, p, 0) catch return;
        if (app.path) |old| gpa.free(old);
        app.path = owned;
        app.index = i;
        app.pic = null;
        app.err = null;
        app.stopAnimation();
        app.win.setTitle(std.fs.path.basename(owned));
        if (app.cached(owned)) |pic| app.present(pic) else app.loader.request(owned, true);
        app.preload();
        app.win.redraw();
    }

    fn cached(app: *App, path: []const u8) ?*Picture {
        for (app.cache.items) |p| if (std.mem.eql(u8, p.path, path)) return p;
        return null;
    }

    /// Shows `pic`, best fit.
    fn present(app: *App, pic: *Picture) void {
        app.pic = pic;
        app.err = null;
        app.view.reset(@floatFromInt(pic.width), @floatFromInt(pic.height));
        app.frame = 0;
        app.swipe = 0;
        if (pic.frameDelay()) |d| app.armAnimation(d);
    }

    /// The paths of the pictures before and after the one shown.
    fn neighbours(app: *App, bufs: *[2][std.fs.max_path_bytes]u8) [2]?[]const u8 {
        var out: [2]?[]const u8 = .{ null, null };
        const i = app.index orelse return out;
        const n = app.folder.names.items.len;
        if (i + 1 < n) out[0] = app.folder.path(i + 1, &bufs[0]);
        if (i > 0) out[1] = app.folder.path(i - 1, &bufs[1]);
        return out;
    }

    /// Asks for the neighbours and drops the decoded pictures that are
    /// not the one shown or one of them.
    fn preload(app: *App) void {
        var bufs: [2][std.fs.max_path_bytes]u8 = undefined;
        const near = app.neighbours(&bufs);
        var keep: [3][]const u8 = undefined;
        var n: usize = 0;
        if (app.path) |p| {
            keep[n] = p;
            n += 1;
        }
        for (near) |x| if (x) |p| {
            keep[n] = p;
            n += 1;
        };
        app.loader.retain(keep[0..n]);
        for (near) |x| if (x) |p| if (app.cached(p) == null) app.loader.request(p, false);
        var i: usize = 0;
        while (i < app.cache.items.len) {
            const pic = app.cache.items[i];
            const kept = for (keep[0..n]) |k| {
                if (std.mem.eql(u8, k, pic.path)) break true;
            } else false;
            if (kept) {
                i += 1;
                continue;
            }
            _ = app.cache.swapRemove(i);
            app.forgetRendered(pic);
            pic.destroy();
        }
    }

    fn forgetRendered(app: *App, pic: *const Picture) void {
        if (app.rendered) |r| if (r.key.pic == pic) {
            r.img.release();
            app.rendered = null;
        };
    }

    /// Drops the decoded copy of `path`, which changed on disk.
    fn evict(app: *App, path: []const u8) void {
        for (app.cache.items, 0..) |p, i| if (std.mem.eql(u8, p.path, path)) {
            _ = app.cache.swapRemove(i);
            if (app.pic == p) app.pic = null;
            app.forgetRendered(p);
            p.destroy();
            return;
        };
    }

    fn onLoaded(ctx: *anyopaque, fd: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        client.drain(fd);
        while (app.loader.take()) |r| {
            defer gpa.free(r.path);
            const current = if (app.path) |p| std.mem.eql(u8, p, r.path) else false;
            var bufs: [2][std.fs.max_path_bytes]u8 = undefined;
            const near = app.neighbours(&bufs);
            const wanted = current or for (near) |x| {
                if (x) |p| if (std.mem.eql(u8, p, r.path)) break true;
            } else false;
            if (r.picture) |pic| {
                if (!wanted or app.cached(r.path) != null) {
                    pic.destroy();
                    continue;
                }
                app.cache.append(gpa, pic) catch {
                    pic.destroy();
                    continue;
                };
                if (current) app.present(pic);
            } else if (current) app.err = r.err;
            if (current) app.win.redraw();
        }
    }

    pub fn go(app: *App, delta: i32) void {
        const i = app.index orelse return;
        const n = app.folder.names.items.len;
        const next = @as(i64, @intCast(i)) + delta;
        if (next < 0 or next >= n) return;
        app.showIndex(@intCast(next));
    }

    // ---- the folder ----

    fn watchFolder(app: *App) void {
        if (app.notify_wd >= 0) _ = c.inotify_rm_watch(app.notify_fd, app.notify_wd);
        app.notify_wd = -1;
        const dir = app.folder.dir orelse return;
        app.notify_wd = c.inotify_add_watch(app.notify_fd, dir.ptr, c.IN_CREATE | c.IN_DELETE | c.IN_MOVED_FROM | c.IN_MOVED_TO | c.IN_CLOSE_WRITE);
    }

    /// Pictures came, went or changed: the folder is listed again, the
    /// one shown is kept, or the one after it shown when it went away,
    /// and a changed one is decoded again.
    fn onFolderEvent(ctx: *anyopaque, fd: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        var buf: [8192]u8 align(@alignOf(c.struct_inotify_event)) = undefined;
        var changed_current = false;
        const current_name: []const u8 = if (app.path) |p| std.fs.path.basename(p) else "";
        while (true) {
            const n = c.read(fd, &buf, buf.len);
            if (n <= 0) break;
            var off: usize = 0;
            while (off + @sizeOf(c.struct_inotify_event) <= @as(usize, @intCast(n))) {
                const ev: *const c.struct_inotify_event = @ptrCast(@alignCast(&buf[off]));
                const name_bytes = buf[off + @sizeOf(c.struct_inotify_event) ..][0..ev.len];
                const name = std.mem.sliceTo(name_bytes, 0);
                if (ev.mask & (c.IN_CLOSE_WRITE | c.IN_MOVED_TO) != 0 and std.mem.eql(u8, name, current_name)) changed_current = true;
                off += @sizeOf(c.struct_inotify_event) + ev.len;
            }
        }
        app.reloadFolder(changed_current);
    }

    pub fn reloadFolder(app: *App, changed_current: bool) void {
        if (app.edit != null) return;
        const cur = if (app.path) |p| gpa.dupe(u8, p) catch return else null;
        defer if (cur) |p| gpa.free(p);
        app.folder.reload();
        const p = cur orelse {
            if (app.folder.names.items.len > 0) app.showIndex(0);
            return;
        };
        const key = if (app.folder.fixed) p else std.fs.path.basename(p);
        if (app.folder.indexOf(key)) |i| {
            app.index = i;
            if (changed_current) {
                app.evict(p);
                app.showIndex(i);
            } else app.preload();
        } else if (app.folder.names.items.len == 0) {
            app.showNothing();
        } else {
            app.evict(p);
            app.showIndex(@min(app.folder.place(key), app.folder.names.items.len - 1));
        }
        app.win.redraw();
    }

    // ---- animation ----

    fn armAnimation(app: *App, ms: u32) void {
        var spec = std.mem.zeroes(c.struct_itimerspec);
        spec.it_value.tv_sec = @intCast(ms / 1000);
        spec.it_value.tv_nsec = @intCast(@as(u64, ms % 1000) * 1_000_000);
        _ = c.timerfd_settime(app.anim_fd, 0, &spec, null);
    }

    fn stopAnimation(app: *App) void {
        const spec = std.mem.zeroes(c.struct_itimerspec);
        _ = c.timerfd_settime(app.anim_fd, 0, &spec, null);
    }

    fn onAnimation(ctx: *anyopaque, fd: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        client.drain(fd);
        const pic = app.pic orelse return;
        const d = pic.frameDelay() orelse return;
        pic.advance(d);
        app.frame +%= 1;
        if (pic.frameDelay()) |next| app.armAnimation(next);
        app.win.redraw();
    }

    // ---- commands ----

    fn choose(ctx: *anyopaque, id: usize, _: ?[]const u8) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.run(@enumFromInt(id));
    }

    pub fn target(app: *App) menu.Target {
        return .{ .ctx = app, .choose = choose };
    }

    pub fn run(app: *App, cmd: Cmd) void {
        const viewing = app.pic != null and app.edit == null;
        switch (cmd) {
            .none => {},
            .open => _ = app.portal.open(.open, null, null),
            .new_window => app.newWindow(),
            .open_with => if (app.path) |p| {
                _ = app.portal.open(.open_with, p, null);
            },
            .edit => app.enterEdit(),
            .set_background => app.setBackground(),
            .copy => app.copy(),
            .trash => app.moveToTrash(),
            .delete => if (app.path != null and app.edit == null) {
                app.dialog = .confirm_delete;
            },
            .properties => app.show_props = !app.show_props,
            .shortcuts => app.dialog = .shortcuts,
            .about => app.dialog = .about,
            .fullscreen => app.setFullscreen(!app.fullscreen),
            .zoom_fit => if (viewing) app.view.setFit(),
            .zoom_100 => if (viewing) app.view.zoomAt(app.view.native, null),
            .zoom_200 => if (viewing) app.view.zoomAt(2 * app.view.native, null),
            .zoom_300 => if (viewing) app.view.zoomAt(3 * app.view.native, null),
            .zoom_in => if (viewing) app.view.zoomAt(app.view.zoom * view_mod.step_button, null),
            .zoom_out => if (viewing) app.view.zoomAt(app.view.zoom / view_mod.step_button, null),
            .rotate_cw, .rotate_ccw => {
                const cw = cmd == .rotate_cw;
                if (app.edit != null) app.editTurn(cw) else if (viewing) app.view.turn(cw);
            },
            .previous => if (app.edit == null) app.go(-1),
            .next => if (app.edit == null) app.go(1),
            .close, .quit => app.disp.quit(),
        }
        app.ui.changed = true;
        app.win.redraw();
    }

    fn message(app: *App, title: []const u8, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&app.message_buf, fmt, args) catch "The operation could not be completed.";
        app.dialog = .{ .message = .{ .title = title, .text = text } };
        app.ui.changed = true;
        app.win.redraw();
    }

    fn showToast(app: *App, comptime fmt: []const u8, args: anytype) *Toast {
        if (app.toast) |*t| t.deinit();
        app.toast = .{};
        const t = &app.toast.?;
        const written: []u8 = std.fmt.bufPrint(&t.buf, fmt, args) catch t.buf[0..];
        t.len = written.len;
        var spec = std.mem.zeroes(c.struct_itimerspec);
        spec.it_value.tv_sec = toast_ms / 1000;
        _ = c.timerfd_settime(app.toast_fd, 0, &spec, null);
        app.win.redraw();
        return t;
    }

    fn clearToast(app: *App) void {
        if (app.toast) |*t| t.deinit();
        app.toast = null;
        app.win.redraw();
    }

    fn onToastTimer(ctx: *anyopaque, fd: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        client.drain(fd);
        app.clearToast();
    }

    fn newWindow(app: *App) void {
        var argv: [2][:0]const u8 = .{ "/proc/self/exe", undefined };
        var n: usize = 1;
        if (app.path) |p| {
            argv[1] = p;
            n = 2;
        }
        if (!files.spawn(argv[0..n])) app.message("New Window", "A new window could not be opened.", .{});
    }

    /// Sets the picture as the workspace background with WayStep's tool,
    /// filling the screen.
    fn setBackground(app: *App) void {
        const p = app.path orelse return;
        if (app.pic == null) return;
        if (!files.spawn(&.{ "waystep-setbg", "-S", "-f", p })) {
            app.message("Set as Background", "The background could not be set: waystep-setbg, WayStep's background tool, was not found.", .{});
            return;
        }
        _ = app.showToast("Set as background.", .{});
    }

    /// Puts the picture on the clipboard, as a PNG and as its file.
    fn copy(app: *App) void {
        const pic = app.pic orelse return;
        const img = pic.image();
        var len: usize = 0;
        const png = c.iv_pixbuf_png(img.pixels().ptr, @intCast(img.width), @intCast(img.height), @intFromBool(img.hasAlpha()), &len) orelse return;
        defer c.free(png);
        const u = files.uri(pic.path) catch return;
        defer gpa.free(u);
        var list_buf: [std.fs.max_path_bytes * 3 + 8]u8 = undefined;
        const list = std.fmt.bufPrint(&list_buf, "{s}\r\n", .{u}) catch return;
        const items = [_]client.PayloadItem{
            .{ .mime = "image/png", .data = png[0..len] },
            .{ .mime = "text/uri-list", .data = list },
            .{ .mime = "text/plain;charset=utf-8", .data = pic.path },
        };
        app.disp.setSelection(.{ .items = &items });
        _ = app.showToast("Image copied to clipboard.", .{});
    }

    fn moveToTrash(app: *App) void {
        if (app.edit != null) return;
        const p = app.path orelse return;
        const gone = app.trash.put(p) catch |e| {
            app.message("Move to Trash", "\"{s}\" could not be moved to the Trash ({t}).", .{ std.fs.path.basename(p), e });
            return;
        };
        const saved = gpa.dupeSentinel(u8, p, 0) catch {
            gone.deinit();
            return;
        };
        const t = app.showToast("\"{s}\" moved to the Trash.", .{std.fs.path.basename(p)});
        t.trashed = gone;
        t.path = saved;
        app.reloadFolder(false);
    }

    /// Puts back the picture last moved to the Trash, and shows it.
    fn undoTrash(app: *App) void {
        const t = &(app.toast orelse return);
        const x = t.trashed orelse return;
        const p = t.path orelse return;
        if (!x.restore(p)) {
            app.message("Undo", "\"{s}\" could not be put back.", .{std.fs.path.basename(p)});
            return;
        }
        const path = gpa.dupe(u8, p) catch return;
        defer gpa.free(path);
        app.clearToast();
        if (app.folder.fixed) {
            app.folder.add(path);
            app.showIndex(app.folder.indexOf(path) orelse 0);
        } else {
            app.folder.reload();
            app.showIndex(app.folder.indexOf(std.fs.path.basename(path)) orelse 0);
        }
    }

    fn deleteNow(app: *App) void {
        const p = app.path orelse return;
        if (c.unlink(p.ptr) != 0) {
            app.message("Delete", "\"{s}\" could not be deleted.", .{std.fs.path.basename(p)});
            return;
        }
        app.reloadFolder(false);
    }

    fn setFullscreen(app: *App, on: bool) void {
        const t = app.win.toplevel orelse return;
        if (on) c.xdg_toplevel_set_fullscreen(t, null) else c.xdg_toplevel_unset_fullscreen(t);
        app.fullscreen = on;
    }

    fn onPortal(ctx: *anyopaque, fd: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        client.drain(fd);
        var r = app.portal.take() orelse return;
        defer {
            for (r.paths.items) |p| gpa.free(p);
            r.paths.deinit(gpa);
        }
        if (r.err) |e| return app.message("Image Viewer", "{s}", .{e});
        if (r.paths.items.len == 0) return;
        switch (r.kind) {
            .open => {
                var list: std.ArrayList([]const u8) = .empty;
                defer list.deinit(gpa);
                for (r.paths.items) |p| list.append(gpa, p) catch {};
                app.openPaths(list.items);
            },
            .save => if (app.edit != null and app.saveEdited(r.paths.items[0])) {
                app.leaveEdit();
                app.openPaths(&.{r.paths.items[0]});
            },
            .open_with => {},
        }
        app.win.redraw();
    }

    // ---- editing ----

    /// The formats an edited picture can be saved back as.
    fn canEdit(pic: *const Picture) bool {
        if (pic.anim != null or pic.is_svg) return false;
        for ([_][]const u8{ "PNG", "JPEG", "TIFF", "BMP", "ICO" }) |f| if (std.mem.eql(u8, f, pic.format)) return true;
        return false;
    }

    fn enterEdit(app: *App) void {
        if (app.edit != null) return;
        const pic = app.pic orelse return;
        if (!canEdit(pic)) {
            app.message("Edit", "Only PNG, JPEG, TIFF, BMP and ICO pictures can be edited. This picture is {s}.", .{if (pic.anim != null) "animated" else pic.format});
            return;
        }
        app.edit = .{ .crop = .full(@floatFromInt(pic.width), @floatFromInt(pic.height)) };
        app.rebuildEdit();
    }

    fn leaveEdit(app: *App) void {
        if (app.edit) |*e| e.deinit();
        app.edit = null;
        app.win.redraw();
    }

    /// Makes the edited picture's copies again after a turn or mirror.
    fn rebuildEdit(app: *App) void {
        const e = &(app.edit orelse return);
        const pic = app.pic orelse return app.leaveEdit();
        for (e.levels.items) |l| l.release();
        e.levels.clearRetainingCapacity();
        const full = picture.orient(pic.image(), picture.orientationOf(e.turns, e.mirror)) catch return app.leaveEdit();
        e.levels.append(gpa, full) catch return full.release();
        while (true) {
            const last = e.levels.items[e.levels.items.len - 1];
            if (last.width < 4 or last.height < 4) break;
            const half = picture.halve(last) catch break;
            e.levels.append(gpa, half) catch {
                half.release();
                break;
            };
        }
        const s = e.size();
        const vw = e.view.vw;
        const vh = e.view.vh;
        e.view.reset(s[0], s[1]);
        e.view.resize(vw, vh);
        e.serial +%= 1;
        app.win.redraw();
    }

    fn editTurn(app: *App, cw: bool) void {
        const e = &(app.edit orelse return);
        const s = e.size();
        e.crop = e.crop.turned(cw, s[0], s[1]);
        // After a mirror, a turn one way is a turn the other way first.
        if (cw != e.mirror) e.turns +%= 1 else e.turns -%= 1;
        app.rebuildEdit();
    }

    fn editMirror(app: *App, horizontal: bool) void {
        const e = &(app.edit orelse return);
        const s = e.size();
        e.crop = e.crop.mirrored(horizontal, s[0], s[1]);
        // Top to bottom is left to right and half a turn.
        if (!horizontal) e.turns +%= 2;
        e.mirror = !e.mirror;
        app.rebuildEdit();
    }

    fn resetEdit(app: *App) void {
        const e = &(app.edit orelse return);
        const pic = app.pic orelse return;
        e.turns = 0;
        e.mirror = false;
        e.ratio = 0;
        e.crop = .full(@floatFromInt(pic.width), @floatFromInt(pic.height));
        app.rebuildEdit();
    }

    fn setRatio(app: *App) void {
        const e = &(app.edit orelse return);
        const s = e.size();
        if (e.ratioValue()) |k| e.crop = crop.largest(e.crop, k, s[0], s[1]);
        e.serial +%= 1;
    }

    /// Writes the picture as edited to `dest`, in the format its name
    /// says, through a temporary file so a failure leaves it as it was.
    fn saveEdited(app: *App, dest: []const u8) bool {
        const e = &(app.edit orelse return false);
        const kind = saveType(dest) orelse {
            app.message("Save", "\"{s}\" cannot be saved: choose a name ending in .png, .jpg, .tif, .bmp or .ico.", .{std.fs.path.basename(dest)});
            return false;
        };
        const full = e.levels.items[0];
        const px = e.crop.pixels(full.width, full.height);
        var out = if (px[0] == 0 and px[1] == 0 and px[2] == full.width and px[3] == full.height)
            full.retain()
        else
            raster.getSubImage(full, px[0], px[1], px[2], px[3]) catch return false;
        defer out.release();
        if (std.mem.eql(u8, kind, "jpeg") and out.hasAlpha()) {
            const flat = flatten(out) catch return false;
            out.release();
            out = flat;
        }
        var tb: [std.fs.max_path_bytes]u8 = undefined;
        const tmp = std.fmt.bufPrintSentinel(&tb, "{s}/.{s}.saving-{d}", .{ std.fs.path.dirname(dest) orelse ".", std.fs.path.basename(dest), c.getpid() }, 0) catch return false;
        var kb: [8]u8 = undefined;
        const kz = std.fmt.bufPrintSentinel(&kb, "{s}", .{kind}, 0) catch return false;
        if (c.iv_pixbuf_save(tmp.ptr, kz.ptr, out.pixels().ptr, @intCast(out.width), @intCast(out.height), @intFromBool(out.hasAlpha())) == 0) {
            _ = c.unlink(tmp.ptr);
            app.message("Save", "\"{s}\" could not be written.", .{std.fs.path.basename(dest)});
            return false;
        }
        var db: [std.fs.max_path_bytes]u8 = undefined;
        const dz = std.fmt.bufPrintSentinel(&db, "{s}", .{dest}, 0) catch return false;
        if (c.rename(tmp.ptr, dz.ptr) != 0) {
            _ = c.unlink(tmp.ptr);
            app.message("Save", "\"{s}\" could not be replaced.", .{std.fs.path.basename(dest)});
            return false;
        }
        return true;
    }

    /// Saves over the picture shown and shows it as saved.
    fn saveReplace(app: *App) void {
        const p = gpa.dupe(u8, app.path orelse return) catch return;
        defer gpa.free(p);
        if (!app.saveEdited(p)) return;
        app.leaveEdit();
        app.evict(p);
        if (app.index) |i| app.showIndex(i);
    }

    fn saveAs(app: *App) void {
        const p = app.path orelse return;
        _ = app.portal.open(.save, std.fs.path.basename(p), std.fs.path.dirname(p));
    }

    // ---- drawing ----

    fn iconPx(app: *const App) u32 {
        return @intFromFloat(@round(16 * app.win.scale()));
    }

    /// A toolbar button showing theme icon `icon`.
    fn iconButton(app: *App, id: Id, r: Rect, icon: []const u8, o: ui.Context.ButtonOptions) bool {
        return app.toggleButton(id, r, icon, false, o);
    }

    /// An icon button that stays pushed in while what it shows is `on`.
    fn toggleButton(app: *App, id: Id, r: Rect, icon: []const u8, on: bool, o: ui.Context.ButtonOptions) bool {
        const u = &app.ui;
        const hit = u.button(id, r, "", o);
        if (u.painting() and on) ui.look.buttonFace(u.canvas(), &u.theme.palette, r, .pushed);
        if (u.painting()) if (app.icons.getFaded(icon, app.iconPx(), !o.enabled)) |img| {
            u.image(img, .{ .x = r.x + @divTrunc(r.w - 16, 2), .y = r.y + @divTrunc(r.h - 16, 2), .w = 16, .h = 16 });
        };
        return hit;
    }

    fn barHeight(app: *const App) i32 {
        return if (app.fullscreen) 0 else app.ui.theme.metrics.button_height + 10;
    }

    fn pass(app: *App) !void {
        const u = &app.ui;
        const width = app.win.width;
        const height = app.win.height;
        u.fill(.{ .w = width, .h = height }, u.theme.palette.gray);

        // While a dialog shows, the window only paints; the dialog has
        // the event.
        var held: ?ui.Event = null;
        if (app.dialog != .none) {
            held = u.event;
            u.event = .none;
        }
        const bar_h = app.barHeight();
        const status_h: i32 = if (app.toast != null) u.theme.metrics.button_height + 8 else 0;
        const props_w: i32 = if (app.show_props and app.pic != null and app.edit == null) @min(@divTrunc(width, 2), 15 * u.theme.metrics.row_height) else 0;
        const area: Rect = .{ .y = bar_h, .w = width - props_w, .h = height - bar_h - status_h };
        // Sized before the toolbar shows the zoom.
        app.view.setScale(app.win.scale());
        app.view.resize(@floatFromInt(area.w), @floatFromInt(area.h));
        if (bar_h > 0) {
            const bar: Rect = .{ .w = width, .h = bar_h };
            if (app.edit != null) try app.editBar(bar) else app.toolbar(bar);
        }
        if (props_w > 0) {
            const pr: Rect = .{ .x = width - props_w, .y = bar_h, .w = props_w, .h = height - bar_h - status_h };
            panels.properties(u, pr, app.pic.?, app.home, &app.props_top);
        }
        if (status_h > 0) app.statusBar(.{ .y = height - status_h, .w = width, .h = status_h });
        app.area = area;
        if (app.edit != null) app.editArea(area) else app.pictureArea(area);
        // Edged in the accent while a drop would open what is dragged.
        if (app.drop and u.painting()) for (0..3) |i| u.canvas().outline(area.inset(@intCast(i)), u.theme.palette.focus);
        if (held) |e| {
            u.event = e;
            app.dialogPass();
        }
        if (u.event == .key and app.dialog == .none) app.keys();
    }

    fn toolbar(app: *App, bar: Rect) void {
        const u = &app.ui;
        if (u.painting()) u.fill(.{ .x = bar.x, .y = bar.y + bar.h - 1, .w = bar.w, .h = 1 }, u.theme.palette.shade);
        const bh = u.theme.metrics.button_height;
        const y = bar.y + 5;
        const n = app.folder.names.items.len;
        const i = app.index orelse 0;
        const has = app.pic != null;
        var x: i32 = 6;
        if (app.iconButton(.of("tb-prev", 0), .{ .x = x, .y = y, .w = bh, .h = bh }, "go-previous-symbolic", .{ .enabled = app.index != null and i > 0 })) app.run(.previous);
        x += bh + 2;
        if (app.iconButton(.of("tb-next", 0), .{ .x = x, .y = y, .w = bh, .h = bh }, "go-next-symbolic", .{ .enabled = app.index != null and i + 1 < n })) app.run(.next);
        x += bh + 10;
        if (app.iconButton(.of("tb-rccw", 0), .{ .x = x, .y = y, .w = bh, .h = bh }, "object-rotate-left-symbolic", .{ .enabled = has })) app.run(.rotate_ccw);
        x += bh + 2;
        if (app.iconButton(.of("tb-rcw", 0), .{ .x = x, .y = y, .w = bh, .h = bh }, "object-rotate-right-symbolic", .{ .enabled = has })) app.run(.rotate_cw);
        x += bh + 10;
        if (app.iconButton(.of("tb-zout", 0), .{ .x = x, .y = y, .w = bh, .h = bh }, "zoom-out-symbolic", .{ .enabled = has })) app.run(.zoom_out);
        x += bh + 2;
        var zb: [16]u8 = undefined;
        const zt = if (has) std.fmt.bufPrint(&zb, "{d}%", .{@as(u32, @intFromFloat(@round(app.view.percent())))}) catch "" else "100%";
        const zw = u.buttonWidth("2000%", 0);
        app.zoom_button = .{ .x = x, .y = y, .w = zw, .h = bh };
        if (u.button(.of("tb-zoom", 0), app.zoom_button, zt, .{ .enabled = has, .menu = true })) app.zoomMenu();
        x += zw + 2;
        if (app.iconButton(.of("tb-zin", 0), .{ .x = x, .y = y, .w = bh, .h = bh }, "zoom-in-symbolic", .{ .enabled = has })) app.run(.zoom_in);
        x += bh + 2;
        if (app.iconButton(.of("tb-fit", 0), .{ .x = x, .y = y, .w = bh, .h = bh }, "zoom-fit-best-symbolic", .{ .enabled = has and !app.view.fit })) app.run(.zoom_fit);
        x += bh + 10;

        var rx = bar.w - 6 - bh;
        app.menu_button = .{ .x = rx, .y = y, .w = bh, .h = bh };
        if (app.iconButton(.of("tb-menu", 0), app.menu_button, "open-menu-symbolic", .{ .menu = true })) app.mainMenu(app.menu_button.x, app.menu_button.y + bh);
        rx -= bh + 2;
        if (app.toggleButton(.of("tb-props", 0), .{ .x = rx, .y = y, .w = bh, .h = bh }, "document-properties-symbolic", has and app.show_props, .{ .enabled = has })) app.run(.properties);
        rx -= bh + 2;
        if (app.iconButton(.of("tb-edit", 0), .{ .x = rx, .y = y, .w = bh, .h = bh }, "document-edit-symbolic", .{ .enabled = has and canEdit(app.pic.?) })) app.run(.edit);

        // The picture's place in its folder, under the title in the
        // window's middle, or as near it as the two groups leave room.
        if (u.painting() and app.index != null and rx - 10 > x) {
            var pb: [32]u8 = undefined;
            const t = std.fmt.bufPrint(&pb, "{d} of {d}", .{ i + 1, n }) catch "";
            const f = u.theme.fonts.normal;
            var fb: [256]u8 = undefined;
            const shown = ui.fit(f, t, rx - 10 - x, &fb);
            const tw = u.textWidth(f, shown);
            const ty = y + @divTrunc(bh - @as(i32, @intCast(f.height)), 2);
            const tx = std.math.clamp(@divTrunc(bar.w - tw, 2), x, @max(x, rx - 10 - tw));
            u.text(f, tx, ty, u.theme.palette.black, shown);
        }
    }

    fn editBar(app: *App, bar: Rect) !void {
        const u = &app.ui;
        if (u.painting()) u.fill(.{ .x = bar.x, .y = bar.y + bar.h - 1, .w = bar.w, .h = 1 }, u.theme.palette.shade);
        const bh = u.theme.metrics.button_height;
        const y = bar.y + 5;
        var x: i32 = 6;
        const cw = u.buttonWidth("Cancel", 72);
        if (u.button(.of("ed-cancel", 0), .{ .x = x, .y = y, .w = cw, .h = bh }, "Cancel", .{})) return app.leaveEdit();
        x += cw + 12;
        if (app.iconButton(.of("ed-rccw", 0), .{ .x = x, .y = y, .w = bh, .h = bh }, "object-rotate-left-symbolic", .{ .enabled = true })) app.editTurn(false);
        x += bh + 2;
        if (app.iconButton(.of("ed-rcw", 0), .{ .x = x, .y = y, .w = bh, .h = bh }, "object-rotate-right-symbolic", .{ .enabled = true })) app.editTurn(true);
        x += bh + 2;
        if (app.iconButton(.of("ed-fh", 0), .{ .x = x, .y = y, .w = bh, .h = bh }, "object-flip-horizontal-symbolic", .{ .enabled = true })) app.editMirror(true);
        x += bh + 2;
        if (app.iconButton(.of("ed-fv", 0), .{ .x = x, .y = y, .w = bh, .h = bh }, "object-flip-vertical-symbolic", .{ .enabled = true })) app.editMirror(false);
        x += bh + 12;
        const names = comptime blk: {
            var n: [crop.ratios.len][]const u8 = undefined;
            for (crop.ratios, 0..) |r, i| n[i] = r.name;
            break :blk n;
        };
        const pw = u.popUpWidth(&names, 90);
        if (app.edit) |*e| {
            if (try u.popUp(.of("ed-ratio", 0), .{ .x = x, .y = y + @divTrunc(bh - u.theme.metrics.field_height, 2), .w = pw, .h = u.theme.metrics.field_height }, &e.ratio, .{ .items = &names })) app.setRatio();
        }
        x += pw + 8;
        const rw = u.buttonWidth("Reset", 72);
        if (u.button(.of("ed-reset", 0), .{ .x = x, .y = y, .w = rw, .h = bh }, "Reset", .{})) app.resetEdit();

        const sw = u.buttonWidth("Save", 72);
        const aw = u.buttonWidth("Save As…", 72);
        var rx = bar.w - 6 - sw;
        if (u.button(.of("ed-save", 0), .{ .x = rx, .y = y, .w = sw, .h = bh }, "Save", .{})) return app.saveReplace();
        rx -= aw + 6;
        if (u.button(.of("ed-saveas", 0), .{ .x = rx, .y = y, .w = aw, .h = bh }, "Save As…", .{})) app.saveAs();
    }

    fn statusBar(app: *App, r: Rect) void {
        const u = &app.ui;
        const t = &(app.toast orelse return);
        if (u.painting()) u.fill(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, u.theme.palette.shade);
        const bh = u.theme.metrics.button_height;
        const uw = u.buttonWidth("Undo", 72);
        var right = r.x + r.w - 6;
        if (t.trashed != null) {
            right -= uw;
            if (u.button(.of("toast-undo", 0), .{ .x = right, .y = r.y + 4, .w = uw, .h = bh }, "Undo", .{})) return app.undoTrash();
            right -= 6;
        }
        if (u.painting()) {
            const f = u.theme.fonts.normal;
            var fb: [256]u8 = undefined;
            u.text(f, r.x + 10, r.y + @divTrunc(r.h - @as(i32, @intCast(f.height)), 2), u.theme.palette.black, ui.fit(f, t.text(), right - r.x - 16, &fb));
        }
    }

    fn rgb(c3: [3]u8) ui.Color {
        return .{ .r = c3[0], .g = c3[1], .b = c3[2] };
    }

    /// Draws `levels` as view `v` shows them in `r`, rendered again only
    /// when something changed.
    fn drawRendered(app: *App, r: Rect, levels: []const *raster.Image, v: *const View, key: Rendered.Key, o: render.Options) void {
        const u = &app.ui;
        if (!u.painting() or r.w <= 0 or r.h <= 0) return;
        const s = app.win.scale();
        const dev = struct {
            fn f(sc: f32, x: i32) i32 {
                return @intFromFloat(@round(@as(f32, @floatFromInt(x)) * sc));
            }
        }.f;
        const dw = dev(s, r.x + r.w) - dev(s, r.x);
        const dh = dev(s, r.y + r.h) - dev(s, r.y);
        if (dw <= 0 or dh <= 0) return;
        var k = key;
        k.w = @intCast(dw);
        k.h = @intCast(dh);
        if (app.rendered) |rd| if (!std.meta.eql(rd.key, k)) {
            rd.img.release();
            app.rendered = null;
        };
        if (app.rendered == null) {
            const img = render.render(gpa, levels, v, k.w, k.h, o) catch return;
            app.rendered = .{ .img = img, .key = k };
        }
        u.image(app.rendered.?.img, r);
    }

    fn pictureArea(app: *App, r: Rect) void {
        const u = &app.ui;
        const id: Id = .of("picture", 0);
        const bg = if (app.pic) |p| p.background else picture.background_default;
        u.fill(r, rgb(bg));
        if (app.pic) |pic| {
            const shade = u.theme.palette.shade;
            app.drawRendered(r, pic.levels.items, &app.view, .{
                .pic = pic,
                .frame = app.frame,
                .view = app.view,
                .w = 0,
                .h = 0,
                .edit = null,
                .keep = null,
                .background = bg,
            }, .{ .background = bg, .smooth = pic.is_svg, .edge = if (pic.alpha) null else .{ shade.r, shade.g, shade.b } });
        } else app.emptyState(r);

        // The pointer over the picture: a right click opens the menu, a
        // double click goes fullscreen, a drag moves a picture larger
        // than the view, or drags out one that fits.
        if (u.event == .press and u.event.press.button == c.BTN_RIGHT and r.contains(u.pointer)) {
            u.event = .none;
            app.mainMenu(u.pointer.x, u.pointer.y);
        }
        if (app.pic == null) return;
        if (u.event == .scroll and r.contains(u.pointer)) u.event = .none;
        if (u.pressIn(id, r)) |p| {
            app.hold = .{ .last = p, .start = p, .moved = false };
            if (u.double_click) {
                app.hold = null;
                app.run(.fullscreen);
            }
        }
        if (u.dragging(id)) if (app.hold) |*h| {
            const dx = u.pointer.x - h.last.x;
            const dy = u.pointer.y - h.last.y;
            h.last = u.pointer;
            if (@abs(u.pointer.x - h.start.x) + @abs(u.pointer.y - h.start.y) > 6) h.moved = true;
            if (app.view.pannable()) {
                app.view.pan(@floatFromInt(dx), @floatFromInt(dy));
                u.changed = true;
            } else if (h.moved) {
                app.hold = null;
                app.dragOut();
            }
        };
        if (u.released(id)) app.hold = null;
        if (r.contains(u.pointer) and app.view.pannable()) u.cursor = if (app.hold != null) .grabbing else .grab;
    }

    /// Drags the picture's file out to another program.
    fn dragOut(app: *App) void {
        const pic = app.pic orelse return;
        const u = files.uri(pic.path) catch return;
        defer gpa.free(u);
        var list_buf: [std.fs.max_path_bytes * 3 + 8]u8 = undefined;
        const list = std.fmt.bufPrint(&list_buf, "{s}\r\n", .{u}) catch return;
        const items = [_]client.PayloadItem{.{ .mime = "text/uri-list", .data = list }};
        app.ui.active = null;
        app.dragging_out = true;
        const px: u32 = @intFromFloat(@round(32 * app.win.scale()));
        app.disp.startDrag(app.win, .{ .items = &items }, app.icons.get("image-x-generic-symbolic", px), .{ 32, 32 }, 16, 16, .{ .ctx = app, .f = onDragDone });
    }

    fn onDragDone(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.dragging_out = false;
        app.win.redraw();
    }

    fn emptyState(app: *App, r: Rect) void {
        const u = &app.ui;
        const black = u.theme.palette.black;
        var title: []const u8 = "Open Images";
        var text: []const u8 = "Drag and drop images here";
        var button = true;
        if (app.err) |e| {
            title = "Could Not Load Image";
            text = picture.describe(e);
            button = false;
        } else if (app.path != null) {
            title = "";
            text = "Loading…";
            button = false;
        }
        const tf = u.theme.title;
        const lh = u.theme.metrics.line_height;
        const bh = u.theme.metrics.button_height;
        // The viewer's own icon over the invitation to open pictures.
        const icon = if (button) app.icons.get("waystep-image-viewer", u.devicePixels(64)) else null;
        const icon_h: i32 = if (icon != null) 64 + 12 else 0;
        // Wrapped where the window is narrower than the text.
        const f = u.theme.fonts.normal;
        const text_w = r.w - 32;
        const text_h = @max(lh, ui.textHeight(f, text, text_w, true));
        const total = icon_h + @as(i32, @intCast(tf.height)) + 12 + text_h + if (button) 16 + bh else 0;
        var y = r.y + @divTrunc(r.h - total, 2);
        if (u.painting()) if (icon) |img| u.image(img, .{ .x = r.x + @divTrunc(r.w - 64, 2), .y = y, .w = 64, .h = 64 });
        y += icon_h;
        if (u.painting()) {
            if (title.len > 0) u.text(tf, r.x + @divTrunc(r.w - u.textWidth(tf, title), 2), y, black, title);
            y += @as(i32, @intCast(tf.height)) + 12;
            ui.paintText(u.canvas(), f, r.x + 16, y, text_w, .center, u.theme.palette.secondary, true, text);
        } else y += @as(i32, @intCast(tf.height)) + 12;
        y += text_h + 16;
        if (button) {
            const bw = u.buttonWidth("Open…", 96);
            if (u.button(.of("empty-open", 0), .{ .x = r.x + @divTrunc(r.w - bw, 2), .y = y, .w = bw, .h = bh }, "Open…", .{})) app.run(.open);
        }
    }

    /// The crop's rectangle on the editing view.
    fn cropOnView(e: *const Edit) crop.Rect {
        const vr = e.view.rect();
        const z = e.view.zoom;
        return .{ .x = vr[0] + e.crop.x * z, .y = vr[1] + e.crop.y * z, .w = e.crop.w * z, .h = e.crop.h * z };
    }

    fn editArea(app: *App, r: Rect) void {
        const u = &app.ui;
        const e = &app.edit.?;
        const pic = app.pic orelse return;
        const bg = pic.background;
        u.fill(r, rgb(bg));
        e.view.setScale(app.win.scale());
        e.view.resize(@floatFromInt(r.w), @floatFromInt(r.h));
        // Best fit may enlarge a small picture to edit it.
        if (e.view.fit) {
            e.view.zoom = @min(@max(1, e.view.native * 4), @min((e.view.vw - 2 * e.view.margin) / e.view.turnedWidth(), (e.view.vh - 2 * e.view.margin) / e.view.turnedHeight()));
        }
        const cv = cropOnView(e);
        const keep: [4]f64 = .{ cv.x, cv.y, cv.w, cv.h };
        app.drawRendered(r, e.levels.items, &e.view, .{
            .pic = pic,
            .frame = 0,
            .view = e.view,
            .w = 0,
            .h = 0,
            .edit = e.serial,
            .keep = keep,
            .background = bg,
        }, .{ .background = bg, .keep = keep, .frame = 1.5 });

        const id: Id = .of("edit-crop", 0);
        const local = struct {
            fn at(rr: Rect, p: ui.Point) [2]f64 {
                return .{ @floatFromInt(p.x - rr.x), @floatFromInt(p.y - rr.y) };
            }
        };
        if (u.event == .scroll and r.contains(u.pointer)) u.event = .none;
        if (u.pressIn(id, r)) |p| {
            e.handle = crop.hit(cv, local.at(r, p), 10);
            e.start = e.crop;
            e.press = local.at(r, p);
        }
        if (u.dragging(id) and e.handle != .none) {
            const p = local.at(r, u.pointer);
            const s = e.size();
            e.crop = crop.drag(e.start, e.handle, (p[0] - e.press[0]) / e.view.zoom, (p[1] - e.press[1]) / e.view.zoom, s[0], s[1], e.ratioValue());
            u.changed = true;
        }
        if (u.released(id)) e.handle = .none;
        if (r.contains(u.pointer) or e.handle != .none) {
            const h = if (e.handle != .none) e.handle else crop.hit(cv, local.at(r, u.pointer), 10);
            u.cursor = switch (h) {
                .none => .default,
                .move => if (e.handle == .move) .grabbing else .grab,
                .n, .s => .ns_resize,
                .e, .w => .ew_resize,
                .ne, .sw => .nesw_resize,
                .nw, .se => .nwse_resize,
            };
        }
    }

    // ---- menus ----

    fn mainMenu(app: *App, x: i32, y: i32) void {
        const a = app.menus.alloc();
        app.menus.close();
        const has = app.pic != null and app.edit == null;
        const id = struct {
            fn f(cmd: Cmd) usize {
                return @intFromEnum(cmd);
            }
        }.f;
        const items = [_]menu.Item{
            .{ .label = "Open…", .key = "Ctrl+O", .id = id(.open) },
            .{ .label = "New Window", .key = "Ctrl+N", .id = id(.new_window) },
            .{ .separator = true },
            .{ .label = "Open With…", .key = "Ctrl+Shift+O", .id = id(.open_with), .enabled = has },
            .{ .label = "Edit", .key = "E", .id = id(.edit), .enabled = has and canEdit(app.pic.?) },
            .{ .label = "Set as Background", .key = "Ctrl+F8", .id = id(.set_background), .enabled = has },
            .{ .label = "Copy", .key = "Ctrl+C", .id = id(.copy), .enabled = has },
            .{ .label = "Move to Trash", .key = "Delete", .id = id(.trash), .enabled = app.path != null and app.edit == null },
            .{ .label = "Delete Permanently…", .key = "Shift+Delete", .id = id(.delete), .enabled = app.path != null and app.edit == null },
            .{ .separator = true },
            .{ .label = "Properties", .key = "F9", .id = id(.properties), .check = app.show_props, .enabled = has },
            .{ .label = "Fullscreen", .key = "F11", .id = id(.fullscreen), .check = app.fullscreen },
            .{ .separator = true },
            .{ .label = "Keyboard Shortcuts", .key = "Ctrl+?", .id = id(.shortcuts) },
            .{ .label = "About Image Viewer", .id = id(.about) },
        };
        const list = a.dupe(menu.Item, &items) catch return;
        app.menus.open(app.win, .{ .anchor = .{ x, y, 1, 1 } }, list, 0, null, app.target());
    }

    fn zoomMenu(app: *App) void {
        const a = app.menus.alloc();
        app.menus.close();
        // The zoom shown now is checked; at best fit, only that is.
        const at: i32 = if (app.view.fit) 0 else @intFromFloat(@round(app.view.percent()));
        const items = [_]menu.Item{
            .{ .label = "Best Fit", .key = "Ctrl+0", .id = @intFromEnum(Cmd.zoom_fit), .check = app.view.fit },
            .{ .label = "100%", .key = "Ctrl+1", .id = @intFromEnum(Cmd.zoom_100), .check = at == 100 },
            .{ .label = "200%", .key = "Ctrl+2", .id = @intFromEnum(Cmd.zoom_200), .check = at == 200 },
            .{ .label = "300%", .id = @intFromEnum(Cmd.zoom_300), .check = at == 300 },
        };
        const list = a.dupe(menu.Item, &items) catch return;
        const b = app.zoom_button;
        app.menus.open(app.win, .{ .anchor = .{ b.x, b.y + b.h, b.w, 1 } }, list, b.w, null, app.target());
    }

    // ---- keys ----

    fn keys(app: *App) void {
        const u = &app.ui;
        const k = u.event.key;
        const m = k.mods;
        u.event = .none;
        if (app.edit != null) return app.editKeys(k.key, m);
        const step: f64 = @floatFromInt(@max(20, @divTrunc(@min(app.area.w, app.area.h), 10)));
        switch (k.key) {
            .left => if (m.ctrl) app.view.pan(step, 0) else app.go(-1),
            .right => if (m.ctrl) app.view.pan(-step, 0) else app.go(1),
            .up => if (m.ctrl) app.view.pan(0, step),
            .down => if (m.ctrl) app.view.pan(0, -step),
            .home => if (app.folder.names.items.len > 0) app.showIndex(0),
            .end => if (app.folder.names.items.len > 0) app.showIndex(app.folder.names.items.len - 1),
            .delete => app.run(if (m.shift) .delete else .trash),
            .escape => if (app.fullscreen) app.setFullscreen(false),
            .enter => if (m.alt) app.run(.properties),
            .char => |ch0| {
                const ch = if (ch0 < 128) std.ascii.toLower(@intCast(ch0)) else 0;
                const cmd: Cmd = if (m.ctrl) switch (ch) {
                    'o' => if (m.shift) .open_with else .open,
                    'n' => .new_window,
                    'c' => .copy,
                    'r' => if (m.shift) .rotate_ccw else .rotate_cw,
                    'w' => .close,
                    'q' => .quit,
                    '0' => .zoom_fit,
                    '1' => .zoom_100,
                    '2' => .zoom_200,
                    '+', '=' => .zoom_in,
                    '-' => .zoom_out,
                    '?', '/' => .shortcuts,
                    else => .none,
                } else switch (ch) {
                    '0' => .zoom_fit,
                    '1' => .zoom_100,
                    '2' => .zoom_200,
                    '+', '=' => .zoom_in,
                    '-' => .zoom_out,
                    'e' => .edit,
                    else => .none,
                };
                app.run(cmd);
            },
            .other => |sym| switch (sym) {
                c.XKB_KEY_F8 => if (m.ctrl) app.run(.set_background),
                c.XKB_KEY_F9 => app.run(.properties),
                c.XKB_KEY_F10, c.XKB_KEY_Menu => app.mainMenu(app.menu_button.x, app.menu_button.y + app.menu_button.h),
                c.XKB_KEY_F11 => app.run(.fullscreen),
                c.XKB_KEY_F1 => app.run(.shortcuts),
                c.XKB_KEY_KP_Add => app.run(.zoom_in),
                c.XKB_KEY_KP_Subtract => app.run(.zoom_out),
                c.XKB_KEY_Page_Down => app.go(1),
                c.XKB_KEY_Page_Up => app.go(-1),
                else => {},
            },
            else => {},
        }
        u.changed = true;
        app.win.redraw();
    }

    fn editKeys(app: *App, key: ui.Key, m: ui.Mods) void {
        switch (key) {
            .escape => app.leaveEdit(),
            .enter => if (m.ctrl) app.saveReplace(),
            .char => |ch0| {
                const ch = if (ch0 < 128) std.ascii.toLower(@intCast(ch0)) else 0;
                if (m.ctrl) switch (ch) {
                    's' => if (m.shift) app.saveAs() else app.saveReplace(),
                    'r' => app.editTurn(!m.shift),
                    else => {},
                } else switch (ch) {
                    'h' => app.editMirror(true),
                    'v' => app.editMirror(false),
                    else => {},
                }
            },
            else => {},
        }
        app.ui.changed = true;
        app.win.redraw();
    }

    // ---- touchpad and wheel ----

    fn onPrecise(ctx: *anyopaque, ev: client.Precise) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        const a = switch (ev) {
            .axis => |a| a,
            else => return,
        };
        if (app.dialog != .none or app.menus.isOpen() or app.edit != null or app.pic == null) return;
        const r = app.area;
        if (!r.contains(.{ .x = a.x, .y = a.y })) return;
        const at: [2]f64 = .{ @floatFromInt(a.x - r.x), @floatFromInt(a.y - r.y) };
        const v = &app.view;
        const wheel = a.source == .wheel or a.notches_y != 0;
        if (wheel) {
            // The wheel zooms at the pointer, as in Loupe.
            const n: f64 = if (a.notches_y != 0) @floatFromInt(a.notches_y) else std.math.sign(a.dy);
            if (n != 0) v.zoomAt(v.zoom * std.math.pow(f64, view_mod.step_wheel, -n), at);
        } else if (app.disp.mods.ctrl) {
            v.zoomAt(v.zoom * std.math.pow(f64, 1.005, -a.dy), at);
        } else if (v.pannable()) {
            v.pan(-a.dx, -a.dy);
        } else {
            // A sideways swipe on a picture that fits turns the page.
            app.swipe += a.dx;
            if (@abs(app.swipe) > 150) {
                app.go(if (app.swipe > 0) 1 else -1);
                app.swipe = 0;
            }
        }
        if (a.stop_x) app.swipe = 0;
        app.win.redraw();
    }

    // ---- dialogs ----

    /// A dialog's frame at `r`.
    fn dialogFrame(app: *App, r: Rect) void {
        const u = &app.ui;
        u.cursor = .default;
        if (!u.painting()) return;
        if (app.paint_to != null) app.top_rect = r;
        u.fill(r, u.theme.palette.gray);
        u.canvas().outline(r, u.theme.palette.black);
        u.relief(r.inset(1), .raised);
    }

    fn dialogPass(app: *App) void {
        const u = &app.ui;
        const m = u.theme.metrics;
        const bh = m.button_height;
        const bw = u.buttonWidth("Cancel", 84);
        if (app.dialog == .shortcuts) return app.shortcutsDialog();
        const w: i32 = @min(app.win.width - 24, @divTrunc(420 * m.row_height, 20));
        const inner_w = w - 32;
        var title: []const u8 = "";
        var text: []const u8 = "";
        switch (app.dialog) {
            .none, .shortcuts => return,
            .confirm_delete => {
                title = "Permanently Delete Image?";
                text = std.fmt.bufPrint(&app.message_buf, "\"{s}\" will be deleted at once, without going to the Trash. It cannot be undone.", .{if (app.path) |p| std.fs.path.basename(p) else ""}) catch "";
            },
            .message => |msg| {
                title = msg.title;
                text = msg.text;
            },
            .about => {
                title = "Image Viewer";
                text = "Version " ++ build_options.version ++ "\n\nShows your pictures and steps through the rest of their folder. Zoom, pan and turn them, crop and mirror them and save the result, and see when, where and with what camera a photo was taken.\n\nGPL-2.0-or-later.";
            },
        }
        const text_h = u.wrapHeight(null, inner_w, text);
        const h = 16 + m.line_height + 8 + text_h + 16 + bh + 16;
        const r: Rect = .{ .x = @divTrunc(app.win.width - w, 2), .y = @divTrunc(app.win.height - h, 2), .w = w, .h = h };
        app.dialogFrame(r);
        u.text(u.theme.fonts.bold, r.x + 16, r.y + 16, u.theme.palette.black, title);
        u.label(.{ .x = r.x + 12, .y = r.y + 16 + m.line_height + 8, .w = inner_w + 8, .h = text_h }, text, .{ .wrap = true });
        const by = r.y + r.h - 16 - bh;
        const right = r.x + r.w - 16;
        var ok = false;
        var cancel = false;
        if (app.dialog == .confirm_delete) {
            const dw = u.buttonWidth("Delete", 84);
            if (u.button(.of("dlg-cancel", 0), .{ .x = right - dw - 8 - bw, .y = by, .w = bw, .h = bh }, "Cancel", .{})) cancel = true;
            if (u.button(.of("dlg-delete", 0), .{ .x = right - dw, .y = by, .w = dw, .h = bh }, "Delete", .{})) ok = true;
        } else if (u.button(.of("dlg-ok", 0), .{ .x = right - bw, .y = by, .w = bw, .h = bh }, if (app.dialog == .about) "Close" else "OK", .{})) cancel = true;
        if (u.event == .key) switch (u.event.key.key) {
            .escape => cancel = true,
            .enter => if (app.dialog == .confirm_delete) {
                ok = true;
            } else {
                cancel = true;
            },
            else => {},
        };
        u.event = .none;
        if (ok or cancel) {
            const d = app.dialog;
            app.dialog = .none;
            u.changed = true;
            if (ok and d == .confirm_delete) app.deleteNow();
        }
    }

    fn shortcutsDialog(app: *App) void {
        const u = &app.ui;
        const m = u.theme.metrics;
        const groups = panels.shortcuts;
        const f = u.theme.fonts.normal;
        const bold = u.theme.fonts.bold;
        var key_w: i32 = 0;
        var act_w: i32 = 0;
        for (groups) |g| {
            for (g.items) |it| {
                key_w = @max(key_w, u.textWidth(f, it[0]));
                act_w = @max(act_w, u.textWidth(f, it[1]));
            }
        }
        const col_w = key_w + 16 + act_w;
        const lh = m.line_height + 2;
        const gap = 10;
        // Two columns, split at the group that leaves the taller one
        // shortest.
        const columnHeight = struct {
            fn of(gs: []const panels.Group, line_h: i32) i32 {
                var sum: i32 = -gap;
                for (gs) |g| sum += gap + (1 + @as(i32, @intCast(g.items.len))) * line_h;
                return sum;
            }
        }.of;
        var split: usize = 1;
        var columns_h: i32 = std.math.maxInt(i32);
        for (1..groups.len) |i| {
            const tall = @max(columnHeight(groups[0..i], lh), columnHeight(groups[i..], lh));
            if (tall < columns_h) {
                split = i;
                columns_h = tall;
            }
        }
        const w = @min(app.win.width - 24, 2 * col_w + 32 + 24);
        const bh = m.button_height;
        const h = @min(app.win.height - 24, 16 + m.line_height + 12 + columns_h + 16 + bh + 16);
        const r: Rect = .{ .x = @divTrunc(app.win.width - w, 2), .y = @divTrunc(app.win.height - h, 2), .w = w, .h = h };
        app.dialogFrame(r);
        u.text(bold, r.x + 16, r.y + 16, u.theme.palette.black, "Keyboard Shortcuts");
        if (u.painting()) {
            const top = r.y + 16 + m.line_height + 12;
            var x = r.x + 16;
            var y = top;
            for (groups, 0..) |g, i| {
                if (i == split) {
                    x += col_w + 24;
                    y = top;
                }
                u.text(bold, x, y, u.theme.palette.secondary, g.title);
                y += lh;
                for (g.items) |it| {
                    u.text(f, x, y, u.theme.palette.black, it[1]);
                    u.text(f, x + col_w - u.textWidth(f, it[0]), y, u.theme.palette.secondary, it[0]);
                    y += lh;
                }
                y += gap;
            }
        }
        const bw = u.buttonWidth("Close", 84);
        var close = u.button(.of("dlg-close", 0), .{ .x = r.x + r.w - 16 - bw, .y = r.y + r.h - 16 - bh, .w = bw, .h = bh }, "Close", .{});
        if (u.event == .key and (u.event.key.key == .escape or u.event.key.key == .enter)) close = true;
        u.event = .none;
        if (close) {
            app.dialog = .none;
            u.changed = true;
        }
    }

    // ---- the window's callbacks ----

    pub fn paint(ctx: *anyopaque, p: *ui.Paint) ?ui.Rect {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.paint_to = p;
        app.top_rect = null;
        defer app.paint_to = null;
        app.ui.begin(.none, p.surface());
        app.pass() catch |e| std.log.err("drawing the window: {t}", .{e});
        app.ui.end();
        app.ui.changed = false;
        return app.top_rect;
    }

    pub fn overlay(ctx: *anyopaque, p: *ui.Paint) ?ui.Rect {
        const app: *App = @ptrCast(@alignCast(ctx));
        return app.ui.overlay(p.surface());
    }

    pub fn input(ctx: *anyopaque, ev: client.Input) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        if (ev == .key and app.menus.isOpen()) {
            _ = app.menus.key(ev.key.sym);
            return;
        }
        const u = &app.ui;
        const e = client.uiEvent(u, ev) orelse return;
        u.begin(e, null);
        app.pass() catch |err| std.log.err("handling input: {t}", .{err});
        u.end();
        app.win.redrawAfter(u, e);
    }

    pub fn precise(ctx: *anyopaque, ev: client.Precise) void {
        onPrecise(ctx, ev);
    }

    pub fn onClose(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.disp.quit();
    }

    pub fn onResized(ctx: *anyopaque, _: i32, _: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.win.redraw();
    }

    /// Pictures dropped on the window are opened.
    pub fn onDnd(ctx: *anyopaque, ev: client.Dnd) client.DndReply {
        const app: *App = @ptrCast(@alignCast(ctx));
        const over = (ev == .enter or ev == .motion) and !app.dragging_out;
        if (over != app.drop) {
            app.drop = over;
            app.win.redraw();
        }
        switch (ev) {
            .enter, .motion => return .copy,
            .leave => return .none,
            .drop => |d| {
                const uris = d.uris orelse return .none;
                var list = files.parseUriList(uris);
                defer {
                    for (list.items) |p| gpa.free(p);
                    list.deinit(gpa);
                }
                var paths: std.ArrayList([]const u8) = .empty;
                defer paths.deinit(gpa);
                for (list.items) |p| paths.append(gpa, p) catch {};
                app.openPaths(paths.items);
                return .copy;
            },
        }
    }

    /// Watches the descriptors the window's work comes back on.
    pub fn watch(app: *App) void {
        app.disp.watch(app.loader_fd, app, onLoaded);
        app.disp.watch(app.portal_fd, app, onPortal);
        app.disp.watch(app.anim_fd, app, onAnimation);
        app.disp.watch(app.toast_fd, app, onToastTimer);
        app.disp.watch(app.notify_fd, app, onFolderEvent);
    }
};

const build_options = @import("build_options");

/// gdk-pixbuf's saver for a file name's extension.
fn saveType(path: []const u8) ?[]const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return null;
    const ext = path[dot + 1 ..];
    const types = [_][2][]const u8{
        .{ "png", "png" },  .{ "jpg", "jpeg" }, .{ "jpeg", "jpeg" }, .{ "jpe", "jpeg" },
        .{ "tif", "tiff" }, .{ "tiff", "tiff" }, .{ "bmp", "bmp" },   .{ "ico", "ico" },
    };
    for (types) |t| if (std.ascii.eqlIgnoreCase(ext, t[0])) return t[1];
    return null;
}

/// `img` over white, without its alpha, for JPEG.
fn flatten(img: *const raster.Image) !*raster.Image {
    const out = try raster.Image.create(gpa, img.width, img.height, false);
    const s = img.pixels();
    const d = out.pixels();
    for (0..@as(usize, img.width) * img.height) |i| {
        const a: u32 = s[i * 4 + 3];
        for (0..3) |k| d[i * 3 + k] = @intCast((@as(u32, s[i * 4 + k]) * a + 255 * (255 - a) + 127) / 255);
    }
    return out;
}

test "save types follow the name's extension" {
    try std.testing.expectEqualStrings("jpeg", saveType("/a/b.JPG").?);
    try std.testing.expectEqualStrings("png", saveType("x.png").?);
    try std.testing.expect(saveType("x.webp") == null);
}
