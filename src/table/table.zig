//! bmstable difficulty tables: HTML meta tag to header JSON (with "course") to data JSON.
const std = @import("std");
const core = @import("actuon_core");
const http = @import("../platform/http.zig");
const db_mod = @import("../db/db.zig");
const Db = db_mod.Db;
const J = std.json.Value;

pub fn findMeta(html: []const u8) ?[]const u8 {
    var pos: usize = 0;
    while (std.ascii.findIgnoreCase(html[pos..], "<meta")) |off| {
        const start = pos + off;
        const end = std.mem.indexOfScalarPos(u8, html, start, '>') orelse return null;
        pos = end;
        const tag = html[start..end];
        if (std.ascii.findIgnoreCase(tag, "bmstable") == null) continue;
        if (std.ascii.findIgnoreCase(tag, "name") == null) continue;
        const c_at = std.ascii.findIgnoreCase(tag, "content") orelse continue;
        const eq = std.mem.indexOfScalarPos(u8, tag, c_at, '=') orelse continue;
        var i = eq + 1;
        while (i < tag.len and tag[i] == ' ') i += 1;
        if (i >= tag.len) continue;
        const q = tag[i];
        if (q == '"' or q == '\'') {
            const close = std.mem.indexOfScalarPos(u8, tag, i + 1, q) orelse continue;
            return tag[i + 1 .. close];
        }
        const close = std.mem.indexOfAnyPos(u8, tag, i, " /") orelse tag.len;
        return tag[i..close];
    }
    return null;
}

fn utf8Bytes(a: std.mem.Allocator, bytes_in: []const u8) ![]const u8 {
    var bytes = bytes_in;
    if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) bytes = bytes[3..];
    if (!std.unicode.utf8ValidateSlice(bytes)) {
        bytes = try core.encoding.toUtf8(a, bytes, core.encoding.detect(bytes));
    }
    return bytes;
}

/// Table JSON is UTF-8 by spec, but older tables are served as Shift-JIS.
fn parseJson(a: std.mem.Allocator, bytes_in: []const u8) !J {
    return std.json.parseFromSliceLeaky(J, a, try utf8Bytes(a, bytes_in), .{ .allocate = .alloc_always });
}

const RawLevel = struct {
    text: []const u8 = "",

    pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !RawLevel {
        const tok = try source.nextAllocMax(a, .alloc_if_needed, options.max_value_len.?);
        return switch (tok) {
            .string, .allocated_string => |s| .{ .text = s },
            .number, .allocated_number => |s| .{ .text = s },
            .object_begin => {
                try source.skipValue();
                return .{};
            },
            .array_begin => {
                try source.skipValue();
                return .{};
            },
            else => .{},
        };
    }
};

const RawStr = struct {
    text: []const u8 = "",

    pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !RawStr {
        const tok = try source.nextAllocMax(a, .alloc_if_needed, options.max_value_len.?);
        return switch (tok) {
            .string, .allocated_string => |s| .{ .text = s },
            .object_begin, .array_begin => {
                try source.skipValue();
                return .{};
            },
            else => .{},
        };
    }
};

const TableRow = struct {
    valid: bool = false,
    level: RawLevel = .{},
    md5: RawStr = .{},
    sha256: RawStr = .{},
    title: RawStr = .{},
    artist: RawStr = .{},
    url: RawStr = .{},

    pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !TableRow {
        const tok = try source.peekNextTokenType();
        if (tok != .object_begin) {
            try source.skipValue();
            return .{};
        }
        _ = try source.next();
        var row: TableRow = .{ .valid = true };
        while (true) {
            const key_tok = try source.nextAllocMax(a, .alloc_if_needed, options.max_value_len.?);
            const key = switch (key_tok) {
                .object_end => return row,
                .string, .allocated_string => |s| s,
                else => return error.UnexpectedToken,
            };
            if (std.mem.eql(u8, key, "level")) {
                row.level = try RawLevel.jsonParse(a, source, options);
            } else if (std.mem.eql(u8, key, "md5")) {
                row.md5 = try RawStr.jsonParse(a, source, options);
            } else if (std.mem.eql(u8, key, "sha256")) {
                row.sha256 = try RawStr.jsonParse(a, source, options);
            } else if (std.mem.eql(u8, key, "title")) {
                row.title = try RawStr.jsonParse(a, source, options);
            } else if (std.mem.eql(u8, key, "artist")) {
                row.artist = try RawStr.jsonParse(a, source, options);
            } else if (std.mem.eql(u8, key, "url")) {
                row.url = try RawStr.jsonParse(a, source, options);
            } else {
                try source.skipValue();
            }
        }
    }
};

