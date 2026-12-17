//! A decoded picture: its pixels turned upright as its EXIF data says,
//! halved again and again for drawing it small without moiré (Loupe's
//! trilinear filter), what it says about itself, and the background it
//! reads best on. Pictures are decoded on a worker thread (`Loader`), the
//! one asked for first and its neighbours after, as Loupe preloads them.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const raster = toolkit.raster;
const exif = @import("exif.zig");

const gpa = std.heap.c_allocator;

/// Loupe's light-mode backgrounds: the usual one, and the one for a
/// transparent picture drawn mostly in colours too light to show on it.
pub const background_default: [3]u8 = .{ 250, 250, 251 };
pub const background_alternate: [3]u8 = .{ 101, 101, 105 };

/// SVG pictures are drawn this large at least, so zooming in stays sharp.
const svg_render_size = 2048;
/// The largest file read whole for its EXIF data.
const max_file = 256 << 20;

pub const Picture = struct {
    path: [:0]u8,
    /// Its size as shown, upright.
    width: u32,
    height: u32,
    /// The full-size pixels then each half of the one before, down to a
    /// few pixels; SVG's first may be larger than `width`.
    levels: std.ArrayList(*raster.Image) = .empty,
    /// An animation, with its current frame in levels[0].
    anim: ?*c.struct_iv_anim = null,
    /// Its format's name, such as "PNG".
    format: []const u8 = "",
    alpha: bool = false,
    is_svg: bool = false,
    background: [3]u8 = background_default,
    /// The EXIF block, and what it says (pointing into it).
    exif_data: ?[]u8 = null,
    info: exif.Exif = .{},

    pub fn destroy(p: *Picture) void {
        for (p.levels.items) |l| l.release();
        p.levels.deinit(gpa);
        if (p.anim) |a| c.iv_anim_close(a);
        if (p.exif_data) |d| gpa.free(d);
        gpa.free(p.path);
        gpa.destroy(p);
    }

    /// The picture as shown now, full size (an animation's frame).
    pub fn image(p: *const Picture) *raster.Image {
        return p.levels.items[0];
    }

    /// How long an animation's frame shows; null for a still picture or
    /// the last frame.
    pub fn frameDelay(p: *const Picture) ?u32 {
        const a = p.anim orelse return null;
        const d = c.iv_anim_delay(a);
        return if (d < 0) null else @intCast(@max(d, 20));
    }

    /// Moves an animation on by `ms` and copies in its frame.
    pub fn advance(p: *Picture, ms: u32) void {
        const a = p.anim orelse return;
        if (c.iv_anim_advance(a, @intCast(ms)) == 0) return;
        const img = p.levels.items[0];
        _ = c.iv_anim_frame(a, img.pixels().ptr, @intCast(img.width), @intCast(img.height));
    }
};

pub const LoadError = error{ Open, Unsupported, BadImageFile, OutOfMemory };

pub fn describe(e: anyerror) []const u8 {
    return switch (e) {
        error.Open => "The file could not be opened.",
        error.Unsupported => "The file is not a picture in a format this viewer reads.",
        error.BadImageFile => "The picture is damaged or in a form its format's decoder does not read.",
        error.OutOfMemory => "There is not enough memory to show the picture.",
        else => "The picture could not be read.",
    };
}

