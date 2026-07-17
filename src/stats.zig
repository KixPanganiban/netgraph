const std = @import("std");
const Io = std.Io;
const history_store = @import("history_store.zig");
const tui = @import("tui.zig");

const stats_days: i64 = 30;

pub fn run(gpa: std.mem.Allocator, io: Io) !void {
    const samples = try history_store.load(gpa, io);
    defer history_store.free(gpa, samples);

    const now_secs = Io.Clock.Timestamp.now(io, .real).raw.toSeconds();
    const cutoff = now_secs - stats_days * std.time.s_per_day;

    var lat: std.ArrayList(f64) = .empty;
    defer lat.deinit(gpa);
    var spd: std.ArrayList(f64) = .empty;
    defer spd.deinit(gpa);

    for (samples) |s| {
        const secs = history_store.parseIsoToSecs(s.ts) orelse continue;
        if (@as(i64, @intCast(secs)) < cutoff) continue;
        try lat.append(gpa, s.latency_ms);
        try spd.append(gpa, s.download_bps);
    }

    var out_buf: [1024]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const w = &stdout.interface;

    try w.print("stats (last {d} days, n={d})\n\n", .{ stats_days, lat.items.len });
    if (lat.items.len == 0) {
        try w.print("no samples in window\n", .{});
        try w.flush();
        return;
    }

    try tui.printMetric(w, "latency_ms", lat.items);
    try w.writeAll("\n");
    try tui.printMetric(w, "download_bps", spd.items);
    try w.flush();
}
