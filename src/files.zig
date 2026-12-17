//! What the viewer does to files: moving them to the Trash as the
//! freedesktop Trash specification says (as WayStep's file manager does),
//! deleting them, running programs, and the sizes and dates Properties
//! shows.

const std = @import("std");
const c = @import("c");

const gpa = std.heap.c_allocator;

pub fn join(buf: []u8, dir: []const u8, name: []const u8) [:0]const u8 {
    const sep: []const u8 = if (dir.len > 0 and dir[dir.len - 1] == '/') "" else "/";
    return std.fmt.bufPrintSentinel(buf, "{s}{s}{s}", .{ dir, sep, name }, 0) catch "";
}

fn exists(path: [:0]const u8) bool {
    var st: c.struct_stat = undefined;
    return c.lstat(path.ptr, &st) == 0;
}

/// Makes `path` and its parents, as `mkdir -p`.
fn makePath(path: []const u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= buf.len) return;
    @memcpy(buf[0..path.len], path);
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i == path.len or buf[i] == '/') {
            const saved = buf[i];
            buf[i] = 0;
            _ = c.mkdir(@ptrCast(&buf), 0o700);
            buf[i] = saved;
        }
    }
}

pub fn monotonicMs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, ts.tv_sec) * 1000 + @divTrunc(ts.tv_nsec, 1_000_000);
}

