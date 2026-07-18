const std = @import("std");
const Io = std.Io;
const epoch = std.time.epoch;
const history_store = @import("history_store.zig");
const tui = @import("tui.zig");

const weeks_shown = 13;
const default_hourly_days: u32 = 7;
const focused_hourly_days: u32 = 3;

pub fn run(gpa: std.mem.Allocator, io: Io, args: []const []const u8) !void {
    var table = false;
    var daily = false;
    var hourly = false;
    var days: ?u32 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--table")) {
            table = true;
        } else if (std.mem.eql(u8, a, "--daily")) {
            daily = true;
        } else if (std.mem.eql(u8, a, "--hourly")) {
            hourly = true;
        } else if (std.mem.eql(u8, a, "--days")) {
            i += 1;
            if (i >= args.len) {
                std.log.err("--days requires a positive integer", .{});
                std.process.exit(2);
            }
            const n = std.fmt.parseInt(u32, args[i], 10) catch {
                std.log.err("invalid --days '{s}' (expected positive integer)", .{args[i]});
                std.process.exit(2);
            };
            if (n == 0) {
                std.log.err("--days must be a positive integer", .{});
                std.process.exit(2);
            }
            days = n;
        } else {
            std.log.err("unknown history flag: {s}", .{a});
            std.process.exit(2);
        }
    }
    if (@as(u2, @intFromBool(table)) + @as(u2, @intFromBool(daily)) + @as(u2, @intFromBool(hourly)) > 1) {
        std.log.err("history flags --table, --daily, and --hourly are mutually exclusive", .{});
        std.process.exit(2);
    }
    if (days != null and !hourly) {
        std.log.err("--days is only valid with --hourly", .{});
        std.process.exit(2);
    }
    if (table) {
        try runTable(gpa, io);
    } else if (daily) {
        try runDaily(gpa, io);
    } else if (hourly) {
        try runHourly(gpa, io, days orelse focused_hourly_days, true);
    } else {
        try runHourly(gpa, io, default_hourly_days, false);
    }
}

fn runTable(gpa: std.mem.Allocator, io: Io) !void {
    const samples = try history_store.load(gpa, io);
    defer history_store.free(gpa, samples);

    var out_buf: [1024]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const w = &stdout.interface;

    try w.print("{s:<19} {s:<6} {s:>12} {s:>14} {s}\n", .{ "timestamp", "status", "latency_ms", "download_bps", "detail" });
    try w.print("{s:-<19} {s:-<6} {s:-<12} {s:-<14} {s:-<24}\n", .{ "", "", "", "", "" });
    for (samples) |s| {
        var local_buf: [32]u8 = undefined;
        const local_ts = try history_store.formatLocalIsoFromTs(&local_buf, io, gpa, s.ts);
        if (s.isOk()) {
            try w.print("{s:<19} {s:<6} {d:>12.1} {d:>14.0}\n", .{
                local_ts,
                "ok",
                s.latency_ms orelse 0,
                s.download_bps orelse 0,
            });
        } else {
            try w.print("{s:<19} {s:<6} {s:>12} {s:>14} {s} attempt={d}\n", .{
                local_ts,
                "FAIL",
                "-",
                "-",
                s.err orelse "unknown",
                s.attempt orelse 0,
            });
        }
    }
    if (samples.len == 0) try w.print("(no samples yet)\n", .{});
    try w.flush();
}

