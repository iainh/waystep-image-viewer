//! The EXIF data a picture carries, as Loupe's properties show it: how
//! it is turned, the camera and its settings, when it was taken, where,
//! and who made it. Found in a JPEG's APP1 segment, a PNG's eXIf chunk,
//! a WebP's EXIF chunk, or a TIFF file's own first directory.

const std = @import("std");

pub const Rational = struct {
    num: u32,
    den: u32,

    pub fn value(r: Rational) f64 {
        if (r.den == 0) return 0;
        return @as(f64, @floatFromInt(r.num)) / @as(f64, @floatFromInt(r.den));
    }
};

/// What the picture says about itself. The strings point into the data
/// it was parsed from.
pub const Exif = struct {
    /// EXIF orientation, 1 to 8 (1: as stored).
    orientation: u8 = 1,
    make: ?[]const u8 = null,
    model: ?[]const u8 = null,
    software: ?[]const u8 = null,
    artist: ?[]const u8 = null,
    copyright: ?[]const u8 = null,
    description: ?[]const u8 = null,
    /// "YYYY:MM:DD HH:MM:SS".
    date_original: ?[]const u8 = null,
    lens: ?[]const u8 = null,
    exposure: ?Rational = null,
    f_number: ?Rational = null,
    focal_length: ?Rational = null,
    iso: ?u32 = null,
    /// Degrees, south and west negative.
    latitude: ?f64 = null,
    longitude: ?f64 = null,
    /// Pixels per inch, from XResolution and ResolutionUnit.
    dpi: ?f64 = null,
};

/// The TIFF block of the EXIF data in a whole file, or null.
pub fn find(file: []const u8) ?[]const u8 {
    if (file.len >= 4 and file[0] == 0xff and file[1] == 0xd8) return findJpeg(file);
    if (std.mem.startsWith(u8, file, "\x89PNG\r\n\x1a\n")) return findPng(file);
    if (file.len >= 16 and std.mem.startsWith(u8, file, "RIFF") and std.mem.eql(u8, file[8..12], "WEBP")) return findWebp(file);
    if (std.mem.startsWith(u8, file, "II*\x00") or std.mem.startsWith(u8, file, "MM\x00*")) return file;
    return null;
}

fn findJpeg(file: []const u8) ?[]const u8 {
    var i: usize = 2;
    while (i + 4 <= file.len) {
        if (file[i] != 0xff) return null;
        const marker = file[i + 1];
        // Padding between segments.
        if (marker == 0xff) {
            i += 1;
            continue;
        }
        // Start of scan or end of image: no more metadata.
        if (marker == 0xda or marker == 0xd9) return null;
        const len = std.mem.readInt(u16, file[i + 2 ..][0..2], .big);
        if (len < 2 or i + 2 + len > file.len) return null;
        const body = file[i + 4 .. i + 2 + len];
        if (marker == 0xe1 and std.mem.startsWith(u8, body, "Exif\x00\x00")) return body[6..];
        i += 2 + len;
    }
    return null;
}

fn findPng(file: []const u8) ?[]const u8 {
    var i: usize = 8;
    while (i + 12 <= file.len) {
        const len = std.mem.readInt(u32, file[i..][0..4], .big);
        const kind = file[i + 4 .. i + 8];
        if (len > file.len - i - 12) return null;
        if (std.mem.eql(u8, kind, "eXIf")) return file[i + 8 .. i + 8 + len];
        if (std.mem.eql(u8, kind, "IEND")) return null;
        i += 12 + len;
    }
    return null;
}

fn findWebp(file: []const u8) ?[]const u8 {
    var i: usize = 12;
    while (i + 8 <= file.len) {
        const len = std.mem.readInt(u32, file[i + 4 ..][0..4], .little);
        if (len > file.len - i - 8) return null;
        const body = file[i + 8 .. i + 8 + len];
        if (std.mem.eql(u8, file[i .. i + 4], "EXIF")) {
            // Some writers keep JPEG's "Exif\0\0" prefix.
            return if (std.mem.startsWith(u8, body, "Exif\x00\x00")) body[6..] else body;
        }
        i += 8 + len + (len & 1);
    }
    return null;
}

