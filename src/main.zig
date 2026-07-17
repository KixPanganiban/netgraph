const std = @import("std");
const Io = std.Io;
const http = std.http;
const epoch = std.time.epoch;

const history_path = "history.jsonl";
const probe_url = "https://www.google.com/";
const weeks_shown = 13;
const hourly_days_shown = 7;
const stats_days: i64 = 30;

const Sample = struct {
    ts: []const u8,
    latency_ms: f64,
    download_bps: f64,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const gpa = init.gpa;
    const io = init.io;

    const args = try init.minimal.args.toSlice(arena);
    if (args.len <= 1) {
        try cmdProbe(gpa, io);
        return;
    }

    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "history")) {
        var table = false;
        var daily = false;
        for (args[2..]) |a| {
            if (std.mem.eql(u8, a, "--table")) {
                table = true;
            } else if (std.mem.eql(u8, a, "--daily")) {
                daily = true;
            } else {
                std.log.err("unknown history flag: {s}", .{a});
                std.process.exit(2);
            }
        }
        if (table) try cmdHistoryTable(gpa, io) else if (daily) try cmdHistoryDaily(gpa, io) else try cmdHistoryHourly(gpa, io);
        return;
    }
    if (std.mem.eql(u8, cmd, "stats")) {
        try cmdStats(gpa, io);
        return;
    }

    std.log.err("usage: netgraph | netgraph history [--daily|--table] | netgraph stats", .{});
    std.process.exit(2);
}

fn cmdProbe(gpa: std.mem.Allocator, io: Io) !void {
    var client: http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    const uri = try std.Uri.parse(probe_url);

    const t0 = Io.Clock.Timestamp.now(io, .awake);
    var req = try client.request(.GET, uri, .{
        .redirect_behavior = @enumFromInt(5),
    });
    defer req.deinit();

    try req.sendBodiless();

    var redirect_buffer: [8 * 1024]u8 = undefined;
    var response = try req.receiveHead(&redirect_buffer);
    const t_head = Io.Clock.Timestamp.now(io, .awake);

    var discard_buf: [4096]u8 = undefined;
    var discarding: Io.Writer.Discarding = .init(&discard_buf);

    var transfer_buffer: [64]u8 = undefined;
    var decompress: http.Decompress = undefined;
    const decompress_buffer: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try gpa.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try gpa.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompressionMethod,
    };
    defer if (decompress_buffer.len != 0) gpa.free(decompress_buffer);

    const body_reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);
    _ = body_reader.streamRemaining(&discarding.writer) catch |err| switch (err) {
        error.ReadFailed => return response.bodyErr().?,
        else => |e| return e,
    };
    const t_end = Io.Clock.Timestamp.now(io, .awake);

    const latency_ns = t0.durationTo(t_head).raw.nanoseconds;
    const download_ns = t_head.durationTo(t_end).raw.nanoseconds;
    const bytes: f64 = @floatFromInt(discarding.fullCount());
    const latency_ms = @as(f64, @floatFromInt(latency_ns)) / @as(f64, @floatFromInt(std.time.ns_per_ms));
    const download_secs = @max(@as(f64, @floatFromInt(download_ns)) / @as(f64, @floatFromInt(std.time.ns_per_s)), 1e-9);
    const download_bps = bytes / download_secs;

    const wall = Io.Clock.Timestamp.now(io, .real);
    var ts_buf: [32]u8 = undefined;
    const ts = try formatUtcIso(&ts_buf, wall.raw.toSeconds());

    try appendSample(io, .{
        .ts = ts,
        .latency_ms = latency_ms,
        .download_bps = download_bps,
    });

    var speed_buf: [32]u8 = undefined;
    const speed = formatBps(&speed_buf, download_bps);

    var out_buf: [256]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), io, &out_buf);
    try stdout.interface.print(
        "{s}  latency={d:.1}ms  download={s}/s  bytes={d}  status={d}\n",
        .{ ts, latency_ms, speed, discarding.fullCount(), @intFromEnum(response.head.status) },
    );
    try stdout.interface.flush();
}

fn formatBps(buf: []u8, bps: f64) []const u8 {
    const units = [_][]const u8{ "B", "KB", "MB", "GB" };
    var value = bps;
    var unit: usize = 0;
    while (value >= 1000.0 and unit + 1 < units.len) : (unit += 1) value /= 1000.0;
    return std.fmt.bufPrint(buf, "{d:.2}{s}", .{ value, units[unit] }) catch "?";
}

fn appendSample(io: Io, sample: Sample) !void {
    const file = try Io.Dir.cwd().createFile(io, history_path, .{ .truncate = false });
    defer file.close(io);

    const end = try file.length(io);
    var file_buf: [256]u8 = undefined;
    var writer: Io.File.Writer = .init(file, io, &file_buf);
    try writer.seekTo(end);
    try writer.interface.print(
        "{{\"ts\":\"{s}\",\"latency_ms\":{d:.3},\"download_bps\":{d:.3}}}\n",
        .{ sample.ts, sample.latency_ms, sample.download_bps },
    );
    try writer.interface.flush();
}

