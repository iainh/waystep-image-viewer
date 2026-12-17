//! The pictures in the folder of the one shown, in the order Loupe walks
//! them with the arrow keys: by name, digits compared as numbers, so
//! "img2" comes before "img10". Pictures are known by their names'
//! extensions, as listing a large folder by content would be slow.

const std = @import("std");
const c = @import("c");

const gpa = std.heap.c_allocator;

/// Extensions of the formats wstk or gdk-pixbuf reads.
const extensions = [_][]const u8{
    "png", "jpg",  "jpeg", "jpe", "jfif", "gif", "webp", "tif",  "tiff", "bmp", "ico", "cur",
    "svg", "svgz", "xpm",  "ppm", "pgm",  "pbm", "pnm",  "tga",  "jxl",  "ani", "icns", "xbm",
    "qtif", "avif", "heic", "heif",
};

pub fn isPicture(name: []const u8) bool {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
    if (dot == 0) return false;
    const ext = name[dot + 1 ..];
    for (extensions) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    return false;
}

pub const Folder = struct {
    /// The folder's path, without a trailing slash (owned).
    dir: ?[:0]u8 = null,
    /// The pictures' names, in order (owned).
    names: std.ArrayList([:0]u8) = .empty,
    /// Show hidden pictures too; only when the one opened is hidden.
    hidden: bool = false,
    /// The names are the paths of pictures opened together, not a
    /// folder's contents.
    fixed: bool = false,

    pub fn deinit(f: *Folder) void {
        f.clear();
        f.names.deinit(gpa);
        if (f.dir) |d| gpa.free(d);
        f.* = .{};
    }

    fn clear(f: *Folder) void {
        for (f.names.items) |n| gpa.free(n);
        f.names.clearRetainingCapacity();
    }

    /// Lists `dir`.
    pub fn open(f: *Folder, dir: []const u8, hidden: bool) !void {
        const d = try gpa.dupeSentinel(u8, dir, 0);
        if (f.dir) |old| gpa.free(old);
        f.dir = d;
        f.hidden = hidden;
        f.fixed = false;
        f.reload();
    }

    /// The pictures `paths`, opened together, in the folder order.
    pub fn openList(f: *Folder, paths: []const []const u8) void {
        f.clear();
        if (f.dir) |d| gpa.free(d);
        f.dir = null;
        f.fixed = true;
        for (paths) |p| {
            if (f.indexOf(p) != null) continue;
            const n = gpa.dupeSentinel(u8, p, 0) catch continue;
            f.names.append(gpa, n) catch gpa.free(n);
        }
        std.mem.sort([:0]u8, f.names.items, {}, lessThan);
    }

    /// Lists the folder again; drops pictures opened together that are
    /// gone.
    pub fn reload(f: *Folder) void {
        if (f.fixed) {
            var i: usize = 0;
            while (i < f.names.items.len) {
                var st: c.struct_stat = undefined;
                if (c.stat(f.names.items[i].ptr, &st) == 0) {
                    i += 1;
                } else gpa.free(f.names.orderedRemove(i));
            }
            return;
        }
        f.clear();
        const dir = f.dir orelse return;
        const dh = c.opendir(dir.ptr) orelse return;
        defer _ = c.closedir(dh);
        while (c.readdir(dh)) |de| {
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&de.*.d_name)));
            if (name[0] == '.' and !f.hidden) continue;
            if (!isPicture(name)) continue;
            // Folders named like pictures are left out; d_type may be
            // unknown on some file systems, which stat answers.
            if (de.*.d_type == c.DT_DIR) continue;
            if (de.*.d_type == c.DT_UNKNOWN) {
                var st: c.struct_stat = undefined;
                if (c.fstatat(c.dirfd(dh), name.ptr, &st, 0) != 0 or st.st_mode & c.S_IFMT == c.S_IFDIR) continue;
            }
            const n = gpa.dupeSentinel(u8, name, 0) catch continue;
            f.names.append(gpa, n) catch gpa.free(n);
        }
        std.mem.sort([:0]u8, f.names.items, {}, lessThan);
    }

    fn lessThan(_: void, a: [:0]u8, b: [:0]u8) bool {
        return naturalOrder(a, b) == .lt;
    }

    /// Adds `name`, a file the listing left out, in its place.
    pub fn add(f: *Folder, name: []const u8) void {
        const n = gpa.dupeSentinel(u8, name, 0) catch return;
        f.names.insert(gpa, f.place(name), n) catch gpa.free(n);
    }

    pub fn indexOf(f: *const Folder, name: []const u8) ?usize {
        for (f.names.items, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
        return null;
    }

    /// Where `name` would be in the order, for the picture after one
    /// that is gone.
    pub fn place(f: *const Folder, name: []const u8) usize {
        for (f.names.items, 0..) |n, i| if (naturalOrder(name, n) != .gt) return i;
        return f.names.items.len;
    }

    /// The path of picture `i` in `buf`.
    pub fn path(f: *const Folder, i: usize, buf: []u8) ?[:0]const u8 {
        if (f.fixed) return std.fmt.bufPrintSentinel(buf, "{s}", .{f.names.items[i]}, 0) catch null;
        return std.fmt.bufPrintSentinel(buf, "{s}/{s}", .{ dirPrefix(f.dir orelse return null), f.names.items[i] }, 0) catch null;
    }
};

