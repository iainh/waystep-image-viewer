//! What the window shows beside the picture: the toolbar's icons from
//! the user's icon theme, the properties Loupe lists for a picture, and
//! the keyboard shortcuts.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Ui = ui.Context;
const Rect = ui.Rect;
const raster = toolkit.raster;
const icon_theme = toolkit.icon_theme;
const Picture = @import("picture.zig").Picture;
const files = @import("files.zig");

const gpa = std.heap.c_allocator;

/// Icons from the user's icon theme, then Adwaita, which has every
/// symbolic icon the toolbar uses; loaded once at each size.
pub const Icons = struct {
    lookup: icon_theme.Lookup,
    arena: std.heap.ArenaAllocator,
    cache: std.StringHashMapUnmanaged(?*raster.Image) = .empty,
    /// The colour symbolic icons are drawn in: the text's.
    fg: ui.Color = .gray(0),

    pub fn init(io: std.Io, env: *const std.process.Environ.Map, home: []const u8) Icons {
        const theme = icon_theme.userTheme(gpa, io, env, home) catch null;
        defer if (theme) |t| gpa.free(t);
        const fallbacks = [_][]const u8{"Adwaita"};
        return .{ .lookup = .init(gpa, io, env, home, theme orelse "Adwaita", &fallbacks), .arena = .init(gpa) };
    }

    /// Icon `name` at `px` device pixels, faded for a disabled control;
    /// null when no theme has it.
    pub fn getFaded(ic: *Icons, name: []const u8, px: u32, faded: bool) ?*raster.Image {
        if (!faded) return ic.get(name, px);
        var kbuf: [160]u8 = undefined;
        const key = std.fmt.bufPrint(&kbuf, "{s}@{d}/faded", .{ name, px }) catch return null;
        if (ic.cache.get(key)) |v| return v;
        const img: ?*raster.Image = if (ic.get(name, px)) |src| blk: {
            if (!src.hasAlpha()) break :blk null;
            const f = raster.cloneImage(src) catch break :blk null;
            const pxs = f.pixels();
            var i: usize = 3;
            while (i < pxs.len) : (i += 4) pxs[i] = @intCast(@as(u32, pxs[i]) * 35 / 100);
            break :blk f;
        } else null;
        const a = ic.arena.allocator();
        const k = a.dupe(u8, key) catch return img;
        ic.cache.put(a, k, img) catch {};
        return img;
    }

    /// Icon `name` at `px` device pixels; null when no theme has it.
    pub fn get(ic: *Icons, name: []const u8, px: u32) ?*raster.Image {
        var kbuf: [160]u8 = undefined;
        const key = std.fmt.bufPrint(&kbuf, "{s}@{d}", .{ name, px }) catch return null;
        if (ic.cache.get(key)) |v| return v;
        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        const img: ?*raster.Image = if (ic.lookup.find(name, px, &pbuf)) |path|
            raster.loadImage(gpa, path, .{ .svg_size = px }) catch null
        else
            null;
        if (img) |i| if (std.mem.endsWith(u8, name, "-symbolic")) recolor(i, ic.fg);
        const a = ic.arena.allocator();
        const k = a.dupe(u8, key) catch return img;
        ic.cache.put(a, k, img) catch {};
        return img;
    }
};

/// A symbolic icon in `fg`, as GTK draws them: themes draw them in any
/// colour (often light gray, #bebebe) for the toolkit to recolour, so
/// only their shape, the alpha, is kept.
pub fn recolor(img: *raster.Image, fg: ui.Color) void {
    if (!img.hasAlpha()) return;
    const px = img.pixels();
    var i: usize = 0;
    while (i < px.len) : (i += 4) px[i..][0..3].* = .{ fg.r, fg.g, fg.b };
}

test "a symbolic icon takes the text's colour and keeps its shape" {
    const img = try raster.Image.create(gpa, 2, 1, true);
    defer img.release();
    img.pixels()[0..8].* = .{ 0xbe, 0xbe, 0xbe, 255, 0xbe, 0xbe, 0xbe, 40 };
    recolor(img, .{ .r = 1, .g = 2, .b = 3 });
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 255, 1, 2, 3, 40 }, img.pixels()[0..8]);
}

/// A property: its title and value.
const Row = struct { []const u8, []const u8 };

/// Not a property but a line, between those of the picture, its file,
/// how it was taken and who made it.
const line: Row = .{ "", "" };
const line_height = 11;

