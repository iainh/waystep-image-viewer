//! The editing view's crop: a rectangle of the picture as edited (turned
//! and mirrored), moved by its inside and resized by its edges and
//! corners, kept inside the picture and, when an aspect ratio is chosen,
//! at that ratio, as Loupe's crop does. Lengths are the picture's pixels.

const std = @import("std");

/// The smallest crop, in the picture's pixels.
pub const min_side: f64 = 8;

pub const Rect = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,

    pub fn full(w: f64, h: f64) Rect {
        return .{ .x = 0, .y = 0, .w = w, .h = h };
    }

    /// The same part of the picture after it turns a quarter (clockwise
    /// or back), the picture having been `pw` x `ph` before.
    pub fn turned(r: Rect, clockwise: bool, pw: f64, ph: f64) Rect {
        return if (clockwise)
            .{ .x = ph - (r.y + r.h), .y = r.x, .w = r.h, .h = r.w }
        else
            .{ .x = r.y, .y = pw - (r.x + r.w), .w = r.h, .h = r.w };
    }

    /// The same part after the picture is mirrored left to right (or top
    /// to bottom).
    pub fn mirrored(r: Rect, horizontal: bool, pw: f64, ph: f64) Rect {
        return if (horizontal)
            .{ .x = pw - (r.x + r.w), .y = r.y, .w = r.w, .h = r.h }
        else
            .{ .x = r.x, .y = ph - (r.y + r.h), .w = r.w, .h = r.h };
    }

    /// Whole pixels: x, y, w, h, inside a `pw` x `ph` picture.
    pub fn pixels(r: Rect, pw: u32, ph: u32) [4]u32 {
        const x: u32 = @intFromFloat(std.math.clamp(@round(r.x), 0, @as(f64, @floatFromInt(pw - 1))));
        const y: u32 = @intFromFloat(std.math.clamp(@round(r.y), 0, @as(f64, @floatFromInt(ph - 1))));
        const w: u32 = @intFromFloat(std.math.clamp(@round(r.w), 1, @as(f64, @floatFromInt(pw - x))));
        const h: u32 = @intFromFloat(std.math.clamp(@round(r.h), 1, @as(f64, @floatFromInt(ph - y))));
        return .{ x, y, w, h };
    }
};

/// What a press on the crop takes hold of.
pub const Handle = enum { none, move, n, s, e, w, ne, nw, se, sw };

/// The handle at `p` on crop `r`, both in the view's pixels, within
/// `tol` of an edge.
pub fn hit(r: Rect, p: [2]f64, tol: f64) Handle {
    if (p[0] < r.x - tol or p[1] < r.y - tol or p[0] > r.x + r.w + tol or p[1] > r.y + r.h + tol) return .none;
    const left = @abs(p[0] - r.x) <= tol;
    const right = @abs(p[0] - (r.x + r.w)) <= tol;
    const top = @abs(p[1] - r.y) <= tol;
    const bottom = @abs(p[1] - (r.y + r.h)) <= tol;
    if (top and left) return .nw;
    if (top and right) return .ne;
    if (bottom and left) return .sw;
    if (bottom and right) return .se;
    if (left) return .w;
    if (right) return .e;
    if (top) return .n;
    if (bottom) return .s;
    return .move;
}

/// Crop `start` with handle `h` dragged by (dx, dy), in a `pw` x `ph`
/// picture, at width:height `ratio` when given.
pub fn drag(start: Rect, h: Handle, dx: f64, dy: f64, pw: f64, ph: f64, ratio: ?f64) Rect {
    if (h == .none) return start;
    if (h == .move) return .{
        .x = std.math.clamp(start.x + dx, 0, pw - start.w),
        .y = std.math.clamp(start.y + dy, 0, ph - start.h),
        .w = start.w,
        .h = start.h,
    };
    var x0 = start.x;
    var y0 = start.y;
    var x1 = start.x + start.w;
    var y1 = start.y + start.h;
    const moves_w = h == .w or h == .nw or h == .sw;
    const moves_e = h == .e or h == .ne or h == .se;
    const moves_n = h == .n or h == .nw or h == .ne;
    const moves_s = h == .s or h == .sw or h == .se;
    if (moves_w) x0 = std.math.clamp(x0 + dx, 0, x1 - min_side);
    if (moves_e) x1 = std.math.clamp(x1 + dx, x0 + min_side, pw);
    if (moves_n) y0 = std.math.clamp(y0 + dy, 0, y1 - min_side);
    if (moves_s) y1 = std.math.clamp(y1 + dy, y0 + min_side, ph);
    const k = ratio orelse return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };

    // At a ratio: the edge or corner held decides the size, the opposite
    // side (or the middle, for an edge) stays where it was.
    const sx: i2 = if (moves_e) 1 else if (moves_w) -1 else 0;
    const sy: i2 = if (moves_s) 1 else if (moves_n) -1 else 0;
    const ax: f64 = if (sx == 1) start.x else if (sx == -1) start.x + start.w else start.x + start.w / 2;
    const ay: f64 = if (sy == 1) start.y else if (sy == -1) start.y + start.h else start.y + start.h / 2;
    var w = x1 - x0;
    var hh = y1 - y0;
    if (sx != 0 and sy != 0) {
        w = @max(w, hh * k);
        hh = w / k;
    } else if (sx != 0) {
        hh = w / k;
    } else {
        w = hh * k;
    }
    const max_w = switch (sx) {
        1 => pw - ax,
        -1 => ax,
        else => 2 * @min(ax, pw - ax),
    };
    const max_h = switch (sy) {
        1 => ph - ay,
        -1 => ay,
        else => 2 * @min(ay, ph - ay),
    };
    const shrink = @min(1, @min(max_w / w, max_h / hh));
    w *= shrink;
    hh *= shrink;
    return .{
        .x = if (sx == 1) ax else if (sx == -1) ax - w else ax - w / 2,
        .y = if (sy == 1) ay else if (sy == -1) ay - hh else ay - hh / 2,
        .w = w,
        .h = hh,
    };
}