/// The freedesktop Trash.
pub const Trash = struct {
    /// The home trash, such as ~/.local/share/Trash (owned).
    home: [:0]const u8,
    uid: u32,

    pub fn init(env: *const std.process.Environ.Map, home_dir: []const u8) Trash {
        const data = if (env.get("XDG_DATA_HOME")) |x| (if (x.len > 0 and x[0] == '/') x else null) else null;
        const home = if (data) |d|
            std.fmt.allocPrintSentinel(gpa, "{s}/Trash", .{d}, 0) catch unreachable
        else
            std.fmt.allocPrintSentinel(gpa, "{s}/.local/share/Trash", .{home_dir}, 0) catch unreachable;
        return .{ .home = home, .uid = c.getuid() };
    }

    /// The trash for `path`: the home trash when it is on the same file
    /// system, else `.Trash-UID` at the top of the path's file system,
    /// whose top `top` is set to.
    fn trashFor(t: *const Trash, path: [:0]const u8, buf: []u8, top: *?[]const u8, top_buf: []u8) ![:0]const u8 {
        var hs: c.struct_stat = undefined;
        var ps: c.struct_stat = undefined;
        if (c.lstat(path.ptr, &ps) != 0) return error.Missing;
        makePath(t.home);
        if (c.stat(t.home.ptr, &hs) == 0 and hs.st_dev == ps.st_dev) {
            top.* = null;
            return std.fmt.bufPrintSentinel(buf, "{s}", .{t.home}, 0);
        }
        var dir: []const u8 = std.fs.path.dirname(path) orelse "/";
        while (true) {
            const parent = std.fs.path.dirname(dir) orelse break;
            var pb: [std.fs.max_path_bytes]u8 = undefined;
            const pz = std.fmt.bufPrintSentinel(&pb, "{s}", .{parent}, 0) catch break;
            var st: c.struct_stat = undefined;
            if (c.stat(pz.ptr, &st) != 0 or st.st_dev != ps.st_dev) break;
            dir = parent;
        }
        const tp = try std.fmt.bufPrint(top_buf, "{s}", .{dir});
        top.* = tp;
        return std.fmt.bufPrintSentinel(buf, "{s}/.Trash-{d}", .{ if (std.mem.eql(u8, tp, "/")) "" else tp, t.uid }, 0);
    }

    /// Where a picture went: its file in the trash and its info file.
    pub const Trashed = struct {
        file: [:0]u8,
        info: [:0]u8,

        pub fn deinit(x: Trashed) void {
            gpa.free(x.file);
            gpa.free(x.info);
        }

        /// Puts the file back at `path` and forgets its info.
        pub fn restore(x: Trashed, path: [:0]const u8) bool {
            if (exists(path)) return false;
            if (c.rename(x.file.ptr, path.ptr) != 0) return false;
            _ = c.unlink(x.info.ptr);
            return true;
        }
    };

    /// Moves `path` to its trash and writes its info file.
    pub fn put(t: *const Trash, path: [:0]const u8) !Trashed {
        var tb: [std.fs.max_path_bytes]u8 = undefined;
        var topb: [std.fs.max_path_bytes]u8 = undefined;
        var top: ?[]const u8 = null;
        const dir = try t.trashFor(path, &tb, &top, &topb);
        var fb: [std.fs.max_path_bytes]u8 = undefined;
        var ib: [std.fs.max_path_bytes]u8 = undefined;
        const files = join(&fb, dir, "files");
        const info = join(&ib, dir, "info");
        makePath(files);
        makePath(info);
        _ = c.chmod(dir.ptr, 0o700);
        // The file's own name, else with a number, claimed by making its
        // info file exclusively.
        const base = std.fs.path.basename(path);
        var name_buf: [300]u8 = undefined;
        var info_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        var n: u32 = 1;
        var info_path: [:0]const u8 = undefined;
        var name: []const u8 = undefined;
        var fd: c_int = -1;
        while (n < 10000) : (n += 1) {
            name = if (n == 1) base else try std.fmt.bufPrint(&name_buf, "{s}.{d}", .{ base, n });
            var tmp: [320]u8 = undefined;
            info_path = join(&info_path_buf, info, try std.fmt.bufPrint(&tmp, "{s}.trashinfo", .{name}));
            var fbuf: [std.fs.max_path_bytes]u8 = undefined;
            if (exists(join(&fbuf, files, name))) continue;
            fd = c.open(info_path.ptr, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC, @as(c_uint, 0o600));
            if (fd >= 0) break;
            if (std.c._errno().* != @backingInt(std.c.E.EXIST)) return error.CannotWriteInfo;
        }
        if (fd < 0) return error.CannotWriteInfo;
        var text: std.Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        const rel = if (top) |tp| (if (std.mem.eql(u8, tp, "/")) path[1..] else path[tp.len + 1 ..]) else path;
        try text.writer.writeAll("[Trash Info]\nPath=");
        try percentEncode(&text.writer, rel);
        var now: c.time_t = c.time(null);
        var tm: c.struct_tm = undefined;
        _ = c.localtime_r(&now, &tm);
        var db: [32]u8 = undefined;
        const dn = c.strftime(&db, db.len, "%Y-%m-%dT%H:%M:%S", &tm);
        try text.writer.print("\nDeletionDate={s}\n", .{db[0..dn]});
        const data = text.written();
        _ = c.write(fd, data.ptr, data.len);
        _ = c.close(fd);
        var dest_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dest = join(&dest_buf, files, name);
        if (c.rename(path.ptr, dest.ptr) != 0) {
            _ = c.unlink(info_path.ptr);
            return error.CannotMove;
        }
        const file = try gpa.dupeSentinel(u8, dest, 0);
        errdefer gpa.free(file);
        return .{ .file = file, .info = try gpa.dupeSentinel(u8, info_path, 0) };
    }
};

pub fn percentEncode(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |ch| {
        if (std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "-._~/", ch) != null) {
            try w.writeByte(ch);
        } else try w.print("%{X:0>2}", .{ch});
    }
}

/// `path` as a file:// URI, owned by the caller.
pub fn uri(path: []const u8) ![:0]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try out.writer.writeAll("file://");
    try percentEncode(&out.writer, path);
    try out.writer.writeByte(0);
    const s = try out.toOwnedSlice();
    return s[0 .. s.len - 1 :0];
}