/// Ends a group of rows with a line, unless it is empty.
fn endGroup(a: std.mem.Allocator, list: *std.ArrayList(Row)) void {
    if (list.items.len > 0 and list.getLast()[0].len > 0) list.append(a, line) catch {};
}

/// The rows Loupe shows for `pic`, those it knows, in `a`.
fn rows(a: std.mem.Allocator, pic: *const Picture, home: []const u8) []const Row {
    var out: std.ArrayList(Row) = .empty;
    const add = struct {
        fn f(list: *std.ArrayList(Row), al: std.mem.Allocator, title: []const u8, value: ?[]const u8) void {
            const v = value orelse return;
            if (v.len == 0) return;
            list.append(al, .{ title, v }) catch {};
        }
    }.f;
    const e = &pic.info;
    const mp = @as(f64, @floatFromInt(@as(u64, pic.width) * pic.height)) / 1e6;
    add(&out, a, "Image Size", std.fmt.allocPrint(a, "{d} × {d} ({d:.1} MP)", .{ pic.width, pic.height, mp }) catch null);
    if (e.dpi) |dpi| {
        const wcm = @as(f64, @floatFromInt(pic.width)) / dpi * 2.54;
        const hcm = @as(f64, @floatFromInt(pic.height)) / dpi * 2.54;
        add(&out, a, "Physical Size", std.fmt.allocPrint(a, "{d:.1} cm × {d:.1} cm", .{ wcm, hcm }) catch null);
        add(&out, a, "Pixel Density", std.fmt.allocPrint(a, "{d:.0} ppi", .{dpi}) catch null);
    }
    const kind: []const u8 = if (pic.anim != null) " (Animated)" else if (pic.alpha) " (Transparent)" else "";
    add(&out, a, "Image Format", std.fmt.allocPrint(a, "{s}{s}", .{ pic.format, kind }) catch null);
    endGroup(a, &out);
    var st: c.struct_stat = undefined;
    if (c.stat(pic.path.ptr, &st) == 0) {
        var sb: [32]u8 = undefined;
        add(&out, a, "File Size", a.dupe(u8, files.formatSize(&sb, @intCast(st.st_size))) catch null);
        var tb: [96]u8 = undefined;
        add(&out, a, "File Modified", a.dupe(u8, files.formatTime(&tb, st.st_mtim.tv_sec)) catch null);
    }
    const dir = std.fs.path.dirname(pic.path) orelse "/";
    const shown_dir = if (home.len > 1 and std.mem.startsWith(u8, dir, home) and (dir.len == home.len or dir[home.len] == '/'))
        std.fmt.allocPrint(a, "~{s}", .{dir[home.len..]}) catch dir
    else
        dir;
    add(&out, a, "Folder", shown_dir);
    endGroup(a, &out);
    if (e.latitude) |lat| if (e.longitude) |lon| {
        add(&out, a, "Location", std.fmt.allocPrint(a, "{d:.4}° {s}, {d:.4}° {s}", .{ @abs(lat), if (lat < 0) "S" else "N", @abs(lon), if (lon < 0) "W" else "E" }) catch null);
    };
    if (e.date_original) |d| {
        var db: [96]u8 = undefined;
        add(&out, a, "Originally Created", a.dupe(u8, files.formatExifDate(&db, d)) catch null);
    }
    if (e.f_number) |f| add(&out, a, "Aperture", std.fmt.allocPrint(a, "ƒ/{d:.1}", .{f.value()}) catch null);
    if (e.exposure) |x| {
        const v = x.value();
        add(&out, a, "Exposure", if (v > 0 and v < 1)
            std.fmt.allocPrint(a, "1/{d:.0} s", .{1 / v}) catch null
        else
            std.fmt.allocPrint(a, "{d:.1} s", .{v}) catch null);
    }
    if (e.iso) |iso| add(&out, a, "ISO", std.fmt.allocPrint(a, "{d}", .{iso}) catch null);
    if (e.focal_length) |f| add(&out, a, "Focal Length", std.fmt.allocPrint(a, "{d:.0} mm", .{f.value()}) catch null);
    if (e.make != null or e.model != null) {
        const make = e.make orelse "";
        const model = e.model orelse "";
        // Many cameras repeat the maker in the model.
        const both = if (make.len > 0 and std.ascii.startsWithIgnoreCase(model, make)) model else std.mem.trim(u8, std.fmt.allocPrint(a, "{s} {s}", .{ make, model }) catch model, " ");
        add(&out, a, "Maker, Model", both);
    }
    add(&out, a, "Lens", e.lens);
    endGroup(a, &out);
    add(&out, a, "Software", e.software);
    add(&out, a, "Creator", e.artist);
    add(&out, a, "Copyright", e.copyright);
    add(&out, a, "Comment", e.description);
    // The last group has nothing after it to be parted from.
    if (out.getLast()[0].len == 0) _ = out.pop();
    return out.items;
}