/// The largest crop at `ratio` inside a `pw` x `ph` picture, centred on
/// the middle of `around` as far as it can be.
pub fn largest(around: Rect, ratio: f64, pw: f64, ph: f64) Rect {
    var w = pw;
    var h = pw / ratio;
    if (h > ph) {
        h = ph;
        w = ph * ratio;
    }
    const cx = around.x + around.w / 2;
    const cy = around.y + around.h / 2;
    return .{
        .x = std.math.clamp(cx - w / 2, 0, pw - w),
        .y = std.math.clamp(cy - h / 2, 0, ph - h),
        .w = w,
        .h = h,
    };
}

/// The aspect ratios offered, by name; 0 for free, -1 for the picture's
/// own. A ratio is turned to match the picture: a tall picture gets 3:4
/// for 4:3.
pub const ratios = [_]struct { name: []const u8, value: f64 }{
    .{ .name = "Free", .value = 0 },
    .{ .name = "Original", .value = -1 },
    .{ .name = "Square", .value = 1 },
    .{ .name = "5:4", .value = 5.0 / 4.0 },
    .{ .name = "4:3", .value = 4.0 / 3.0 },
    .{ .name = "3:2", .value = 3.0 / 2.0 },
    .{ .name = "16:9", .value = 16.0 / 9.0 },
};

/// Ratio `i` for a `pw` x `ph` picture, or null for free.
pub fn ratioFor(i: usize, pw: f64, ph: f64) ?f64 {
    const v = ratios[i].value;
    if (v == 0) return null;
    if (v < 0) return pw / ph;
    return if (ph > pw) 1 / v else v;
}

const expectApprox = struct {
    fn f(want: f64, got: f64) !void {
        try std.testing.expectApproxEqAbs(want, got, 1e-9);
    }
}.f;

test "a free corner drag stops at the picture's edge and at the smallest size" {
    const r = drag(.{ .x = 10, .y = 10, .w = 50, .h = 50 }, .se, 1000, 5, 100, 80, null);
    try expectApprox(90, r.w);
    try expectApprox(55, r.h);
    const s = drag(.{ .x = 10, .y = 10, .w = 50, .h = 50 }, .nw, 1000, 0, 100, 80, null);
    try expectApprox(60 - min_side, s.x);
    try expectApprox(min_side, s.w);
}

test "a corner drag at a ratio keeps it, anchored at the opposite corner and inside" {
    // 16:9 from the bottom right of (10, 10), pulled far right: the
    // height (70 below the anchor) limits it.
    const r = drag(.{ .x = 10, .y = 10, .w = 32, .h = 18 }, .se, 500, 0, 200, 80, 16.0 / 9.0);
    try expectApprox(10, r.x);
    try expectApprox(10, r.y);
    try expectApprox(70, r.h);
    try expectApprox(70 * 16.0 / 9.0, r.w);
    // From the top left corner the anchor is the bottom right.
    const s = drag(.{ .x = 50, .y = 40, .w = 20, .h = 20 }, .nw, -10, -5, 200, 80, 1);
    try expectApprox(70, s.x + s.w);
    try expectApprox(60, s.y + s.h);
    try expectApprox(s.w, s.h);
}

test "an edge drag at a ratio grows the other side about the middle" {
    const r = drag(.{ .x = 40, .y = 40, .w = 20, .h = 20 }, .e, 20, 0, 100, 100, 1);
    try expectApprox(40, r.x);
    try expectApprox(40, r.w);
    try expectApprox(30, r.y);
    try expectApprox(40, r.h);
}

test "moving keeps the crop inside" {
    const r = drag(.{ .x = 10, .y = 10, .w = 50, .h = 30 }, .move, -100, 100, 100, 80, null);
    try expectApprox(0, r.x);
    try expectApprox(50, r.y);
}

test "turning and mirroring carry the crop with the picture" {
    // In a 100 x 50 picture, a crop at its top right corner.
    const r: Rect = .{ .x = 80, .y = 0, .w = 20, .h = 10 };
    // Turned clockwise the picture is 50 x 100 and that corner is at
    // the bottom right.
    const t = r.turned(true, 100, 50);
    try expectApprox(40, t.x);
    try expectApprox(80, t.y);
    try expectApprox(10, t.w);
    try expectApprox(20, t.h);
    const back = t.turned(false, 50, 100);
    try expectApprox(r.x, back.x);
    try expectApprox(r.y, back.y);
    const m = r.mirrored(true, 100, 50);
    try expectApprox(0, m.x);
}

test "the largest crop at a ratio fills the picture's limiting side" {
    const r = largest(Rect.full(400, 300), 16.0 / 9.0, 400, 300);
    try expectApprox(400, r.w);
    try expectApprox(225, r.h);
    try expectApprox(37.5, r.y);
    try expectApprox(3.0 / 4.0, ratioFor(4, 300, 400).?);
}

test "hits find corners before edges, and the inside" {
    const r: Rect = .{ .x = 10, .y = 10, .w = 100, .h = 50 };
    try std.testing.expectEqual(Handle.nw, hit(r, .{ 12, 8 }, 6));
    try std.testing.expectEqual(Handle.e, hit(r, .{ 108, 30 }, 6));
    try std.testing.expectEqual(Handle.move, hit(r, .{ 50, 30 }, 6));
    try std.testing.expectEqual(Handle.none, hit(r, .{ 200, 30 }, 6));
}
