//! Draws what the view shows of a picture, at the output's device pixels:
//! a picture of any size at any zoom without scaling all of it. As in
//! Loupe, pixels show as squares when zoomed in, and a picture shown
//! smaller than it is comes from the halved copy just larger than it
//! (its mipmap), filtered, so fine detail does not shimmer.

const std = @import("std");
const toolkit = @import("toolkit");
const raster = toolkit.raster;
const View = @import("view.zig").View;
const unturnPoint = @import("view.zig").unturnPoint;

pub const Options = struct {
    /// The colour around the picture and behind its transparency.
    background: [3]u8,
    /// Filter when zoomed in too, as for an SVG drawn large.
    smooth: bool = false,
    /// A rectangle of the view (x, y, w, h) outside which the picture is
    /// dimmed: the part a crop leaves out.
    keep: ?[4]f64 = null,
    /// Draw the crop's frame and corner handles around `keep`, this many
    /// view pixels wide.
    frame: ?f64 = null,
    /// Draw a line a view pixel wide just outside the picture in this
    /// colour, so a picture as light as the background shows its extent.
    edge: ?[3]u8 = null,
};

/// The view `v` of a picture `width` x `height` (as stored) with copies
/// `levels` (the first full size or larger, each next one half of it),
/// as a `dw` x `dh` RGB image.
pub fn render(gpa: std.mem.Allocator, levels: []const *raster.Image, v: *const View, dw: u32, dh: u32, o: Options) !*raster.Image {
    const out = try raster.Image.create(gpa, dw, dh, false);
    errdefer out.release();
    const dst = out.pixels();
    const W = v.width;
    const H = v.height;
    // Device pixel (px, py)'s centre on the stored picture: affine.
    const kx = v.vw / @as(f64, @floatFromInt(dw));
    const ky = v.vh / @as(f64, @floatFromInt(dh));
    const at = struct {
        fn f(vv: *const View, x: f64, y: f64) [2]f64 {
            const t = vv.toImage(x, y);
            return unturnPoint(vv.turns, vv.width, vv.height, t[0], t[1]);
        }
    }.f;
    const o0 = at(v, 0.5 * kx, 0.5 * ky);
    const ox = at(v, 1.5 * kx, 0.5 * ky);
    const oy = at(v, 0.5 * kx, 1.5 * ky);
    const dx = [2]f64{ ox[0] - o0[0], ox[1] - o0[1] };
    const dy = [2]f64{ oy[0] - o0[0], oy[1] - o0[1] };

    // Device pixels a picture pixel covers, and the copy to draw from.
    const dz = v.zoom / kx;
    var li: usize = 0;
    while (li + 1 < levels.len and @as(f64, @floatFromInt(levels[li + 1].width)) / W >= dz) li += 1;
    const lvl = levels[li];
    const rx = @as(f64, @floatFromInt(lvl.width)) / W;
    const ry = @as(f64, @floatFromInt(lvl.height)) / H;
    const nearest = !o.smooth and rx / dz <= 1.0001;
    const ch: usize = lvl.channels();
    const src = lvl.pixels();
    const lw: usize = lvl.width;
    const lh: usize = lvl.height;
    const bg = o.background;

    for (0..dh) |py| {
        const fy: f64 = @floatFromInt(py);
        var sx = o0[0] + fy * dy[0];
        var sy = o0[1] + fy * dy[1];
        const vy = (fy + 0.5) * ky;
        var d = py * dw * 3;
        for (0..dw) |px| {
            defer {
                sx += dx[0];
                sy += dx[1];
                d += 3;
            }
            var rgb: [3]f64 = .{ @floatFromInt(bg[0]), @floatFromInt(bg[1]), @floatFromInt(bg[2]) };
            if (sx >= 0 and sy >= 0 and sx < W and sy < H) {
                const lx = sx * rx;
                const ly = sy * ry;
                if (nearest) {
                    const ix = @min(lw - 1, @as(usize, @intFromFloat(lx)));
                    const iy = @min(lh - 1, @as(usize, @intFromFloat(ly)));
                    rgb = over(src[(iy * lw + ix) * ch ..], ch, bg);
                } else {
                    // Bilinear between the four pixel centres around it.
                    const fx = @max(0, lx - 0.5);
                    const fyy = @max(0, ly - 0.5);
                    const x0: usize = @min(lw - 1, @as(usize, @intFromFloat(fx)));
                    const y0: usize = @min(lh - 1, @as(usize, @intFromFloat(fyy)));
                    const x1 = @min(lw - 1, x0 + 1);
                    const y1 = @min(lh - 1, y0 + 1);
                    const tx = fx - @as(f64, @floatFromInt(x0));
                    const ty = fyy - @as(f64, @floatFromInt(y0));
                    const a = over(src[(y0 * lw + x0) * ch ..], ch, bg);
                    const b = over(src[(y0 * lw + x1) * ch ..], ch, bg);
                    const cc = over(src[(y1 * lw + x0) * ch ..], ch, bg);
                    const e = over(src[(y1 * lw + x1) * ch ..], ch, bg);
                    for (0..3) |k| {
                        const top = a[k] + (b[k] - a[k]) * tx;
                        const bot = cc[k] + (e[k] - cc[k]) * tx;
                        rgb[k] = top + (bot - top) * ty;
                    }
                }
            } else if (o.edge) |e| {
                const one = 1 / v.zoom;
                if (sx >= -one and sy >= -one and sx < W + one and sy < H + one) for (0..3) |k| {
                    rgb[k] = @floatFromInt(e[k]);
                };
            }
            if (o.keep) |r| {
                const vx = (@as(f64, @floatFromInt(px)) + 0.5) * kx;
                const inside = vx >= r[0] and vy >= r[1] and vx < r[0] + r[2] and vy < r[1] + r[3];
                if (!inside) for (&rgb) |*x| {
                    x.* *= 0.45;
                };
                if (o.frame) |fw| if (onFrame(r, vx, vy, fw)) {
                    rgb = .{ 255, 255, 255 };
                } else if (besideFrame(r, vx, vy, fw)) for (&rgb) |*x| {
                    x.* *= 0.5;
                };
            }
            for (0..3) |k| dst[d + k] = @intFromFloat(@min(255, @round(rgb[k])));
        }
    }
    return out;
}