/// The local paths of a text/uri-list, owned, each owned.
pub fn parseUriList(data: []const u8) std.ArrayList([:0]u8) {
    var out: std.ArrayList([:0]u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, data, "\r\n");
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0 or line[0] == '#') continue;
        const p = filePath(line) orelse continue;
        out.append(gpa, p) catch gpa.free(p);
    }
    return out;
}

/// The local path of a file:// URI, percent-decoded and owned; null for
/// any other URI. A plain path is taken as it is.
pub fn filePath(u: []const u8) ?[:0]u8 {
    var rest = u;
    if (std.mem.startsWith(u8, u, "file://")) {
        rest = u[7..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
        const host = rest[0..slash];
        if (host.len > 0 and !std.mem.eql(u8, host, "localhost")) return null;
        rest = rest[slash..];
    } else if (u.len == 0 or u[0] != '/') return null;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (rest[i] == '%' and i + 2 < rest.len) {
            if (std.fmt.parseInt(u8, rest[i + 1 .. i + 3], 16)) |b| {
                out.append(gpa, b) catch return null;
                i += 2;
                continue;
            } else |_| {}
        }
        out.append(gpa, rest[i]) catch return null;
    }
    return out.toOwnedSliceSentinel(gpa, 0) catch null;
}

/// Runs `argv` in a session of its own, so it outlives the viewer; the
/// child between them is waited for at once, so nothing is left to reap.
/// False when it cannot be found or started.
pub fn spawn(argv: []const [:0]const u8) bool {
    if (!onPath(argv[0])) return false;
    var ptrs: [16:null]?[*:0]const u8 = @splat(null);
    for (argv, 0..) |a, i| ptrs[i] = a.ptr;
    const pid = c.fork();
    if (pid < 0) return false;
    if (pid == 0) {
        _ = c.setsid();
        if (c.fork() == 0) {
            _ = c.execvp(ptrs[0].?, @ptrCast(&ptrs));
            c._exit(127);
        }
        c._exit(0);
    }
    var status: c_int = 0;
    _ = c.waitpid(pid, &status, 0);
    return true;
}

/// Whether `prog` is a program that can be run: a path, or on $PATH.
pub fn onPath(prog: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.mem.indexOfScalar(u8, prog, '/') != null) {
        const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{prog}, 0) catch return false;
        return c.access(z, c.X_OK) == 0;
    }
    const path = std.mem.span(c.getenv("PATH") orelse return false);
    var dirs = std.mem.splitScalar(u8, path, ':');
    while (dirs.next()) |d| {
        const z = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ if (d.len == 0) "." else d, prog }, 0) catch continue;
        if (c.access(z, c.X_OK) == 0) return true;
    }
    return false;
}

/// A size in bytes as GNOME shows it: decimal units, one decimal place
/// above kilobytes.
pub fn formatSize(buf: []u8, bytes: u64) []const u8 {
    if (bytes < 1000) return std.fmt.bufPrint(buf, "{d} bytes", .{bytes}) catch "";
    const units = [_][]const u8{ "kB", "MB", "GB", "TB" };
    var v: f64 = @floatFromInt(bytes);
    var i: usize = 0;
    v /= 1000;
    while (v >= 1000 and i + 1 < units.len) : (i += 1) v /= 1000;
    return std.fmt.bufPrint(buf, "{d:.1} {s}", .{ v, units[i] }) catch "";
}

/// A time as the local date and time.
pub fn formatTime(buf: []u8, t: i64) []const u8 {
    var tt: c.time_t = @intCast(t);
    var tm: c.struct_tm = undefined;
    if (c.localtime_r(&tt, &tm) == null) return "";
    const n = c.strftime(buf.ptr, buf.len, "%A, %e %B %Y, %H:%M", &tm);
    return std.mem.trim(u8, buf[0..n], " ");
}