fn formatUtcIso(buf: []u8, unix_secs: i64) ![]const u8 {
    const secs: u64 = @intCast(@max(unix_secs, 0));
    const es: epoch.EpochSeconds = .{ .secs = secs };
    const ed = es.getEpochDay();
    const yd = ed.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year,
        @intFromEnum(md.month),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    });
}

fn loadSamples(gpa: std.mem.Allocator, io: Io) ![]Sample {
    const file = Io.Dir.cwd().openFile(io, history_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => |e| return e,
    };
    defer file.close(io);

    var read_buf: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    var contents: std.ArrayList(u8) = .empty;
    defer contents.deinit(gpa);
    try reader.interface.appendRemaining(gpa, &contents, .unlimited);

    var list: std.ArrayList(Sample) = .empty;
    errdefer {
        for (list.items) |s| gpa.free(s.ts);
        list.deinit(gpa);
    }

    var it = std.mem.splitScalar(u8, contents.items, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(Sample, gpa, line, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        });
        defer parsed.deinit();
        try list.append(gpa, .{
            .ts = try gpa.dupe(u8, parsed.value.ts),
            .latency_ms = parsed.value.latency_ms,
            .download_bps = parsed.value.download_bps,
        });
    }
    return try list.toOwnedSlice(gpa);
}

fn freeSamples(gpa: std.mem.Allocator, samples: []Sample) void {
    for (samples) |s| gpa.free(s.ts);
    gpa.free(samples);
}

fn cmdHistoryTable(gpa: std.mem.Allocator, io: Io) !void {
    const samples = try loadSamples(gpa, io);
    defer freeSamples(gpa, samples);

    var out_buf: [1024]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const w = &stdout.interface;

    try w.print("{s:<22} {s:>12} {s:>14}\n", .{ "timestamp", "latency_ms", "download_bps" });
    try w.print("{s:-<22} {s:-<12} {s:-<14}\n", .{ "", "", "" });
    for (samples) |s| {
        try w.print("{s:<22} {d:>12.1} {d:>14.0}\n", .{ s.ts, s.latency_ms, s.download_bps });
    }
    if (samples.len == 0) try w.print("(no samples yet)\n", .{});
    try w.flush();
}

fn cmdHistoryHourly(gpa: std.mem.Allocator, io: Io) !void {
    const samples = try loadSamples(gpa, io);
    defer freeSamples(gpa, samples);

    const now_secs = Io.Clock.Timestamp.now(io, .real).raw.toSeconds();
    const today = (epoch.EpochSeconds{ .secs = @intCast(@max(now_secs, 0)) }).getEpochDay().day;
    const start_day: u47 = if (today + 1 >= hourly_days_shown) today + 1 - hourly_days_shown else 0;

    var counts: [hourly_days_shown * 24]u32 = .{0} ** (hourly_days_shown * 24);
    var max_count: u32 = 0;
    for (samples) |s| {
        const secs = parseIsoToSecs(s.ts) orelse continue;
        const es: epoch.EpochSeconds = .{ .secs = secs };
        const day = es.getEpochDay().day;
        if (day < start_day or day > today) continue;
        const hour: u32 = es.getDaySeconds().getHoursIntoDay();
        const idx: usize = @intCast((day - start_day) * 24 + hour);
        counts[idx] += 1;
        if (counts[idx] > max_count) max_count = counts[idx];
    }

    var out_buf: [4096]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const w = &stdout.interface;

    try w.print("netgraph activity (last {d} days, samples/hour)\n\n", .{hourly_days_shown});

    try w.writeAll("    ");
    var day_i: u32 = 0;
    while (day_i < hourly_days_shown) : (day_i += 1) {
        const abs_day = start_day + day_i;
        const md = (epoch.EpochDay{ .day = abs_day }).calculateYearDay().calculateMonthDay();
        try w.print("{d:0>2} ", .{md.day_index + 1});
    }
    try w.writeAll("\n");

    var hour: u32 = 0;
    while (hour < 24) : (hour += 1) {
        if (hour % 3 == 0) try w.print("{d:0>2}  ", .{hour}) else try w.writeAll("    ");
        var day: u32 = 0;
        while (day < hourly_days_shown) : (day += 1) {
            const idx: usize = day * 24 + hour;
            try w.print("{s}  ", .{levelGlyph(counts[idx], max_count)});
        }
        try w.writeAll("\n");
    }
    try w.print("\nless {s} {s} {s} {s} more\n", .{
        levelGlyph(0, 1),
        levelGlyph(1, 4),
        levelGlyph(2, 4),
        levelGlyph(4, 4),
    });
    try w.flush();
}