fn str(v: ?J) []const u8 {
    const x = v orelse return "";
    return if (x == .string) x.string else "";
}

/// Levels may be strings or numbers in the wild.
fn levelStr(a: std.mem.Allocator, v: ?J) ![]const u8 {
    const x = v orelse return "";
    return switch (x) {
        .string => |s| s,
        .integer => |i| std.fmt.allocPrint(a, "{d}", .{i}),
        .float => |f| std.fmt.allocPrint(a, "{d}", .{f}),
        else => "",
    };
}

fn parseFinite(s: []const u8) ?f64 {
    const v = std.fmt.parseFloat(f64, s) catch return null;
    return if (std.math.isFinite(v)) v else null;
}

fn levelLess(_: void, l: []const u8, r: []const u8) bool {
    const ln = parseFinite(l);
    const rn = parseFinite(r);
    if (ln != null and rn != null) return ln.? < rn.?;
    if (ln != null) return true;
    if (rn != null) return false;
    return std.mem.lessThan(u8, l, r);
}

fn hashList(a: std.mem.Allocator, course: std.json.ObjectMap) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const add = struct {
        fn f(o: *std.ArrayList(u8), al: std.mem.Allocator, kind: u8, h: []const u8) !void {
            if (h.len == 0) return;
            if (o.items.len > 0) try o.append(al, ',');
            try o.append(al, kind);
            try o.append(al, ':');
            try o.appendSlice(al, h);
        }
    }.f;
    if (course.get("md5")) |m| if (m == .array) for (m.array.items) |h| try add(&out, a, 'm', str(h));
    if (course.get("sha256")) |m| if (m == .array) for (m.array.items) |h| try add(&out, a, 's', str(h));
    if (course.get("charts")) |m| if (m == .array) for (m.array.items) |ch| {
        if (ch != .object) continue;
        const sha = str(ch.object.get("sha256"));
        if (sha.len > 0) try add(&out, a, 's', sha) else try add(&out, a, 'm', str(ch.object.get("md5")));
    };
    return out.toOwnedSlice(a);
}

fn storeCourse(a: std.mem.Allocator, st: db_mod.Stmt, url: []const u8, v: J) !bool {
    if (v != .object) return false;
    const hashes = try hashList(a, v.object);
    if (hashes.len == 0) return false;
    var constraints: std.ArrayList(u8) = .empty;
    if (v.object.get("constraint")) |cs| if (cs == .array) for (cs.array.items) |x| {
        try constraints.appendSlice(a, str(x));
        try constraints.append(a, ',');
    };
    st.bindText(1, url);
    st.bindText(2, str(v.object.get("name")));
    st.bindText(3, hashes);
    st.bindText(4, constraints.items);
    _ = try st.step();
    st.reset();
    return true;
}

pub const FetchResult = struct { songs: u32, courses: u32 };