/// An EXIF date ("YYYY:MM:DD HH:MM:SS") as the same, else as it is.
pub fn formatExifDate(buf: []u8, s: []const u8) []const u8 {
    if (s.len < 19) return s;
    var tm = std.mem.zeroes(c.struct_tm);
    tm.tm_year = (std.fmt.parseInt(c_int, s[0..4], 10) catch return s) - 1900;
    tm.tm_mon = (std.fmt.parseInt(c_int, s[5..7], 10) catch return s) - 1;
    tm.tm_mday = std.fmt.parseInt(c_int, s[8..10], 10) catch return s;
    tm.tm_hour = std.fmt.parseInt(c_int, s[11..13], 10) catch return s;
    tm.tm_min = std.fmt.parseInt(c_int, s[14..16], 10) catch return s;
    tm.tm_isdst = -1;
    if (tm.tm_mday == 0) return s;
    _ = c.mktime(&tm);
    const n = c.strftime(buf.ptr, buf.len, "%A, %e %B %Y, %H:%M", &tm);
    return std.mem.trim(u8, buf[0..n], " ");
}

test "sizes read as GNOME shows them" {
    var b: [32]u8 = undefined;
    try std.testing.expectEqualStrings("999 bytes", formatSize(&b, 999));
    try std.testing.expectEqualStrings("1.5 kB", formatSize(&b, 1500));
    try std.testing.expectEqualStrings("2.3 MB", formatSize(&b, 2_345_678));
}

test "file URIs become paths, and other URIs none" {
    const p = filePath("file:///home/me/My%20Pictures/caf%C3%A9.jpg").?;
    defer gpa.free(p);
    try std.testing.expectEqualStrings("/home/me/My Pictures/café.jpg", p);
    try std.testing.expect(filePath("file://server/a.png") == null);
    try std.testing.expect(filePath("https://example.com/a.png") == null);
    const u = try uri("/tmp/a b.png");
    defer gpa.free(u);
    try std.testing.expectEqualStrings("file:///tmp/a%20b.png", u);
}

test "a picture moved to the Trash keeps its name and where it came from" {
    var buf: [256]u8 = undefined;
    const tmpl = try std.fmt.bufPrintSentinel(&buf, "/tmp/iv-trash-XXXXXX", .{}, 0);
    const dir = std.mem.span(c.mkdtemp(tmpl.ptr) orelse return error.SkipZigTest);
    defer {
        var cmd: [300]u8 = undefined;
        _ = c.system((std.fmt.bufPrintSentinel(&cmd, "rm -rf '{s}'", .{dir}, 0) catch unreachable).ptr);
    }
    var pb: [300]u8 = undefined;
    const pic = join(&pb, dir, "a b.png");
    _ = c.close(c.open(pic.ptr, c.O_CREAT | c.O_WRONLY, @as(c_uint, 0o644)));
    var hb: [300]u8 = undefined;
    const t: Trash = .{ .home = try std.fmt.bufPrintSentinel(&hb, "{s}/Trash", .{dir}, 0), .uid = c.getuid() };
    const gone = try t.put(pic);
    defer gone.deinit();
    try std.testing.expect(!exists(pic));
    var fb: [300]u8 = undefined;
    try std.testing.expect(exists(try std.fmt.bufPrintSentinel(&fb, "{s}/Trash/files/a b.png", .{dir}, 0)));
    var ib: [300]u8 = undefined;
    const info = try std.fmt.bufPrintSentinel(&ib, "{s}/Trash/info/a b.png.trashinfo", .{dir}, 0);
    const fd = c.open(info.ptr, c.O_RDONLY);
    try std.testing.expect(fd >= 0);
    var data: [512]u8 = undefined;
    const n: usize = @intCast(c.read(fd, &data, data.len));
    _ = c.close(fd);
    var want: [300]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, data[0..n], try std.fmt.bufPrint(&want, "Path={s}/a%20b.png\n", .{dir})) != null);
    // Undo puts it back and removes its info.
    try std.testing.expect(gone.restore(pic));
    try std.testing.expect(exists(pic));
    try std.testing.expect(!exists(info));
}