/// Decodes the picture at `path`.
pub fn load(path: []const u8) LoadError!*Picture {
    const p = try gpa.create(Picture);
    errdefer gpa.destroy(p);
    p.* = .{ .path = try gpa.dupeSentinel(u8, path, 0), .width = 0, .height = 0 };
    errdefer {
        for (p.levels.items) |l| l.release();
        p.levels.deinit(gpa);
        if (p.anim) |a| c.iv_anim_close(a);
        if (p.exif_data) |d| gpa.free(d);
        gpa.free(p.path);
    }
    var st: c.struct_stat = undefined;
    if (c.stat(p.path.ptr, &st) != 0) return error.Open;
    if (st.st_mode & c.S_IFMT == c.S_IFDIR) return error.Unsupported;

    var head: [32]u8 = @splat(0);
    {
        const f = c.fopen(p.path.ptr, "rb") orelse return error.Open;
        _ = c.fread(&head, 1, head.len, f);
        _ = c.fclose(f);
    }
    const known = raster.identifyFormat(&head) orelse .unknown;
    p.is_svg = known == .unknown and (std.ascii.endsWithIgnoreCase(path, ".svg") or std.ascii.endsWithIgnoreCase(path, ".svgz"));

    var img: *raster.Image = undefined;
    var own: ?[2]u32 = null;
    switch (known) {
        .png, .jpeg, .tiff, .webp, .xpm, .ppm => {
            img = raster.loadImage(gpa, p.path, .{}) catch |e| switch (e) {
                // A WebP or PNG that wstk cannot read may be animated.
                error.BadImageFile => try p.loadPixbuf(),
                error.OutOfMemory => return error.OutOfMemory,
                error.Open => return error.Open,
                else => return error.BadImageFile,
            };
            if (p.anim == null) p.format = raster.formatName(known) orelse "";
        },
        else => if (p.is_svg) {
            // Its own size first, for the size it says it is.
            const small = raster.loadImage(gpa, p.path, .{}) catch return error.BadImageFile;
            own = .{ small.width, small.height };
            const long = @max(small.width, small.height);
            if (long < svg_render_size) {
                small.release();
                img = raster.loadImage(gpa, p.path, .{ .svg_size = svg_render_size }) catch return error.BadImageFile;
            } else img = small;
            p.format = "SVG";
        } else {
            img = try p.loadPixbuf();
        },
    }
    p.levels.append(gpa, img) catch {
        img.release();
        return error.OutOfMemory;
    };
    p.alpha = img.hasAlpha();

    // EXIF: only for still pictures, and TIFF comes upright from libtiff.
    if (known != .xpm and known != .ppm and !p.is_svg) p.readExif();
    if (p.anim == null and known != .tiff and p.info.orientation != 1) {
        const turned = orient(img, p.info.orientation) catch return error.OutOfMemory;
        img.release();
        p.levels.items[0] = turned;
    }
    const full = p.levels.items[0];
    if (own) |o| {
        p.width = o[0];
        p.height = o[1];
    } else {
        p.width = full.width;
        p.height = full.height;
    }
    if (p.alpha) p.background = guessBackground(full);
    if (p.anim == null) try p.makeLevels();
    return p;
}

/// Through gdk-pixbuf: an animation, else the first frame.
fn loadPixbuf(p: *Picture) LoadError!*raster.Image {
    var name: [32]u8 = undefined;
    if (c.iv_pixbuf_format(p.path.ptr, &name, name.len) == 0) return error.Unsupported;
    const n = std.mem.sliceTo(&name, 0);
    p.format = formatLabel(n);
    var w: c_int = 0;
    var h: c_int = 0;
    if (c.iv_anim_open(p.path.ptr, &w, &h)) |a| {
        p.anim = a;
        if (w <= 0 or h <= 0) return error.BadImageFile;
        const img = raster.Image.create(gpa, @intCast(w), @intCast(h), true) catch return error.OutOfMemory;
        if (c.iv_anim_frame(a, img.pixels().ptr, w, h) == 0) {
            img.release();
            return error.BadImageFile;
        }
        return img;
    }
    const data = c.iv_pixbuf_load(p.path.ptr, &w, &h) orelse return error.BadImageFile;
    defer c.free(data);
    const img = raster.Image.create(gpa, @intCast(w), @intCast(h), true) catch return error.OutOfMemory;
    const px = img.pixels();
    @memcpy(px, data[0..px.len]);
    return img;
}

/// gdk-pixbuf's format names as Loupe shows them.
fn formatLabel(name: []const u8) []const u8 {
    const names = [_][2][]const u8{
        .{ "gif", "GIF" },    .{ "bmp", "BMP" },     .{ "ico", "ICO" },    .{ "tga", "TGA" },
        .{ "jxl", "JPEG XL" }, .{ "ani", "ANI" },    .{ "icns", "ICNS" },  .{ "xbm", "XBM" },
        .{ "qtif", "QTIF" },  .{ "png", "APNG" },    .{ "webp", "WebP" },  .{ "avif", "AVIF" },
        .{ "heif", "HEIF" },  .{ "tiff", "TIFF" },   .{ "jpeg", "JPEG" },  .{ "pnm", "PNM" },
        .{ "xpm", "XPM" },    .{ "svg", "SVG" },
    };
    for (names) |n| if (std.mem.eql(u8, n[0], name)) return n[1];
    return "Image";
}