/// Whether view point (x, y) is on the frame around `r`: a line `lw`
/// wide just inside it, and handles three times as thick along each
/// corner, as long as a sixth of the shorter side.
fn onFrame(r: [4]f64, x: f64, y: f64, lw: f64) bool {
    const dl = x - r[0];
    const dr = r[0] + r[2] - x;
    const dt = y - r[1];
    const db = r[1] + r[3] - y;
    if (dl < -2 * lw or dr < -2 * lw or dt < -2 * lw or db < -2 * lw) return false;
    const near_x = @min(dl, dr);
    const near_y = @min(dt, db);
    // The thin line, inside.
    if ((near_x >= 0 and near_x < lw and near_y >= 0) or (near_y >= 0 and near_y < lw and near_x >= 0)) return true;
    // The corners: from 2 lw outside to lw inside, along the edges.
    const len = @max(4 * lw, @min(r[2], r[3]) / 6);
    const thick_x = near_x >= -2 * lw and near_x < lw;
    const thick_y = near_y >= -2 * lw and near_y < lw;
    return (thick_x and near_y < len) or (thick_y and near_x < len);
}

/// Whether view point (x, y), not on the frame, is within a view pixel
/// of it: darkened, so the white frame shows on a white picture.
fn besideFrame(r: [4]f64, x: f64, y: f64, lw: f64) bool {
    const near_x = @min(@abs(x - r[0]), @abs(r[0] + r[2] - x));
    const near_y = @min(@abs(y - r[1]), @abs(r[1] + r[3] - y));
    if (near_x > 2 * lw + 1 and near_y > 2 * lw + 1) return false;
    return onFrame(r, x - 1, y, lw) or onFrame(r, x + 1, y, lw) or onFrame(r, x, y - 1, lw) or onFrame(r, x, y + 1, lw);
}

/// A pixel over the background, as floats.
inline fn over(p: []const u8, ch: usize, bg: [3]u8) [3]f64 {
    var out: [3]f64 = undefined;
    const a: f64 = if (ch == 4) @floatFromInt(p[3]) else 255;
    for (0..3) |k| out[k] = (@as(f64, @floatFromInt(p[k])) * a + @as(f64, @floatFromInt(bg[k])) * (255 - a)) / 255;
    return out;
}

const gpa_t = std.testing.allocator;

fn pixel(img: *const raster.Image, x: usize, y: usize) [3]u8 {
    return img.pixels()[(y * img.width + x) * 3 ..][0..3].*;
}