pub fn store(gpa: std.mem.Allocator, d: Db, url: []const u8, head_bytes: []const u8, data_bytes: []const u8) !FetchResult {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const head = try parseJson(a, head_bytes);
    if (head != .object) return error.BadTable;
    const data_utf8 = try utf8Bytes(a, data_bytes);
    const rows = std.json.parseFromSliceLeaky([]const TableRow, a, data_utf8, .{ .allocate = .alloc_if_needed }) catch |e| switch (e) {
        error.UnexpectedToken => return error.BadTable,
        else => return e,
    };

    var levels: std.StringArrayHashMapUnmanaged(void) = .empty;
    if (head.object.get("level_order")) |lo| if (lo == .array) {
        for (lo.array.items) |l| try levels.put(a, try levelStr(a, l), {});
    };
    var extra: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (rows) |row| {
        if (!row.valid) continue;
        const l = row.level.text;
        if (!levels.contains(l)) try extra.put(a, l, {});
    }
    const rest = try a.dupe([]const u8, extra.keys());
    std.mem.sort([]const u8, rest, {}, levelLess);
    for (rest) |l| try levels.put(a, l, {});

    try d.exec("BEGIN");
    errdefer d.exec("ROLLBACK") catch {};
    // A new course may reuse a freed id, and removing a table in settings leaves its scores behind.
    try d.exec("DELETE FROM course_score WHERE course_id NOT IN (SELECT id FROM course)");
    // Courses keep their rows, because their scores point at the ids. Empty hashes mark the ones to drop.
    for ([_][]const u8{ "DELETE FROM table_song WHERE url=?1", "UPDATE course SET hashes='' WHERE table_url=?1" }) |sql| {
        const del = try d.prepare(sql);
        defer del.deinit();
        del.bindText(1, url);
        _ = try del.step();
    }
    const meta = try d.prepare("INSERT OR REPLACE INTO bms_table(url,name,symbol) VALUES(?1,?2,?3)");
    defer meta.deinit();
    meta.bindText(1, url);
    meta.bindText(2, str(head.object.get("name")));
    meta.bindText(3, str(head.object.get("symbol")));
    _ = try meta.step();

    const ins = try d.prepare("INSERT INTO table_song(url,level,ord,md5,sha256,title,artist,zip_url) VALUES(?1,?2,?3,?4,?5,?6,?7,?8)");
    defer ins.deinit();
    const own_host = http.urlHost(url);
    var songs: u32 = 0;
    for (rows, 0..) |row, i| {
        if (!row.valid) continue;
        const l = row.level.text;
        const li = levels.getIndex(l) orelse 0;
        ins.bindText(1, url);
        ins.bindText(2, l);
        ins.bindInt(3, @intCast(li * 1_000_000 + i));
        ins.bindText(4, row.md5.text);
        ins.bindText(5, row.sha256.text);
        ins.bindText(6, row.title.text);
        ins.bindText(7, row.artist.text);
        const zip = row.url.text;
        ins.bindText(8, if (zip.len > 0 and refAllowedHost(own_host, zip)) zip else "");
        _ = try ins.step();
        ins.reset();
        songs += 1;
    }
    var courses: u32 = 0;
    if (head.object.get("course")) |cv| if (cv == .array) {
        const cs = try d.prepare("INSERT INTO course(table_url,name,hashes,constraints) VALUES(?1,?2,?3,?4) ON CONFLICT(table_url,name) DO UPDATE SET hashes=excluded.hashes, constraints=excluded.constraints");
        defer cs.deinit();
        for (cv.array.items) |item| {
            // Both a flat list and a list of groups exist in the wild.
            if (item == .array) {
                for (item.array.items) |x| {
                    if (try storeCourse(a, cs, url, x)) courses += 1;
                }
            } else {
                if (try storeCourse(a, cs, url, item)) courses += 1;
            }
        }
    };
    const gone = try d.prepare("DELETE FROM course WHERE table_url=?1 AND hashes=''");
    defer gone.deinit();
    gone.bindText(1, url);
    _ = try gone.step();
    try d.exec("DELETE FROM course_score WHERE course_id NOT IN (SELECT id FROM course)");
    try d.exec("COMMIT");
    return .{ .songs = songs, .courses = courses };
}

/// Plain HTTP past the player's own network: a password or IR token sent there could be read on the way.
pub fn sendsInClear(url: []const u8) bool {
    if (!std.ascii.startsWithIgnoreCase(url, "http://")) return false;
    return !http.isPrivateHost(http.urlHost(url) orelse return true);
}

/// The player chose the table's own host, so a table on the home network can still use it.
fn refAllowedHost(own_host: ?[]const u8, ref_url: []const u8) bool {
    const host = http.urlHost(ref_url) orelse return false;
    if (own_host) |own| if (std.ascii.eqlIgnoreCase(own, host)) return true;
    return !http.isPrivateHost(host);
}

fn refAllowed(table_url: []const u8, ref_url: []const u8) bool {
    return refAllowedHost(http.urlHost(table_url), ref_url);
}

pub fn fetch(gpa: std.mem.Allocator, io: std.Io, d: Db, url: []const u8) !FetchResult {
    const page = try http.getPublic(gpa, io, url, url);
    defer gpa.free(page);
    var head_url: []u8 = undefined;
    // Some entries point straight at the header JSON.
    if (findMeta(page)) |m| head_url = try http.join(gpa, url, m) else head_url = try gpa.dupe(u8, url);
    defer gpa.free(head_url);
    if (!refAllowed(url, head_url)) return error.BadTable;
    const head_bytes = if (std.mem.eql(u8, head_url, url)) try gpa.dupe(u8, page) else try http.getPublic(gpa, io, head_url, url);
    defer gpa.free(head_bytes);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const head = try parseJson(arena.allocator(), head_bytes);
    if (head != .object) return error.BadTable;
    const data_url = try http.join(arena.allocator(), head_url, str(head.object.get("data_url")));
    if (!refAllowed(url, data_url)) return error.BadTable;
    const data_bytes = try http.getPublic(gpa, io, data_url, url);
    defer gpa.free(data_bytes);
    return store(gpa, d, url, head_bytes, data_bytes);
}

pub const CourseLimits = struct {
    /// Allowed random: 0 = off only, 1 = off or mirror, 2 = any.
    random: u8 = 2,
    no_speed: bool = false,
    no_good: bool = false,
    no_great: bool = false,
};

