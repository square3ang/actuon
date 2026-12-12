//! Hashes the raw file bytes, as beatoraja does, so chart identities match.
const std = @import("std");
const Chart = @import("../core/types.zig").Chart;

pub fn fillSha256(chart: *Chart, data: []const u8) void {
    var sha: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &sha, .{});
    chart.sha256 = std.fmt.bytesToHex(sha, .lower);
}

pub fn fill(chart: *Chart, data: []const u8) void {
    var md5: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(data, &md5, .{});
    chart.md5 = std.fmt.bytesToHex(md5, .lower);
    fillSha256(chart, data);
}
