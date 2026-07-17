const std = @import("std");
const Io = std.Io;
const epoch = std.time.epoch;

pub const path = "history.jsonl";

pub const Sample = struct {
    ts: []const u8,
    latency_ms: ?f64 = null,
    download_bps: ?f64 = null,
    err: ?[]const u8 = null,
    attempt: ?u8 = null,

    pub fn isOk(self: Sample) bool {
        return self.err == null;
    }
};

pub fn appendOk(io: Io, ts: []const u8, latency_ms: f64, download_bps: f64) !void {
    const file = try Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
    defer file.close(io);

    const end = try file.length(io);
    var file_buf: [256]u8 = undefined;
    var writer: Io.File.Writer = .init(file, io, &file_buf);
    try writer.seekTo(end);
    try writer.interface.print(
        "{{\"ts\":\"{s}\",\"latency_ms\":{d:.3},\"download_bps\":{d:.3}}}\n",
        .{ ts, latency_ms, download_bps },
    );
    try writer.interface.flush();
}

pub fn appendErr(io: Io, ts: []const u8, err_name: []const u8, attempt: u8) !void {
    const file = try Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
    defer file.close(io);

    const end = try file.length(io);
    var file_buf: [256]u8 = undefined;
    var writer: Io.File.Writer = .init(file, io, &file_buf);
    try writer.seekTo(end);
    try writer.interface.print(
        "{{\"ts\":\"{s}\",\"err\":\"{s}\",\"attempt\":{d}}}\n",
        .{ ts, err_name, attempt },
    );
    try writer.interface.flush();
}

pub fn load(gpa: std.mem.Allocator, io: Io) ![]Sample {
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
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
        for (list.items) |s| freeSample(gpa, s);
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
            .err = if (parsed.value.err) |e| try gpa.dupe(u8, e) else null,
            .attempt = parsed.value.attempt,
        });
    }
    return try list.toOwnedSlice(gpa);
}

fn freeSample(gpa: std.mem.Allocator, s: Sample) void {
    gpa.free(s.ts);
    if (s.err) |e| gpa.free(e);
}

pub fn free(gpa: std.mem.Allocator, samples: []Sample) void {
    for (samples) |s| freeSample(gpa, s);
    gpa.free(samples);
}

pub fn formatUtcIso(buf: []u8, unix_secs: i64) ![]const u8 {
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

pub fn parseIsoToSecs(ts: []const u8) ?u64 {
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