fn readExif(p: *Picture) void {
    const f = c.fopen(p.path.ptr, "rb") orelse return;
    defer _ = c.fclose(f);
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    var buf: [65536]u8 = undefined;
    while (list.items.len < max_file) {
        const n = c.fread(&buf, 1, buf.len, f);
        if (n == 0) break;
        list.appendSlice(gpa, buf[0..n]) catch return;
    }
    const block = exif.find(list.items) orelse return;
    const own = gpa.dupe(u8, block) catch return;
    p.exif_data = own;
    p.info = exif.parse(own);
}

fn makeLevels(p: *Picture) LoadError!void {
    while (true) {
        const last = p.levels.items[p.levels.items.len - 1];
        if (last.width < 4 or last.height < 4) break;
        const half = halve(last) catch return error.OutOfMemory;
        p.levels.append(gpa, half) catch {
            half.release();
            return error.OutOfMemory;
        };
    }
}

/// `img` at half its size (rounding up), each pixel the mean of the
/// two by two it covers, colour weighted by alpha.
pub fn halve(img: *const raster.Image) !*raster.Image {
    const w = (img.width + 1) / 2;
    const h = (img.height + 1) / 2;
    const out = try raster.Image.create(gpa, w, h, img.hasAlpha());
    const ch: usize = img.channels();
    const src = img.pixels();
    const dst = out.pixels();
    const sw: usize = img.width;
    const sh: usize = img.height;
    for (0..h) |y| for (0..w) |x| {
        var acc = [4]u32{ 0, 0, 0, 0 };
        var count: u32 = 0;
        for (0..2) |dy| for (0..2) |dx| {
            const sx = @min(x * 2 + dx, sw - 1);
            const sy = @min(y * 2 + dy, sh - 1);
            const o = (sy * sw + sx) * ch;
            const a: u32 = if (ch == 4) src[o + 3] else 255;
            for (0..3) |k| acc[k] += @as(u32, src[o + k]) * a;
            acc[3] += a;
            count += 1;
        };
        const o = (y * w + x) * ch;
        for (0..3) |k| dst[o + k] = if (acc[3] == 0) 0 else @intCast((acc[k] + acc[3] / 2) / acc[3]);
        if (ch == 4) dst[o + 3] = @intCast((acc[3] + count / 2) / count);
    };
    return out;
}

/// `img` turned as EXIF orientation `o` (2 to 8) says to show it.
pub fn orient(img: *const raster.Image, o: u8) !*raster.Image {
    const W: usize = img.width;
    const H: usize = img.height;
    const swap = o >= 5;
    const ow: usize = if (swap) H else W;
    const oh: usize = if (swap) W else H;
    const out = try raster.Image.create(gpa, @intCast(ow), @intCast(oh), img.hasAlpha());
    const ch: usize = img.channels();
    const src = img.pixels();
    const dst = out.pixels();
    for (0..oh) |Y| for (0..ow) |X| {
        const s: [2]usize = switch (o) {
            2 => .{ W - 1 - X, Y },
            3 => .{ W - 1 - X, H - 1 - Y },
            4 => .{ X, H - 1 - Y },
            5 => .{ Y, X },
            6 => .{ Y, H - 1 - X },
            7 => .{ W - 1 - Y, H - 1 - X },
            8 => .{ W - 1 - Y, X },
            else => .{ X, Y },
        };
        @memcpy(dst[(Y * ow + X) * ch ..][0..ch], src[(s[1] * W + s[0]) * ch ..][0..ch]);
    };
    return out;
}

/// The EXIF orientation of turning `turns` quarters clockwise, then
/// mirroring left to right when `mirror`: what `orient` takes to do both.
pub fn orientationOf(turns: u2, mirror: bool) u8 {
    const plain = [4]u8{ 1, 6, 3, 8 };
    const mirrored = [4]u8{ 2, 5, 4, 7 };
    return if (mirror) mirrored[turns] else plain[turns];
}