test "zoomed in, each picture pixel is a square of device pixels, with background around" {
    // Red then blue, side by side.
    const img = try raster.Image.create(gpa_t, 2, 1, false);
    defer img.release();
    img.pixels()[0..6].* = .{ 255, 0, 0, 0, 0, 255 };
    var v: View = .{};
    v.resize(8, 4);
    v.reset(2, 1);
    v.zoomAt(2, null);
    const out = try render(gpa_t, &.{img}, &v, 8, 4, .{ .background = .{ 9, 9, 9 } });
    defer out.release();
    // The 4 x 2 picture sits at (2, 1) to (6, 3).
    try std.testing.expectEqual([3]u8{ 9, 9, 9 }, pixel(out, 1, 1));
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, pixel(out, 2, 1));
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, pixel(out, 3, 2));
    try std.testing.expectEqual([3]u8{ 0, 0, 255 }, pixel(out, 4, 1));
    try std.testing.expectEqual([3]u8{ 0, 0, 255 }, pixel(out, 5, 2));
    try std.testing.expectEqual([3]u8{ 9, 9, 9 }, pixel(out, 6, 2));
    try std.testing.expectEqual([3]u8{ 9, 9, 9 }, pixel(out, 3, 0));
}

test "a picture's edge is a line just outside it, a view pixel wide" {
    const img = try raster.Image.create(gpa_t, 2, 2, false);
    defer img.release();
    @memset(img.pixels(), 255);
    var v: View = .{};
    v.resize(8, 8);
    v.reset(2, 2);
    const out = try render(gpa_t, &.{img}, &v, 8, 8, .{ .background = .{ 250, 250, 250 }, .edge = .{ 9, 9, 9 } });
    defer out.release();
    // The picture is at (3, 3) to (5, 5).
    try std.testing.expectEqual([3]u8{ 250, 250, 250 }, pixel(out, 1, 3));
    try std.testing.expectEqual([3]u8{ 9, 9, 9 }, pixel(out, 2, 3));
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, pixel(out, 3, 3));
    try std.testing.expectEqual([3]u8{ 9, 9, 9 }, pixel(out, 5, 4));
}

test "a quarter turn puts the picture's left side at the top, at device scale 2" {
    const img = try raster.Image.create(gpa_t, 2, 1, false);
    defer img.release();
    img.pixels()[0..6].* = .{ 255, 0, 0, 0, 0, 255 };
    var v: View = .{};
    v.resize(1, 2);
    v.reset(2, 1);
    v.turn(true);
    // 1 x 2 logical at scale 2 is 2 x 4 device pixels.
    const out = try render(gpa_t, &.{img}, &v, 2, 4, .{ .background = .{ 0, 0, 0 } });
    defer out.release();
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, pixel(out, 1, 1));
    try std.testing.expectEqual([3]u8{ 0, 0, 255 }, pixel(out, 0, 2));
}

test "a picture shown small comes from its halved copy, not from one pixel of it" {
    // A 4 x 4 checkerboard of black and white pixels at zoom 1/4.
    const img = try raster.Image.create(gpa_t, 4, 4, false);
    defer img.release();
    for (0..16) |i| @memset(img.pixels()[i * 3 ..][0..3], if ((i % 4 + i / 4) % 2 == 0) 255 else 0);
    const half = try @import("picture.zig").halve(img);
    defer half.release();
    const quarter = try @import("picture.zig").halve(half);
    defer quarter.release();
    var v: View = .{};
    v.resize(1, 1);
    v.reset(4, 4);
    const out = try render(gpa_t, &.{ img, half, quarter }, &v, 1, 1, .{ .background = .{ 0, 0, 0 } });
    defer out.release();
    const g = pixel(out, 0, 0)[0];
    try std.testing.expect(g >= 126 and g <= 129);
}

test "transparent pixels show the background, and what a crop leaves out is dimmed" {
    const img = try raster.Image.create(gpa_t, 2, 1, true);
    defer img.release();
    img.pixels()[0..8].* = .{ 255, 255, 255, 0, 255, 255, 255, 255 };
    var v: View = .{};
    v.resize(2, 1);
    v.reset(2, 1);
    const out = try render(gpa_t, &.{img}, &v, 2, 1, .{ .background = .{ 100, 100, 100 }, .keep = .{ 0, 0, 1, 1 } });
    defer out.release();
    try std.testing.expectEqual([3]u8{ 100, 100, 100 }, pixel(out, 0, 0));
    try std.testing.expectEqual([3]u8{ 115, 115, 115 }, pixel(out, 1, 0));
}

test "the crop's frame is edged darker, so it shows on a white picture" {
    const img = try raster.Image.create(gpa_t, 20, 20, false);
    defer img.release();
    @memset(img.pixels(), 255);
    var v: View = .{};
    v.resize(20, 20);
    v.reset(20, 20);
    const out = try render(gpa_t, &.{img}, &v, 20, 20, .{ .background = .{ 0, 0, 0 }, .keep = .{ 0, 0, 20, 20 }, .frame = 1 });
    defer out.release();
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, pixel(out, 10, 0));
    try std.testing.expectEqual([3]u8{ 128, 128, 128 }, pixel(out, 10, 1));
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, pixel(out, 10, 2));
}