/// Parses a TIFF block. Whatever cannot be read is left out.
pub fn parse(tiff: []const u8) Exif {
    var e: Exif = .{};
    if (tiff.len < 8) return e;
    const endian: std.builtin.Endian = if (std.mem.eql(u8, tiff[0..2], "II")) .little else if (std.mem.eql(u8, tiff[0..2], "MM")) .big else return e;
    const r: Reader = .{ .d = tiff, .endian = endian };
    if (r.u16At(2) != 42) return e;
    var res_unit: u32 = 2;
    var x_res: ?Rational = null;
    const ifd0 = r.u32At(4) orelse return e;
    var sub: ?u32 = null;
    var gps: ?u32 = null;
    var it = r.entries(ifd0);
    while (it.next()) |en| switch (en.tag) {
        0x0112 => if (r.int(en)) |v| {
            if (v >= 1 and v <= 8) e.orientation = @intCast(v);
        },
        0x010e => e.description = r.string(en),
        0x010f => e.make = r.string(en),
        0x0110 => e.model = r.string(en),
        0x0131 => e.software = r.string(en),
        0x013b => e.artist = r.string(en),
        0x8298 => e.copyright = r.string(en),
        0x011a => x_res = r.rational(en, 0),
        0x0128 => res_unit = r.int(en) orelse 2,
        0x8769 => sub = r.int(en),
        0x8825 => gps = r.int(en),
        else => {},
    };
    if (x_res) |xr| if (xr.value() > 0) {
        e.dpi = switch (res_unit) {
            3 => xr.value() * 2.54,
            1 => null,
            else => xr.value(),
        };
    };
    if (sub) |off| {
        var si = r.entries(off);
        while (si.next()) |en| switch (en.tag) {
            0x829a => e.exposure = r.rational(en, 0),
            0x829d => e.f_number = r.rational(en, 0),
            0x8827 => e.iso = r.int(en),
            0x9003 => e.date_original = r.string(en),
            0x920a => e.focal_length = r.rational(en, 0),
            0xa434 => e.lens = r.string(en),
            else => {},
        };
    }
    if (gps) |off| {
        var lat_ref: u8 = 'N';
        var lon_ref: u8 = 'E';
        var lat: ?f64 = null;
        var lon: ?f64 = null;
        var gi = r.entries(off);
        while (gi.next()) |en| switch (en.tag) {
            1 => if (r.string(en)) |s| if (s.len > 0) {
                lat_ref = s[0];
            },
            2 => lat = r.degrees(en),
            3 => if (r.string(en)) |s| if (s.len > 0) {
                lon_ref = s[0];
            },
            4 => lon = r.degrees(en),
            else => {},
        };
        if (lat) |v| e.latitude = if (lat_ref == 'S') -v else v;
        if (lon) |v| e.longitude = if (lon_ref == 'W') -v else v;
    }
    return e;
}

const Entry = struct { tag: u16, kind: u16, count: u32, at: usize };

