//! The guest script's `XSPROF key=value` marker channel.
//!
//! The lab guest command prints one line per fact the host must trust (the
//! kernel, perf_event_paranoid, sysctl values, bpftrace status). The host
//! parses them from `smolvm machine exec` stdout; a missing marker is a
//! refusal, never a default. `XSPROF-OK` is the single success sentinel.

const std = @import("std");

pub const Markers = struct {
    map: std.StringHashMap([]const u8),

    pub fn parse(allocator: std.mem.Allocator, stdout: []const u8) !Markers {
        var markers = Markers{ .map = std.StringHashMap([]const u8).init(allocator) };
        var lines = std.mem.splitScalar(u8, stdout, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trimEnd(u8, line, "\r");
            if (std.mem.eql(u8, trimmed, "XSPROF-OK")) {
                try markers.map.put("ok", "true");
                continue;
            }
            if (!std.mem.startsWith(u8, trimmed, "XSPROF ")) continue;
            const body = trimmed["XSPROF ".len..];
            if (std.mem.eql(u8, body, "OK")) {
                try markers.map.put("ok", "true");
                continue;
            }
            const at = std.mem.indexOfScalar(u8, body, '=') orelse continue;
            try markers.map.put(body[0..at], body[at + 1 ..]);
        }
        return markers;
    }

    pub fn get(self: *const Markers, key: []const u8) ?[]const u8 {
        return self.map.get(key);
    }

    pub fn deinit(self: *Markers) void {
        self.map.deinit();
    }
};

test "marker parser accepts the XSPROF-OK sentinel and keyed values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var markers = try Markers.parse(allocator, "XSPROF kernel=6.18.60\nXSPROF bpf0_sha=abc\nXSPROF-OK\n");
    defer markers.deinit();
    try std.testing.expectEqualStrings("6.18.60", markers.get("kernel").?);
    try std.testing.expectEqualStrings("abc", markers.get("bpf0_sha").?);
    try std.testing.expect(markers.get("ok") != null);
    try std.testing.expect(markers.get("missing") == null);
}