fn runHourly(gpa: std.mem.Allocator, io: Io, days_shown: u32, label_every_hour: bool) !void {
    const samples = try history_store.load(gpa, io);
    defer history_store.free(gpa, samples);

    const now_secs = Io.Clock.Timestamp.now(io, .real).raw.toSeconds();
    const today = (try history_store.localPartsFromUtcSecs(io, gpa, now_secs)).epochDay();
    const start_day: u47 = if (today + 1 >= days_shown) today + 1 - days_shown else 0;

    const cell_count: usize = days_shown * 24;
    var counts = try gpa.alloc(u32, cell_count);
    defer gpa.free(counts);
    @memset(counts, 0);
    var fails = try gpa.alloc(bool, cell_count);
    defer gpa.free(fails);
    @memset(fails, false);

    for (samples) |s| {
        const secs = history_store.parseIsoToSecs(s.ts) orelse continue;
        const local = try history_store.localPartsFromUtcSecs(io, gpa, @intCast(secs));
        const day = local.epochDay();
        if (day < start_day or day > today) continue;
        const idx: usize = @intCast((day - start_day) * 24 + local.hour);
        counts[idx] += 1;
        if (!s.isOk()) fails[idx] = true;
    }

    var out_buf: [4096]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const w = &stdout.interface;

    try w.print("netgraph activity (last {d} days, samples/hour, local time)\n\n", .{days_shown});

    try w.writeAll("    ");
    var day_i: u32 = 0;
    while (day_i < days_shown) : (day_i += 1) {
        const abs_day = start_day + day_i;
        const md = (epoch.EpochDay{ .day = abs_day }).calculateYearDay().calculateMonthDay();
        try w.print("{d:0>2} ", .{md.day_index + 1});
    }
    try w.writeAll("\n");

    var hour: u32 = 0;
    while (hour < 24) : (hour += 1) {
        if (label_every_hour or hour % 3 == 0) try w.print("{d:0>2}  ", .{hour}) else try w.writeAll("    ");
        var day: u32 = 0;
        while (day < days_shown) : (day += 1) {
            const idx: usize = day * 24 + hour;
            try w.print("{s}  ", .{tui.cellGlyph(counts[idx], fails[idx])});
        }
        try w.writeAll("\n");
    }
    try tui.printLegend(w);
    try w.flush();
}

fn runDaily(gpa: std.mem.Allocator, io: Io) !void {
    const samples = try history_store.load(gpa, io);
    defer history_store.free(gpa, samples);

    const now_secs = Io.Clock.Timestamp.now(io, .real).raw.toSeconds();
    const today = (try history_store.localPartsFromUtcSecs(io, gpa, now_secs)).epochDay();
    const days_total: u32 = weeks_shown * 7;
    const start_day: u47 = if (today + 1 >= days_total) today + 1 - days_total else 0;

    var counts: [weeks_shown * 7]u32 = .{0} ** (weeks_shown * 7);
    var fails: [weeks_shown * 7]bool = .{false} ** (weeks_shown * 7);
    for (samples) |s| {
        const secs = history_store.parseIsoToSecs(s.ts) orelse continue;
        const day = (try history_store.localPartsFromUtcSecs(io, gpa, @intCast(secs))).epochDay();
        if (day < start_day or day > today) continue;
        const idx: usize = @intCast(day - start_day);
        counts[idx] += 1;
        if (!s.isOk()) fails[idx] = true;
    }

    var out_buf: [2048]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const w = &stdout.interface;

    try w.print("netgraph activity (last {d} weeks, samples/day, local time)\n\n", .{weeks_shown});

    const labels = [_][]const u8{ "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" };
    const start_weekday = tui.weekdayMonday0(start_day);
    const pad: u32 = start_weekday;
    const cells = pad + days_total;
    const cols = (cells + 6) / 7;

    var grid: [7][weeks_shown + 1]u32 = undefined;
    var fail_grid: [7][weeks_shown + 1]bool = undefined;
    for (&grid) |*row| @memset(std.mem.asBytes(row), 0);
    for (&fail_grid) |*row| @memset(std.mem.asBytes(row), 0);

    var d: u32 = 0;
    while (d < days_total) : (d += 1) {
        const abs_day = start_day + d;
        const wd = tui.weekdayMonday0(abs_day);
        const week: usize = @intCast((pad + d) / 7);
        if (week < cols) {
            grid[wd][week] = counts[d];
            fail_grid[wd][week] = fails[d];
        }
    }

    try w.writeAll("    ");
    var week_i: usize = 0;
    while (week_i < cols) : (week_i += 1) {
        const day_offset: i64 = @as(i64, @intCast(week_i * 7)) - @as(i64, @intCast(pad));
        if (day_offset < 0) {
            try w.writeAll("  ");
            continue;
        }
        const abs = start_day + @as(u32, @intCast(day_offset));
        const md = (epoch.EpochDay{ .day = abs }).calculateYearDay().calculateMonthDay();
        if (md.day_index + 1 <= 7) {
            try w.print("{s:<2}", .{tui.monthAbbrev(md.month)});
        } else try w.writeAll("  ");
    }
    try w.writeAll("\n");

    var row: usize = 0;
    while (row < 7) : (row += 1) {
        if (row % 2 == 0) try w.print("{s:<4}", .{labels[row]}) else try w.writeAll("    ");
        var col: usize = 0;
        while (col < cols) : (col += 1) {
            try w.print("{s} ", .{tui.cellGlyph(grid[row][col], fail_grid[row][col])});
        }
        try w.writeAll("\n");
    }
    try tui.printLegend(w);
    try w.flush();
}