const Reader = struct {
    d: []const u8,
    endian: std.builtin.Endian,

    fn u16At(r: Reader, at: usize) ?u16 {
        if (at + 2 > r.d.len) return null;
        return std.mem.readInt(u16, r.d[at..][0..2], r.endian);
    }

    fn u32At(r: Reader, at: usize) ?u32 {
        if (at + 4 > r.d.len) return null;
        return std.mem.readInt(u32, r.d[at..][0..4], r.endian);
    }

    const Entries = struct {
        r: Reader,
        at: usize,
        left: u16,

        fn next(it: *Entries) ?Entry {
            if (it.left == 0 or it.at + 12 > it.r.d.len) return null;
            it.left -= 1;
            defer it.at += 12;
            return .{
                .tag = it.r.u16At(it.at).?,
                .kind = it.r.u16At(it.at + 2).?,
                .count = it.r.u32At(it.at + 4).?,
                .at = it.at + 8,
            };
        }
    };

    fn entries(r: Reader, off: usize) Entries {
        return .{ .r = r, .at = off + 2, .left = r.u16At(off) orelse 0 };
    }

    /// Where an entry's values are: in the entry when they fit in four
    /// bytes, else at the offset it holds.
    fn values(r: Reader, en: Entry, size: usize) ?[]const u8 {
        const n = std.math.mul(usize, size, en.count) catch return null;
        const at: usize = if (n <= 4) en.at else r.u32At(en.at) orelse return null;
        if (at > r.d.len or n > r.d.len - at) return null;
        return r.d[at .. at + n];
    }

    fn int(r: Reader, en: Entry) ?u32 {
        if (en.count == 0) return null;
        return switch (en.kind) {
            1, 7 => if (r.values(en, 1)) |v| v[0] else null,
            3 => if (r.u16At(en.at)) |v| v else null,
            4, 9 => r.u32At(en.at),
            else => null,
        };
    }

    /// An ASCII value, without its NUL and the spaces around it; null
    /// when empty.
    fn string(r: Reader, en: Entry) ?[]const u8 {
        if (en.kind != 2 and en.kind != 7) return null;
        const v = r.values(en, 1) orelse return null;
        const end = std.mem.indexOfScalar(u8, v, 0) orelse v.len;
        const s = std.mem.trim(u8, v[0..end], " ");
        return if (s.len == 0) null else s;
    }

    fn rational(r: Reader, en: Entry, i: usize) ?Rational {
        if (en.kind != 5 and en.kind != 10) return null;
        if (i >= en.count) return null;
        const v = r.values(en, 8) orelse return null;
        const at = @intFromPtr(v.ptr) - @intFromPtr(r.d.ptr) + i * 8;
        return .{ .num = r.u32At(at).?, .den = r.u32At(at + 4).? };
    }

    /// Degrees, minutes and seconds as degrees.
    fn degrees(r: Reader, en: Entry) ?f64 {
        if (en.count < 3) return null;
        const d = r.rational(en, 0) orelse return null;
        const m = r.rational(en, 1) orelse return null;
        const s = r.rational(en, 2) orelse return null;
        return d.value() + m.value() / 60 + s.value() / 3600;
    }
};

// ---- tests ----

/// A little-endian or big-endian TIFF block written by hand for the tests.
const Builder = struct {
    buf: [512]u8 = @splat(0),
    len: usize = 0,
    endian: std.builtin.Endian,

    fn put16(b: *Builder, v: u16) void {
        std.mem.writeInt(u16, b.buf[b.len..][0..2], v, b.endian);
        b.len += 2;
    }
    fn put32(b: *Builder, v: u32) void {
        std.mem.writeInt(u32, b.buf[b.len..][0..4], v, b.endian);
        b.len += 4;
    }
    fn bytes(b: *Builder, s: []const u8) void {
        @memcpy(b.buf[b.len..][0..s.len], s);
        b.len += s.len;
    }
};

