const std = @import("std");
const Io = std.Io;
const epoch = std.time.epoch;

pub fn formatBps(buf: []u8, bps: f64) []const u8 {
    const units = [_][]const u8{ "B", "KB", "MB", "GB" };
    var value = bps;
    var unit: usize = 0;
    while (value >= 1000.0 and unit + 1 < units.len) : (unit += 1) value /= 1000.0;
    return std.fmt.bufPrint(buf, "{d:.2}{s}", .{ value, units[unit] }) catch "?";
}

pub fn levelGlyph(count: u32, max_count: u32) []const u8 {
    if (count == 0) return "·";
    if (max_count == 0) return "·";
    const pct = @as(f64, @floatFromInt(count)) / @as(f64, @floatFromInt(max_count));
    if (pct <= 0.25) return "░";
    if (pct <= 0.50) return "▒";
    if (pct <= 0.75) return "▓";
    return "█";
}

pub fn weekdayMonday0(epoch_day: u47) u3 {
    // 1970-01-01 was Thursday. Monday=0 => Thu=3.
    return @intCast(@mod(@as(i64, @intCast(epoch_day)) + 3, 7));
}

pub fn monthAbbrev(m: epoch.Month) []const u8 {
    return switch (m) {
        .jan => "Ja",
        .feb => "Fe",
        .mar => "Ma",
        .apr => "Ap",
        .may => "My",
        .jun => "Jn",
        .jul => "Jl",
        .aug => "Au",
        .sep => "Se",
        .oct => "Oc",
        .nov => "No",
        .dec => "De",
    };
}

pub fn printLegend(w: *Io.Writer) !void {
    try w.print("\nless {s} {s} {s} {s} more\n", .{
        levelGlyph(0, 1),
        levelGlyph(1, 4),
        levelGlyph(2, 4),
        levelGlyph(4, 4),
    });
}

pub fn printMetric(w: *Io.Writer, name: []const u8, values: []f64) !void {
    std.mem.sort(f64, values, {}, std.sort.asc(f64));
    const mean = average(values);
    const median = percentile(values, 0.50);
    const max_v = values[values.len - 1];
    const p90 = percentile(values, 0.90);
    const p95 = percentile(values, 0.95);
    try w.print("{s}:\n", .{name});
    try w.print("  mean   {d:.3}\n", .{mean});
    try w.print("  median {d:.3}\n", .{median});
    try w.print("  max    {d:.3}\n", .{max_v});
    try w.print("  p90    {d:.3}\n", .{p90});
    try w.print("  p95    {d:.3}\n", .{p95});
}

fn average(values: []const f64) f64 {
    var sum: f64 = 0;
    for (values) |v| sum += v;
    return sum / @as(f64, @floatFromInt(values.len));
}

fn percentile(sorted: []const f64, p: f64) f64 {
    if (sorted.len == 1) return sorted[0];
    const idx = @as(f64, @floatFromInt(sorted.len - 1)) * p;
    const lo: usize = @intFromFloat(@floor(idx));
    const hi: usize = @intFromFloat(@ceil(idx));
    if (lo == hi) return sorted[lo];
    const t = idx - @as(f64, @floatFromInt(lo));
    return sorted[lo] * (1.0 - t) + sorted[hi] * t;
}