/// Loupe's guess: the alternate background when more than 90% of the
/// pixels that show have too little contrast with the usual one.
pub fn guessBackground(img: *const raster.Image) [3]u8 {
    if (!img.hasAlpha()) return background_default;
    const px = img.pixels();
    const bg = luminance(background_default);
    var shown: u64 = 0;
    var bad: u64 = 0;
    var transparent = false;
    var i: usize = 0;
    // A sample of at most about a million pixels.
    const step: usize = @max(1, px.len / 4 / 1_000_000);
    while (i < px.len) : (i += 4 * step) {
        const a = px[i + 3];
        if (a < 255) transparent = true;
        if (a == 0) continue;
        shown += 1;
        const l = luminance(.{ px[i], px[i + 1], px[i + 2] });
        if ((@max(l, bg) + 0.05) / (@min(l, bg) + 0.05) < 3.5) bad += 1;
    }
    if (!transparent) return background_default;
    if (shown == 0 or @as(f64, @floatFromInt(bad)) / @as(f64, @floatFromInt(shown)) > 0.9) return background_alternate;
    return background_default;
}

fn luminance(rgb: [3]u8) f64 {
    var l: [3]f64 = undefined;
    for (rgb, 0..) |v, i| {
        const s = @as(f64, @floatFromInt(v)) / 255;
        l[i] = if (s <= 0.03928) s / 12.92 else std.math.pow(f64, (s + 0.055) / 1.055, 2.4);
    }
    return 0.2126 * l[0] + 0.7152 * l[1] + 0.0722 * l[2];
}

/// Decodes pictures on a thread of its own. The newest picture asked for
/// is decoded first; pictures asked for to have ready (neighbours) after
/// it. When one is done, `wake_fd` is written and `take` gives it.
pub const Loader = struct {
    mutex: c.pthread_mutex_t = undefined,
    cond: c.pthread_cond_t = undefined,
    /// Paths waiting, the most wanted first (owned).
    queue: std.ArrayList([:0]u8) = .empty,
    /// Decoded, or failed, waiting to be taken.
    done: std.ArrayList(Result) = .empty,
    wake_fd: i32 = -1,
    thread: ?std.Thread = null,

    pub const Result = struct { path: [:0]u8, picture: ?*Picture, err: ?anyerror };

    pub fn init(l: *Loader, wake_fd: i32) void {
        l.* = .{ .wake_fd = wake_fd };
        _ = c.pthread_mutex_init(&l.mutex, null);
        _ = c.pthread_cond_init(&l.cond, null);
    }

    /// Asks for `path`: first when `now`, else after the rest.
    pub fn request(l: *Loader, path: []const u8, now: bool) void {
        _ = c.pthread_mutex_lock(&l.mutex);
        defer _ = c.pthread_mutex_unlock(&l.mutex);
        for (l.queue.items, 0..) |q, i| if (std.mem.eql(u8, q, path)) {
            if (!now) return;
            const p = l.queue.orderedRemove(i);
            l.queue.insert(gpa, 0, p) catch gpa.free(p);
            _ = c.pthread_cond_signal(&l.cond);
            return;
        };
        const p = gpa.dupeSentinel(u8, path, 0) catch return;
        (if (now) l.queue.insert(gpa, 0, p) else l.queue.append(gpa, p)) catch return gpa.free(p);
        if (l.thread == null) l.thread = std.Thread.spawn(.{}, work, .{l}) catch null;
        _ = c.pthread_cond_signal(&l.cond);
    }

    /// Forgets the waiting requests but `keep`.
    pub fn retain(l: *Loader, keep: []const []const u8) void {
        _ = c.pthread_mutex_lock(&l.mutex);
        defer _ = c.pthread_mutex_unlock(&l.mutex);
        var i: usize = 0;
        while (i < l.queue.items.len) {
            const q = l.queue.items[i];
            const kept = for (keep) |k| {
                if (std.mem.eql(u8, k, q)) break true;
            } else false;
            if (kept) {
                i += 1;
            } else gpa.free(l.queue.orderedRemove(i));
        }
    }

    /// A finished picture, or null when there is none.
    pub fn take(l: *Loader) ?Result {
        _ = c.pthread_mutex_lock(&l.mutex);
        defer _ = c.pthread_mutex_unlock(&l.mutex);
        if (l.done.items.len == 0) return null;
        return l.done.orderedRemove(0);
    }

    fn work(l: *Loader) void {
        while (true) {
            _ = c.pthread_mutex_lock(&l.mutex);
            while (l.queue.items.len == 0) _ = c.pthread_cond_wait(&l.cond, &l.mutex);
            const path = l.queue.orderedRemove(0);
            _ = c.pthread_mutex_unlock(&l.mutex);
            var r: Result = .{ .path = path, .picture = null, .err = null };
            if (load(path)) |p| r.picture = p else |e| r.err = e;
            _ = c.pthread_mutex_lock(&l.mutex);
            l.done.append(gpa, r) catch {
                if (r.picture) |p| p.destroy();
                gpa.free(path);
            };
            _ = c.pthread_mutex_unlock(&l.mutex);
            const one: u64 = 1;
            _ = c.write(l.wake_fd, &one, 8);
        }
    }
};