test "a big-endian block gives its orientation, camera, settings and place" {
    var b: Builder = .{ .endian = .big };
    b.bytes("MM");
    b.put16(42);
    b.put32(8);
    // IFD0 at 8: orientation 6, Make "Canon" (offset), Exif IFD, GPS IFD.
    b.put16(4);
    b.put16(0x0112);
    b.put16(3);
    b.put32(1);
    b.put16(6);
    b.put16(0);
    b.put16(0x010f);
    b.put16(2);
    b.put32(6);
    b.put32(200); // "Canon\0"
    b.put16(0x8769);
    b.put16(4);
    b.put32(1);
    b.put32(100);
    b.put16(0x8825);
    b.put16(4);
    b.put32(1);
    b.put32(300);
    b.put32(0);
    // Exif IFD at 100: FNumber 28/10 (at 150), ISO 400.
    b.len = 100;
    b.put16(2);
    b.put16(0x829d);
    b.put16(5);
    b.put32(1);
    b.put32(150);
    b.put16(0x8827);
    b.put16(3);
    b.put32(1);
    b.put16(400);
    b.put16(0);
    b.put32(0);
    b.len = 150;
    b.put32(28);
    b.put32(10);
    b.len = 200;
    b.bytes("Canon\x00");
    // GPS IFD at 300: S 33° 30' 0", W 70° 15' 36".
    b.len = 300;
    b.put16(4);
    b.put16(1);
    b.put16(2);
    b.put32(2);
    b.bytes("S\x00\x00\x00");
    b.put16(2);
    b.put16(5);
    b.put32(3);
    b.put32(400);
    b.put16(3);
    b.put16(2);
    b.put32(2);
    b.bytes("W\x00\x00\x00");
    b.put16(4);
    b.put16(5);
    b.put32(3);
    b.put32(424);
    b.put32(0);
    b.len = 400;
    for ([_]u32{ 33, 1, 30, 1, 0, 1, 70, 1, 15, 1, 36, 1 }) |v| b.put32(v);

    const e = parse(b.buf[0..]);
    try std.testing.expectEqual(@as(u8, 6), e.orientation);
    try std.testing.expectEqualStrings("Canon", e.make.?);
    try std.testing.expectEqual(@as(f64, 2.8), e.f_number.?.value());
    try std.testing.expectEqual(@as(u32, 400), e.iso.?);
    try std.testing.expectApproxEqAbs(@as(f64, -33.5), e.latitude.?, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, -70.26), e.longitude.?, 1e-9);
}

test "a JPEG's APP1 segment is found past other segments, and a PNG's eXIf chunk" {
    // Little-endian block: IFD0 with orientation 8 only.
    var b: Builder = .{ .endian = .little };
    b.bytes("II");
    b.put16(42);
    b.put32(8);
    b.put16(1);
    b.put16(0x0112);
    b.put16(3);
    b.put32(1);
    b.put16(8);
    b.put16(0);
    b.put32(0);
    const tiff = b.buf[0..b.len];

    var jpeg: [128]u8 = undefined;
    var n: usize = 0;
    const app0 = "\xff\xd8\xff\xe0\x00\x06JFIF";
    @memcpy(jpeg[0..app0.len], app0);
    n = app0.len;
    jpeg[n] = 0xff;
    jpeg[n + 1] = 0xe1;
    std.mem.writeInt(u16, jpeg[n + 2 ..][0..2], @intCast(2 + 6 + tiff.len), .big);
    @memcpy(jpeg[n + 4 ..][0..6], "Exif\x00\x00");
    @memcpy(jpeg[n + 10 ..][0..tiff.len], tiff);
    n += 10 + tiff.len;
    try std.testing.expectEqual(@as(u8, 8), parse(find(jpeg[0..n]).?).orientation);

    var png: [128]u8 = undefined;
    @memcpy(png[0..8], "\x89PNG\r\n\x1a\n");
    std.mem.writeInt(u32, png[8..12], @intCast(tiff.len), .big);
    @memcpy(png[12..16], "eXIf");
    @memcpy(png[16..][0..tiff.len], tiff);
    try std.testing.expectEqual(@as(u8, 8), parse(find(png[0 .. 20 + tiff.len]).?).orientation);
}

test "a value whose offset runs past the block is left out" {
    var b: Builder = .{ .endian = .little };
    b.bytes("II");
    b.put16(42);
    b.put32(8);
    b.put16(1);
    b.put16(0x010f);
    b.put16(2);
    b.put32(40);
    b.put32(0xfffffff0);
    b.put32(0);
    try std.testing.expectEqual(@as(?[]const u8, null), parse(b.buf[0..b.len]).make);
}