/// Constraint names follow beatoraja's CourseData.CourseDataConstraint.
pub fn parseConstraints(s: []const u8) CourseLimits {
    var l: CourseLimits = .{};
    var it = std.mem.tokenizeScalar(u8, s, ',');
    while (it.next()) |n| {
        if (std.mem.eql(u8, n, "grade")) l.random = 0;
        if (std.mem.eql(u8, n, "grade_mirror")) l.random = 1;
        if (std.mem.eql(u8, n, "grade_random")) l.random = 2;
        if (std.mem.eql(u8, n, "no_speed")) l.no_speed = true;
        if (std.mem.eql(u8, n, "no_good")) l.no_good = true;
        if (std.mem.eql(u8, n, "no_great")) l.no_great = true;
    }
    return l;
}

test "a table cannot point at the player's own network" {
    const table = "https://example.com/t.html";
    for ([_][]const u8{
        "http://localhost/x",         "http://a.localhost/x",       "http://127.0.0.1/x",
        "http://10.1.2.3/x",          "http://192.168.0.1/x",       "http://172.16.0.1/x",
        "http://169.254.169.254/x",   "http://0.0.0.0/x",           "http://[::1]/x",
        "http://[fe80::1]/x",         "http://[fd00::1]/x",         "http://2130706433/x",
        "http://0x7f.0.0.1/x",        "file:///etc/passwd",         "http://127.1/x",
        "http://0177.0.0.1/x",        "http://127.0.0.1./x",        "http://%31%32%37.0.0.1/x",
        "http://[0:0:0:0:0:0:0:1]/x", "http://100.64.0.1/x",        "http://224.0.0.1/x",
        "http://255.255.255.255/x",   "http://nas/x",               "http://nas.local/x",
        "http://router.home.arpa/x",  "http://[64:ff9b::7f00:1]/x",
    }) |ref| try std.testing.expect(!refAllowed(table, ref));
    try std.testing.expect(refAllowed(table, "https://example.com/data.json"));
    try std.testing.expect(refAllowed(table, "http://172.32.0.1/x"));
    try std.testing.expect(refAllowed(table, "http://100.128.0.1/x"));
    try std.testing.expect(refAllowed(table, "http://[64:ff9b::808:808]/x"));
    try std.testing.expect(refAllowed(table, "https://cafe.example/d.json"));
    try std.testing.expect(refAllowed("http://192.168.0.5/t.html", "http://192.168.0.5/d.json"));
}

test "plain HTTP is only for an IR on this machine or network" {
    try std.testing.expect(sendsInClear("http://ir.example.com"));
    try std.testing.expect(sendsInClear("HTTP://8.8.8.8:8730"));
    try std.testing.expect(!sendsInClear("https://ir.example.com"));
    try std.testing.expect(!sendsInClear("http://127.0.0.1:8730"));
    try std.testing.expect(!sendsInClear("http://192.168.0.5:8730"));
    try std.testing.expect(!sendsInClear("http://localhost:8730"));
}

test "meta tag and level order" {
    try std.testing.expectEqualStrings("head.json", findMeta("<html><META name=\"bmstable\" content=\"head.json\" /></html>").?);
    try std.testing.expectEqualStrings("h.json", findMeta("<meta content='h.json' name='bmstable'>").?);
    try std.testing.expect(findMeta("<meta charset=utf-8>") == null);
    const gpa = std.testing.allocator;
    const d = try Db.open(":memory:", gpa, false);
    defer d.close();
    try db_mod.initSchema(d);
    const head =
        \\{"name":"T","symbol":"t","data_url":"d.json","course":[[{"name":"C1","md5":["a","b"],"constraint":["grade","no_good"]}]]}
    ;
    const data =
        \\[{"md5":"m2","level":"10","title":"x","url":"https://example.org/x.zip"},{"md5":"m1","level":2,"title":"y","url":"http://192.168.0.1/y.zip"},{"md5":"m3","level":"?","title":"z"}]
    ;
    const r = try store(gpa, d, "https://example.com/t.html", head, data);
    try std.testing.expectEqual(@as(u32, 3), r.songs);
    try std.testing.expectEqual(@as(u32, 1), r.courses);
    const st = try d.prepare("SELECT md5, zip_url FROM table_song ORDER BY ord");
    defer st.deinit();
    // A download link into the player's own network is dropped.
    for ([_][2][]const u8{ .{ "m1", "" }, .{ "m2", "https://example.org/x.zip" }, .{ "m3", "" } }) |want| {
        try std.testing.expect(try st.step());
        try std.testing.expectEqualStrings(want[0], st.text(0));
        try std.testing.expectEqualStrings(want[1], st.text(1));
    }
    const lim = parseConstraints("grade,no_good,");
    try std.testing.expectEqual(@as(u8, 0), lim.random);
    try std.testing.expect(lim.no_good and !lim.no_great);
}