fn dirPrefix(d: []const u8) []const u8 {
    return if (std.mem.eql(u8, d, "/")) "" else d;
}

/// Names compared as people sort them: letters without case, runs of
/// digits by their value, then by the bytes themselves to break ties.
pub fn naturalOrder(a: []const u8, b: []const u8) std.math.Order {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        if (std.ascii.isDigit(a[i]) and std.ascii.isDigit(b[j])) {
            const ai = i;
            const bj = j;
            while (i < a.len and std.ascii.isDigit(a[i])) i += 1;
            while (j < b.len and std.ascii.isDigit(b[j])) j += 1;
            const na = std.mem.trimStart(u8, a[ai..i], "0");
            const nb = std.mem.trimStart(u8, b[bj..j], "0");
            if (na.len != nb.len) return std.math.order(na.len, nb.len);
            switch (std.mem.order(u8, na, nb)) {
                .eq => {},
                else => |o| return o,
            }
            continue;
        }
        const ca = std.ascii.toLower(a[i]);
        const cb = std.ascii.toLower(b[j]);
        if (ca != cb) return std.math.order(ca, cb);
        i += 1;
        j += 1;
    }
    if (a.len - i != b.len - j) return std.math.order(a.len - i, b.len - j);
    return std.mem.order(u8, a, b);
}

test "names sort with their numbers as numbers and letters without case" {
    var names = [_][]const u8{ "img10.png", "Img2.png", "img1.png", "b.png", "a.png", "img02.png" };
    std.mem.sort([]const u8, &names, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return naturalOrder(x, y) == .lt;
        }
    }.lt);
    const want = [_][]const u8{ "a.png", "b.png", "img1.png", "Img2.png", "img02.png", "img10.png" };
    for (want, names) |w, n| try std.testing.expectEqualStrings(w, n);
}

test "pictures are known by extension, in any case" {
    try std.testing.expect(isPicture("Photo.JPG"));
    try std.testing.expect(isPicture("x.svgz"));
    try std.testing.expect(!isPicture("notes.txt"));
    try std.testing.expect(!isPicture(".png"));
    try std.testing.expect(!isPicture("png"));
}

test "a folder lists its pictures in order, without hidden ones or folders" {
    var buf: [256]u8 = undefined;
    const tmpl = try std.fmt.bufPrintSentinel(&buf, "/tmp/iv-folder-XXXXXX", .{}, 0);
    const dir = c.mkdtemp(tmpl.ptr) orelse return error.SkipZigTest;
    const d = std.mem.span(dir);
    defer {
        var cmd: [300]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&cmd, "rm -rf '{s}'", .{d}, 0) catch unreachable;
        _ = c.system(z.ptr);
    }
    for ([_][]const u8{ "p10.png", "p9.jpg", ".hidden.png", "readme.txt" }) |n| {
        var pb: [300]u8 = undefined;
        const p = try std.fmt.bufPrintSentinel(&pb, "{s}/{s}", .{ d, n }, 0);
        const fd = c.open(p.ptr, c.O_CREAT | c.O_WRONLY, @as(c_uint, 0o644));
        _ = c.close(fd);
    }
    var pb: [300]u8 = undefined;
    _ = c.mkdir((try std.fmt.bufPrintSentinel(&pb, "{s}/dir.png", .{d}, 0)).ptr, 0o755);

    var f: Folder = .{};
    defer f.deinit();
    try f.open(d, false);
    try std.testing.expectEqual(@as(usize, 2), f.names.items.len);
    try std.testing.expectEqualStrings("p9.jpg", f.names.items[0]);
    try std.testing.expectEqualStrings("p10.png", f.names.items[1]);
    try std.testing.expectEqual(@as(usize, 1), f.place("p9z.png"));
    try f.open(d, true);
    try std.testing.expectEqual(@as(usize, 3), f.names.items.len);
}
