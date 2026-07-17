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

pub const LocalParts = struct {
    year: u16,
    month: u4,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,

    pub fn epochDay(self: LocalParts) u47 {
        return epochDayFromYmd(self.year, self.month, self.day);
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
    return formatEpochIso(buf, unix_secs, true);
}

pub fn localPartsFromUtcSecs(io: Io, gpa: std.mem.Allocator, utc_secs: i64) !LocalParts {
    const offset = try tzOffsetSecs(io, gpa, utc_secs);
    return partsFromEpochSecs(utc_secs + offset);
}

pub fn formatLocalIso(buf: []u8, io: Io, gpa: std.mem.Allocator, utc_secs: i64) ![]const u8 {
    const p = try localPartsFromUtcSecs(io, gpa, utc_secs);
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}", .{
        p.year,
        p.month,
        p.day,
        p.hour,
        p.minute,
        p.second,
    });
}

pub fn formatLocalIsoFromTs(buf: []u8, io: Io, gpa: std.mem.Allocator, ts: []const u8) ![]const u8 {
    const secs = parseIsoToSecs(ts) orelse return ts;
    return formatLocalIso(buf, io, gpa, @intCast(secs));
}

fn formatEpochIso(buf: []u8, unix_secs: i64, with_z: bool) ![]const u8 {
    const p = partsFromEpochSecs(unix_secs);
    if (with_z) {
        return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
            p.year,
            p.month,
            p.day,
            p.hour,
            p.minute,
            p.second,
        });
    }
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}", .{
        p.year,
        p.month,
        p.day,
        p.hour,
        p.minute,
        p.second,
    });
}

fn partsFromEpochSecs(unix_secs: i64) LocalParts {
    const secs: u64 = @intCast(@max(unix_secs, 0));
    const es: epoch.EpochSeconds = .{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return .{
        .year = yd.year,
        .month = @intFromEnum(md.month),
        .day = md.day_index + 1,
        .hour = ds.getHoursIntoDay(),
        .minute = ds.getMinutesIntoHour(),
        .second = ds.getSecondsIntoMinute(),
    };
}

fn epochDayFromYmd(year: u16, month: u4, day: u8) u47 {
    var y: u16 = epoch.epoch_year;
    var days: u64 = 0;
    while (y < year) : (y += 1) days += epoch.getDaysInYear(y);
    var mi: u4 = 1;
    while (mi < month) : (mi += 1) {
        days += epoch.getDaysInMonth(year, @enumFromInt(mi));
    }
    days += day - 1;
    return @intCast(days);
}

/// Offset east of UTC in seconds, from `/etc/localtime` POSIX TZ footer (TZif v2+).
fn tzOffsetSecs(io: Io, gpa: std.mem.Allocator, utc_secs: i64) !i64 {
    _ = utc_secs;
    const file = Io.Dir.openFileAbsolute(io, "/etc/localtime", .{}) catch return 0;
    defer file.close(io);

    var read_buf: [1024]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    var contents: std.ArrayList(u8) = .empty;
    defer contents.deinit(gpa);
    try reader.interface.appendRemaining(gpa, &contents, .unlimited);

    var end: usize = contents.items.len;
    while (end > 0 and (contents.items[end - 1] == 0 or contents.items[end - 1] == '\n')) : (end -= 1) {}
    var line_start = end;
    while (line_start > 0 and contents.items[line_start - 1] != '\n') : (line_start -= 1) {}
    if (end > line_start) {
        return parsePosixTzOffset(contents.items[line_start..end]) catch 0;
    }
    return 0;
}

fn parsePosixTzOffset(tz: []const u8) !i64 {
    // stdoffset[dst...] — we only need stdoffset, e.g. "PST-8" => UTC+8.
    if (tz.len == 0) return error.InvalidTz;
    var i: usize = 0;
    while (i < tz.len and ((tz[i] >= 'A' and tz[i] <= 'Z') or (tz[i] >= 'a' and tz[i] <= 'z'))) : (i += 1) {}
    if (i == 0 or i >= tz.len) return error.InvalidTz;

    var sign: i64 = 1;
    if (tz[i] == '-') {
        // POSIX: negative offset means east of Greenwich (local = UTC + hours).
        sign = -1;
        i += 1;
    } else if (tz[i] == '+') {
        i += 1;
    }
    if (i >= tz.len or tz[i] < '0' or tz[i] > '9') return error.InvalidTz;

    var hours: i64 = 0;
    while (i < tz.len and tz[i] >= '0' and tz[i] <= '9') : (i += 1) {
        hours = hours * 10 + (tz[i] - '0');
    }
    var minutes: i64 = 0;
    var seconds: i64 = 0;
    if (i < tz.len and tz[i] == ':') {
        i += 1;
        while (i < tz.len and tz[i] >= '0' and tz[i] <= '9') : (i += 1) {
            minutes = minutes * 10 + (tz[i] - '0');
        }
        if (i < tz.len and tz[i] == ':') {
            i += 1;
            while (i < tz.len and tz[i] >= '0' and tz[i] <= '9') : (i += 1) {
                seconds = seconds * 10 + (tz[i] - '0');
            }
        }
    }
    // POSIX offset is added to *local* to get UTC, so local = utc - posix_offset.
    // We want seconds east of UTC for local = utc + east.
    const posix = sign * (hours * 3600 + minutes * 60 + seconds);
    return -posix;
}

pub fn parseIsoToSecs(ts: []const u8) ?u64 {
    if (ts.len < 19) return null;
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
