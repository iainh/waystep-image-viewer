//! Where the picture is in the window: its zoom, the point of it at the
//! middle of the view, and its quarter turns, as Loupe's image widget
//! keeps them. Lengths are in the window's logical pixels; the
//! picture's own are in its pixels as turned.
//!
//! Best fit shows the whole picture, never larger than its own size; a
//! picture that does not fill the view stays in its middle; zooming keeps
//! the point under the pointer where it is.

const std = @import("std");

/// Loupe's limits and steps.
pub const max_zoom: f64 = 20;
/// The picture's shorter side never shrinks below this many pixels.
const smallest_side: f64 = 16;
pub const step_button: f64 = 1.5;
pub const step_wheel: f64 = 1.3;

pub const View = struct {
    /// The picture's size as stored (before turning).
    width: f64 = 1,
    height: f64 = 1,
    /// Quarter turns clockwise, 0 to 3.
    turns: u2 = 0,
    zoom: f64 = 1,
    /// Zoom follows the view's size, as best fit.
    fit: bool = true,
    /// The point of the turned picture at the view's middle.
    cx: f64 = 0.5,
    cy: f64 = 0.5,
    /// The view's size.
    vw: f64 = 1,
    vh: f64 = 1,
    /// The zoom that shows one picture pixel on one device pixel: 100%,
    /// which best fit does not go past (1 / the output's scale).
    native: f64 = 1,
    /// Space kept clear around the picture at best fit.
    margin: f64 = 0,

    /// A view of a new picture, best fit.
    pub fn reset(v: *View, w: f64, h: f64) void {
        v.width = @max(1, w);
        v.height = @max(1, h);
        v.turns = 0;
        v.setFit();
    }

    /// The picture's size as turned.
    pub fn turnedWidth(v: *const View) f64 {
        return if (v.turns & 1 == 1) v.height else v.width;
    }

    pub fn turnedHeight(v: *const View) f64 {
        return if (v.turns & 1 == 1) v.width else v.height;
    }

    pub fn bestFit(v: *const View) f64 {
        const w = @max(1, v.vw - 2 * v.margin);
        const h = @max(1, v.vh - 2 * v.margin);
        return @min(v.native, @min(w / v.turnedWidth(), h / v.turnedHeight()));
    }

    pub fn minZoom(v: *const View) f64 {
        const short = @min(v.width, v.height);
        const floor = if (short < smallest_side) v.native else smallest_side / short;
        return @min(floor, v.bestFit());
    }

    /// The zoom as Loupe shows it: 100% at one picture pixel a device
    /// pixel.
    pub fn percent(v: *const View) f64 {
        return v.zoom / v.native * 100;
    }

    /// Sets the output's scale.
    pub fn setScale(v: *View, scale: f64) void {
        const n = 1 / scale;
        if (n == v.native) return;
        const pct = v.zoom / v.native;
        v.native = n;
        if (v.fit) v.setFit() else v.zoomAt(pct * n, null);
    }

    /// Sets the view's size, refitting or keeping the middle point.
    pub fn resize(v: *View, w: f64, h: f64) void {
        v.vw = @max(1, w);
        v.vh = @max(1, h);
        if (v.fit) v.setFit() else v.clamp();
    }

    pub fn setFit(v: *View) void {
        v.fit = true;
        v.zoom = v.bestFit();
        v.cx = v.turnedWidth() / 2;
        v.cy = v.turnedHeight() / 2;
    }

    /// Zooms to `z`, keeping the picture's point at (px, py) of the view
    /// where it is; the view's middle when null.
    pub fn zoomAt(v: *View, z: f64, at: ?[2]f64) void {
        const nz = std.math.clamp(z, v.minZoom(), @max(v.minZoom(), max_zoom * v.native));
        const p = at orelse .{ v.vw / 2, v.vh / 2 };
        const dx = p[0] - v.vw / 2;
        const dy = p[1] - v.vh / 2;
        const ix = v.cx + dx / v.zoom;
        const iy = v.cy + dy / v.zoom;
        v.zoom = nz;
        v.fit = false;
        v.cx = ix - dx / nz;
        v.cy = iy - dy / nz;
        v.clamp();
        // Zooming back out to the fit is best fit again, as in Loupe.
        if (@abs(nz - v.bestFit()) < 1e-9) v.setFit();
    }

    /// Moves the picture by (dx, dy) view pixels.
    pub fn pan(v: *View, dx: f64, dy: f64) void {
        v.cx -= dx / v.zoom;
        v.cy -= dy / v.zoom;
        v.clamp();
    }

    /// Whether the picture is larger than the view, so it can be moved.
    pub fn pannable(v: *const View) bool {
        return v.turnedWidth() * v.zoom > v.vw + 0.5 or v.turnedHeight() * v.zoom > v.vh + 0.5;
    }

    /// Turns the picture a quarter clockwise (or back), keeping the same
    /// point at the middle.
    pub fn turn(v: *View, clockwise: bool) void {
        const tw = v.turnedWidth();
        const th = v.turnedHeight();
        const ox = v.cx;
        const oy = v.cy;
        if (clockwise) {
            v.turns +%= 1;
            v.cx = th - oy;
            v.cy = ox;
        } else {
            v.turns -%= 1;
            v.cx = oy;
            v.cy = tw - ox;
        }
        if (v.fit) v.setFit() else v.clamp();
    }

    /// Keeps the picture over as much of the view as it can cover, and in
    /// the middle along a side it does not fill.
    fn clamp(v: *View) void {
        inline for (.{ .{ "cx", "vw" }, .{ "cy", "vh" } }, 0..) |f, i| {
            const size = if (i == 0) v.turnedWidth() else v.turnedHeight();
            const half = @field(v, f[1]) / 2 / v.zoom;
            @field(v, f[0]) = if (size * v.zoom <= @field(v, f[1])) size / 2 else std.math.clamp(@field(v, f[0]), half, size - half);
        }
    }

    /// The picture's rectangle on the view: x, y, width, height.
    pub fn rect(v: *const View) [4]f64 {
        const w = v.turnedWidth() * v.zoom;
        const h = v.turnedHeight() * v.zoom;
        return .{ v.vw / 2 - v.cx * v.zoom, v.vh / 2 - v.cy * v.zoom, w, h };
    }

    /// The turned picture's point at view point (x, y).
    pub fn toImage(v: *const View, x: f64, y: f64) [2]f64 {
        return .{ v.cx + (x - v.vw / 2) / v.zoom, v.cy + (y - v.vh / 2) / v.zoom };
    }

    /// The point of the picture as stored under turned point (u, v).
    pub fn unturn(v: *const View, u: f64, w: f64) [2]f64 {
        return unturnPoint(v.turns, v.width, v.height, u, w);
    }
};