test "each orientation turns a picture as EXIF says" {
    // 3 x 2, numbered in reading order:  0 1 2
    //                                    3 4 5
    const img = try raster.Image.create(gpa, 3, 2, false);
    defer img.release();
    for (img.pixels(), 0..) |*b, i| b.* = @intCast(i / 3);
    // What each shows in reading order.
    const want = [_]struct { o: u8, w: u32, px: []const u8 }{
        .{ .o = 2, .w = 3, .px = &.{ 2, 1, 0, 5, 4, 3 } },
        .{ .o = 3, .w = 3, .px = &.{ 5, 4, 3, 2, 1, 0 } },
        .{ .o = 4, .w = 3, .px = &.{ 3, 4, 5, 0, 1, 2 } },
        .{ .o = 5, .w = 2, .px = &.{ 0, 3, 1, 4, 2, 5 } },
        .{ .o = 6, .w = 2, .px = &.{ 3, 0, 4, 1, 5, 2 } },
        .{ .o = 7, .w = 2, .px = &.{ 5, 2, 4, 1, 3, 0 } },
        .{ .o = 8, .w = 2, .px = &.{ 2, 5, 1, 4, 0, 3 } },
    };
    for (want) |k| {
        const out = try orient(img, k.o);
        defer out.release();
        try std.testing.expectEqual(k.w, out.width);
        for (k.px, 0..) |v, i| std.testing.expectEqual(v, out.pixels()[i * 3]) catch |e| {
            std.debug.print("orientation {d}, pixel {d}\n", .{ k.o, i });
            return e;
        };
    }
}

test "turning then mirroring gives the orientation that does both" {
    const img = try raster.Image.create(gpa, 3, 2, false);
    defer img.release();
    for (img.pixels(), 0..) |*b, i| b.* = @intCast(i / 3);
    for (0..4) |t| {
        const turns: u2 = @intCast(t);
        // Turn one quarter at a time, then mirror by orientation 2.
        var step = try raster.cloneImage(img);
        for (0..t) |_| {
            const n = try orient(step, 6);
            step.release();
            step = n;
        }
        const mirrored = try orient(step, 2);
        step.release();
        defer mirrored.release();
        const once = try orient(img, orientationOf(turns, true));
        defer once.release();
        try std.testing.expectEqualSlices(u8, mirrored.pixels(), once.pixels());
    }
}

test "halving averages by alpha, so transparent pixels do not darken" {
    const img = try raster.Image.create(gpa, 2, 2, true);
    defer img.release();
    const px = img.pixels();
    // One opaque white pixel and three transparent black ones.
    @memset(px, 0);
    px[0..4].* = .{ 255, 255, 255, 255 };
    const h = try halve(img);
    defer h.release();
    try std.testing.expectEqual(@as(u32, 1), h.width);
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255, 64 }, h.pixels());
}

test "a white logo on transparency gets the darker background" {
    const img = try raster.Image.create(gpa, 4, 4, true);
    defer img.release();
    const px = img.pixels();
    @memset(px, 0);
    for (0..8) |i| px[i * 4 ..][0..4].* = .{ 255, 255, 255, 255 };
    try std.testing.expectEqual(background_alternate, guessBackground(img));
    for (0..8) |i| px[i * 4 ..][0..4].* = .{ 0, 0, 0, 255 };
    try std.testing.expectEqual(background_default, guessBackground(img));
}