/// The properties beside the picture, in `r`, scrolled to `top`.
pub fn properties(u: *Ui, r: Rect, pic: *const Picture, home: []const u8, top: *usize) void {
    const a = u.arena.allocator();
    const list = rows(a, pic, home);
    const m = u.theme.metrics;
    const pad = 12;
    if (u.painting()) u.fill(.{ .x = r.x, .y = r.y, .w = 1, .h = r.h }, u.theme.palette.shade);
    const inner: Rect = .{ .x = r.x + 1, .y = r.y, .w = r.w - 1, .h = r.h };
    const text_w = inner.w - 2 * pad - ui.scroller_width - 4;
    var content_h: i32 = pad;
    for (list) |row| content_h += if (row[0].len == 0) line_height else m.small_height + u.wrapHeight(null, text_w, row[1]) + 10;
    const s = u.beginScroll(.of("props", 0), inner, content_h, top);
    var y = s.content.y + pad;
    const w = s.content.w - 2 * pad;
    for (list) |row| {
        if (row[0].len == 0) {
            if (u.painting()) u.fill(.{ .x = s.content.x + pad, .y = y, .w = w, .h = 1 }, u.theme.palette.shade);
            y += line_height;
            continue;
        }
        u.label(.{ .x = s.content.x + pad - 4, .y = y, .w = w + 8, .h = m.small_height }, row[0], .{ .font = u.theme.small, .color = u.theme.palette.dark_gray });
        y += m.small_height;
        const vh = u.wrapHeight(null, w, row[1]);
        u.label(.{ .x = s.content.x + pad - 4, .y = y, .w = w + 8, .h = vh }, row[1], .{ .wrap = true });
        y += vh + 10;
    }
    u.endScroll(s);
}

pub const Group = struct { title: []const u8, items: []const [2][]const u8 };

/// Loupe's shortcuts, as its help shows them: keys, then what they do.
pub const shortcuts = [_]Group{
    .{ .title = "General", .items = &.{
        .{ "Ctrl+O", "Open" },
        .{ "Ctrl+N", "New Window" },
        .{ "Ctrl+C", "Copy Image" },
        .{ "Delete", "Move to Trash" },
        .{ "Shift+Delete", "Delete Permanently" },
        .{ "Ctrl+Shift+O", "Open With" },
        .{ "Ctrl+F8", "Set as Background" },
        .{ "F1, Ctrl+?", "Keyboard Shortcuts" },
        .{ "Ctrl+W", "Close Window" },
    } },
    .{ .title = "Navigate", .items = &.{
        .{ "Right", "Next Image" },
        .{ "Left", "Previous Image" },
        .{ "Home", "First Image" },
        .{ "End", "Last Image" },
    } },
    .{ .title = "Rotate", .items = &.{
        .{ "Ctrl+R", "Rotate Clockwise" },
        .{ "Ctrl+Shift+R", "Rotate Counterclockwise" },
    } },
    .{ .title = "Zoom", .items = &.{
        .{ "Ctrl++, +", "Zoom In" },
        .{ "Ctrl+-, -", "Zoom Out" },
        .{ "Ctrl+0, 0", "Best Fit" },
        .{ "Ctrl+1, 1", "Original Scale" },
        .{ "Ctrl+2, 2", "200% Scale" },
    } },
    .{ .title = "Pan", .items = &.{
        .{ "Ctrl+Arrows", "Pan the View" },
    } },
    .{ .title = "View", .items = &.{
        .{ "F11", "Toggle Fullscreen" },
        .{ "Escape", "Leave Fullscreen" },
        .{ "F9, Alt+Return", "Toggle Properties" },
        .{ "F10", "Main Menu" },
    } },
    .{ .title = "Editing", .items = &.{
        .{ "E", "Edit" },
        .{ "Ctrl+S", "Replace Original" },
        .{ "Ctrl+Shift+S", "Save As" },
        .{ "Escape", "Cancel" },
        .{ "H", "Mirror Horizontally" },
        .{ "V", "Mirror Vertically" },
    } },
};