/// The stored picture's point (W x H) under point (u, v) of it turned
/// `turns` quarters clockwise.
pub fn unturnPoint(turns: u2, width: f64, height: f64, u: f64, v: f64) [2]f64 {
    return switch (turns) {
        0 => .{ u, v },
        1 => .{ v, height - u },
        2 => .{ width - u, height - v },
        3 => .{ width - v, u },
    };
}

/// The next zoom up or down from `z` for the menu's steps.
pub fn stepped(z: f64, up: bool, factor: f64) f64 {
    return if (up) z * factor else z / factor;
}

const expectApprox = struct {
    fn f(want: f64, got: f64) !void {
        try std.testing.expectApproxEqAbs(want, got, 1e-9);
    }
}.f;

test "best fit shrinks a large picture to the view but never enlarges a small one" {
    var v: View = .{};
    v.resize(800, 600);
    v.reset(4000, 1000);
    try expectApprox(0.2, v.zoom);
    const r = v.rect();
    try expectApprox(0, r[0]);
    try expectApprox(200, r[1]);
    v.reset(100, 50);
    try expectApprox(1, v.zoom);
    try expectApprox(350, v.rect()[0]);
}

test "zooming keeps the point under the pointer still" {
    var v: View = .{};
    v.resize(800, 600);
    v.reset(4000, 3000);
    // At 0.2 the picture fills the view; zoom 1 at (100, 450).
    const before = v.toImage(100, 450);
    v.zoomAt(1, .{ 100, 450 });
    const after = v.toImage(100, 450);
    try expectApprox(before[0], after[0]);
    try expectApprox(before[1], after[1]);
    try std.testing.expect(!v.fit);
}

test "panning stops at the picture's edges, and a side that fits stays in the middle" {
    var v: View = .{};
    v.resize(800, 600);
    v.reset(2000, 400);
    v.zoomAt(1, null);
    v.pan(10000, 10000);
    // The left edge reaches the view's left; vertically it is centred.
    const r = v.rect();
    try expectApprox(0, r[0]);
    try expectApprox(100, r[1]);
    v.pan(-10000, 0);
    try expectApprox(800, v.rect()[0] + v.rect()[2]);
}

test "zooming out past the fit returns to best fit, and limits hold" {
    var v: View = .{};
    v.resize(800, 600);
    v.reset(4000, 3000);
    v.zoomAt(0.0001, null);
    // The fit (0.2) is above the 16-pixel floor (0.0053), so it stops
    // at the smallest of the two.
    try expectApprox(16.0 / 3000.0, v.zoom);
    v.zoomAt(1000, null);
    try expectApprox(max_zoom, v.zoom);
    v.zoomAt(0.2, null);
    try std.testing.expect(v.fit);
}

test "at scale 2, 100% is half a logical pixel a picture pixel, and best fit stops there" {
    var v: View = .{};
    v.resize(800, 600);
    v.setScale(2);
    v.reset(1000, 500);
    try expectApprox(0.5, v.zoom);
    try expectApprox(100, v.percent());
    v.zoomAt(2 * v.native, null);
    try expectApprox(200, v.percent());
    v.setScale(1);
    try expectApprox(200, v.percent());
    try expectApprox(2, v.zoom);
}

test "a turn keeps the same point of the picture at the middle" {
    var v: View = .{};
    v.resize(800, 600);
    v.reset(4000, 2000);
    v.zoomAt(1, null);
    v.pan(500, 300);
    const mid = v.unturn(v.cx, v.cy);
    v.turn(true);
    try std.testing.expectEqual(@as(u2, 1), v.turns);
    const after = v.unturn(v.cx, v.cy);
    try expectApprox(mid[0], after[0]);
    try expectApprox(mid[1], after[1]);
    v.turn(false);
    v.turn(false);
    try std.testing.expectEqual(@as(u2, 3), v.turns);
    const back = v.unturn(v.cx, v.cy);
    try expectApprox(mid[0], back[0]);
    try expectApprox(mid[1], back[1]);
}

test "unturning maps each turned corner to the stored corner it came from" {
    // A 4 x 2 picture turned clockwise is 2 x 4: its top right corner
    // (2, 0) is the stored top left (0, 0).
    const p = unturnPoint(1, 4, 2, 2, 0);
    try expectApprox(0, p[0]);
    try expectApprox(0, p[1]);
    // Turned three times (counter-clockwise once), the top left (0, 0)
    // is the stored top right (4, 0).
    const q = unturnPoint(3, 4, 2, 0, 0);
    try expectApprox(4, q[0]);
    try expectApprox(0, q[1]);
}