test "a table refresh keeps course scores on their courses" {
    const gpa = std.testing.allocator;
    const d = try Db.open(":memory:", gpa, false);
    defer d.close();
    try db_mod.initSchema(d);
    const head =
        \\{"name":"A","course":[{"name":"one","md5":["a"]},{"name":"two","md5":["b"]},{"name":"old","md5":["c"]}]}
    ;
    const reordered =
        \\{"name":"A","course":[{"name":"new","md5":["d"]},{"name":"two","md5":["e"]},{"name":"one","md5":["a"]}]}
    ;
    _ = try store(gpa, d, "A", head, "[]");
    _ = try store(gpa, d, "B", "{\"name\":\"B\",\"course\":[{\"name\":\"b1\",\"md5\":[\"x\"]}]}", "[]");
    try d.exec("INSERT INTO course_score(course_id,clear,ex) SELECT id,5,length(name) FROM course WHERE table_url='A'");
    _ = try store(gpa, d, "A", reordered, "[]");
    const q = try d.prepare("SELECT c.name,c.hashes,s.ex FROM course c LEFT JOIN course_score s ON s.course_id=c.id WHERE c.table_url='A' ORDER BY c.name");
    defer q.deinit();
    for ([_]struct { []const u8, []const u8, i64 }{ .{ "new", "m:d", 0 }, .{ "one", "m:a", 3 }, .{ "two", "m:e", 3 } }) |want| {
        try std.testing.expect(try q.step());
        try std.testing.expectEqualStrings(want[0], q.text(0));
        try std.testing.expectEqualStrings(want[1], q.text(1));
        try std.testing.expectEqual(want[2], q.int(2));
    }
    try std.testing.expect(!try q.step());
    const left = try d.prepare("SELECT COUNT(*) FROM course_score");
    defer left.deinit();
    try std.testing.expect(try left.step());
    try std.testing.expectEqual(@as(i64, 2), left.int(0));
}

test "a table added after one was removed does not inherit its course scores" {
    const gpa = std.testing.allocator;
    const d = try Db.open(":memory:", gpa, false);
    defer d.close();
    try db_mod.initSchema(d);
    _ = try store(gpa, d, "A", "{\"name\":\"A\",\"course\":[{\"name\":\"dan\",\"md5\":[\"a\"]}]}", "[]");
    try d.exec("INSERT INTO course_score(course_id,clear,ex) SELECT id,5,9 FROM course");
    // What removing table A in settings does.
    try d.exec("DELETE FROM course WHERE table_url='A'");
    _ = try store(gpa, d, "C", "{\"name\":\"C\",\"course\":[{\"name\":\"other\",\"md5\":[\"b\"]}]}", "[]");
    const q = try d.prepare("SELECT COUNT(*) FROM course c JOIN course_score s ON s.course_id=c.id");
    defer q.deinit();
    try std.testing.expect(try q.step());
    try std.testing.expectEqual(@as(i64, 0), q.int(0));
}

test "non-finite level names sort as text and empty courses are not counted" {
    const gpa = std.testing.allocator;
    const d = try Db.open(":memory:", gpa, false);
    defer d.close();
    try db_mod.initSchema(d);
    const head =
        \\{"name":"T","course":[{"name":"empty","md5":[]},{"name":"ok","md5":["a"]}]}
    ;
    const data =
        \\[{"md5":"a","level":"NaN"},{"md5":"b","level":"2"},{"md5":"c","level":"inf"},{"md5":"d","level":"1"}]
    ;
    const r = try store(gpa, d, "https://example.com/t.html", head, data);
    try std.testing.expectEqual(@as(u32, 4), r.songs);
    try std.testing.expectEqual(@as(u32, 1), r.courses);
    const st = try d.prepare("SELECT level FROM table_song ORDER BY ord");
    defer st.deinit();
    for ([_][]const u8{ "1", "2", "NaN", "inf" }) |want| {
        try std.testing.expect(try st.step());
        try std.testing.expectEqualStrings(want, st.text(0));
    }

    const mixed =
        \\[null, 42, {"md5":"m1","level":1.5,"title":"t","extra":{"nested":[1,2]},"url":123}]
    ;
    const r2 = try store(gpa, d, "https://example.com/t2.html", head, mixed);
    try std.testing.expectEqual(@as(u32, 1), r2.songs);
}