fn cmdHistoryDaily(gpa: std.mem.Allocator, io: Io) !void {
    const samples = try loadSamples(gpa, io);
    defer freeSamples(gpa, samples);

    const now_secs = Io.Clock.Timestamp.now(io, .real).raw.toSeconds();
    const today = (epoch.EpochSeconds{ .secs = @intCast(@max(now_secs, 0)) }).getEpochDay().day;
    const days_total: u32 = weeks_shown * 7;
    const start_day: u47 = if (today + 1 >= days_total) today + 1 - days_total else 0;

    var counts: [weeks_shown * 7]u32 = .{0} ** (weeks_shown * 7);
    var max_count: u32 = 0;
    for (samples) |s| {
        const secs = parseIsoToSecs(s.ts) orelse continue;
        const day = (epoch.EpochSeconds{ .secs = secs }).getEpochDay().day;
        if (day < start_day or day > today) continue;
        const idx: usize = @intCast(day - start_day);
        counts[idx] += 1;
        if (counts[idx] > max_count) max_count = counts[idx];
    }

    var out_buf: [2048]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const w = &stdout.interface;

    try w.print("netgraph activity (last {d} weeks, samples/day)\n\n", .{weeks_shown});

    const labels = [_][]const u8{ "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" };
    const start_weekday = weekdayMonday0(start_day);
    const pad: u32 = start_weekday;
    const cells = pad + days_total;
    const cols = (cells + 6) / 7;

    var grid: [7][weeks_shown + 1]u32 = undefined;
    for (&grid) |*row| @memset(std.mem.asBytes(row), 0);

    var d: u32 = 0;
    while (d < days_total) : (d += 1) {
        const abs_day = start_day + d;
        const wd = weekdayMonday0(abs_day);
        const week: usize = @intCast((pad + d) / 7);
        if (week < cols) grid[wd][week] = counts[d];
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
            try w.print("{s:<2}", .{monthAbbrev(md.month)});
        } else try w.writeAll("  ");
    }
    try w.writeAll("\n");

    var row: usize = 0;
    while (row < 7) : (row += 1) {
        if (row % 2 == 0) try w.print("{s:<4}", .{labels[row]}) else try w.writeAll("    ");
        var col: usize = 0;
        while (col < cols) : (col += 1) {
            try w.print("{s} ", .{levelGlyph(grid[row][col], max_count)});
        }
        try w.writeAll("\n");
    }
    try w.print("\nless {s} {s} {s} {s} more\n", .{
        levelGlyph(0, 1),
        levelGlyph(1, 4),
        levelGlyph(2, 4),
        levelGlyph(4, 4),
    });
    try w.flush();
}

fn weekdayMonday0(epoch_day: u47) u3 {
    // 1970-01-01 was Thursday. Monday=0 => Thu=3.
    return @intCast(@mod(@as(i64, @intCast(epoch_day)) + 3, 7));
}

fn monthAbbrev(m: epoch.Month) []const u8 {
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

fn levelGlyph(count: u32, max_count: u32) []const u8 {
    if (count == 0) return "·";
    if (max_count == 0) return "·";
    const pct = @as(f64, @floatFromInt(count)) / @as(f64, @floatFromInt(max_count));
    if (pct <= 0.25) return "░";
    if (pct <= 0.50) return "▒";
    if (pct <= 0.75) return "▓";
    return "█";
}

fn parseIsoToSecs(ts: []const u8) ?u64 {
    if (ts.len < 20) return null;
    const year = std.fmt.parseInt(u16, ts[0..4], 10) catch return null;
    const month = std.fmt.parseInt(u4, ts[5..7], 10) catch return null;
    const day = std.fmt.parseInt(u8, ts[8..10], 10) catch return null;
    const hour = std.fmt.parseInt(u8, ts[11..13], 10) catch return null;
    const minute = std.fmt.parseInt(u8, ts[14..16], 10) catch return null;
    const second = std.fmt.parseInt(u8, ts[17..19], 10) catch return null;
    if (month < 1 or month > 12 or day < 1) return null;

    var y: u16 = epoch.epoch_year;
    var days: u64 = 0;
    while (y < year) : (y += 1) days += epoch.getDaysInYear(y);
    var mi: u4 = 1;
    while (mi < month) : (mi += 1) {
        days += epoch.getDaysInMonth(year, @enumFromInt(mi));
    }
    days += day - 1;
    return days * epoch.secs_per_day + @as(u64, hour) * 3600 + @as(u64, minute) * 60 + second;
}

fn cmdStats(gpa: std.mem.Allocator, io: Io) !void {
    const samples = try loadSamples(gpa, io);
    defer freeSamples(gpa, samples);

    const now_secs = Io.Clock.Timestamp.now(io, .real).raw.toSeconds();
    const cutoff = now_secs - stats_days * std.time.s_per_day;

    var lat: std.ArrayList(f64) = .empty;
    defer lat.deinit(gpa);
    var spd: std.ArrayList(f64) = .empty;
    defer spd.deinit(gpa);

    for (samples) |s| {
        const secs = parseIsoToSecs(s.ts) orelse continue;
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

    try printMetric(w, "latency_ms", lat.items);
    try w.writeAll("\n");
    try printMetric(w, "download_bps", spd.items);
    try w.flush();
}

fn printMetric(w: *Io.Writer, name: []const u8, values: []f64) !void {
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
