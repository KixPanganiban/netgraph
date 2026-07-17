const std = @import("std");
const Io = std.Io;
const http = std.http;
const history_store = @import("history_store.zig");
const tui = @import("tui.zig");

const probe_url = "https://www.google.com/";
const max_attempts: u8 = 3;
const backoff_base_ms: u64 = 500;

const ProbeOk = struct {
    latency_ms: f64,
    download_bps: f64,
    bytes: u64,
    status: u16,
};

pub fn run(gpa: std.mem.Allocator, io: Io) !void {
    var client: http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    const uri = try std.Uri.parse(probe_url);
    runCycle(gpa, io, &client, uri) catch {
        std.process.exit(1);
    };
}

pub fn runAuto(gpa: std.mem.Allocator, io: Io, interval_secs: u64, freq: []const u8) !void {
    var out_buf: [128]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), io, &out_buf);
    try stdout.interface.print("Running every {s}. Ctrl + C to stop.\n", .{freq});
    try stdout.interface.flush();

    var client: http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    const uri = try std.Uri.parse(probe_url);

    while (true) {
        runCycle(gpa, io, &client, uri) catch {};
        Io.sleep(io, .fromSeconds(@intCast(interval_secs)), .awake) catch |err| switch (err) {
            error.Canceled => return,
        };
    }
}

pub fn parseFreq(s: []const u8) !u64 {
    if (s.len < 2) return error.InvalidFreq;
    const unit = s[s.len - 1];
    const num = std.fmt.parseInt(u64, s[0 .. s.len - 1], 10) catch return error.InvalidFreq;
    if (num == 0) return error.InvalidFreq;
    return switch (unit) {
        's' => num,
        'm' => num * 60,
        'h' => num * 60 * 60,
        else => error.InvalidFreq,
    };
}

fn runCycle(gpa: std.mem.Allocator, io: Io, client: *http.Client, uri: std.Uri) !void {
    var seed_buf: [8]u8 = undefined;
    Io.random(io, &seed_buf);
    var prng = std.Random.DefaultPrng.init(std.mem.readInt(u64, &seed_buf, .little));
    const rng = prng.random();

    var attempt: u8 = 1;
    while (attempt <= max_attempts) : (attempt += 1) {
        const result = attemptOnce(gpa, io, client, uri) catch |err| {
            const wall = Io.Clock.Timestamp.now(io, .real);
            const utc_secs = wall.raw.toSeconds();
            var utc_buf: [32]u8 = undefined;
            const utc_ts = try history_store.formatUtcIso(&utc_buf, utc_secs);
            var local_buf: [32]u8 = undefined;
            const local_ts = try history_store.formatLocalIso(&local_buf, io, gpa, utc_secs);
            const err_name = @errorName(err);

            try history_store.appendErr(io, utc_ts, err_name, attempt);
            try printFail(io, local_ts, attempt, err_name);

            if (attempt == max_attempts) {
                std.log.err("probe failed after {d} attempts: {s}", .{ max_attempts, err_name });
                return error.ProbeFailed;
            }

            const delay_ms = jitteredBackoffMs(attempt, rng);
            try printRetry(io, delay_ms);
            try Io.sleep(io, .fromMilliseconds(@intCast(delay_ms)), .awake);
            continue;
        };

        const wall = Io.Clock.Timestamp.now(io, .real);
        const utc_secs = wall.raw.toSeconds();
        var utc_buf: [32]u8 = undefined;
        const utc_ts = try history_store.formatUtcIso(&utc_buf, utc_secs);
        var local_buf: [32]u8 = undefined;
        const local_ts = try history_store.formatLocalIso(&local_buf, io, gpa, utc_secs);

        try history_store.appendOk(io, utc_ts, result.latency_ms, result.download_bps);
        try printOk(io, local_ts, result);
        return;
    }
}

fn jitteredBackoffMs(failed_attempt: u8, rng: std.Random) u64 {
    // Full jitter: uniform in [0, base * 2^(attempt-1)].
    const shift: u6 = @intCast(failed_attempt - 1);
    const cap = backoff_base_ms << shift;
    return rng.intRangeAtMost(u64, 0, cap);
}

fn attemptOnce(gpa: std.mem.Allocator, io: Io, client: *http.Client, uri: std.Uri) !ProbeOk {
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

    return .{
        .latency_ms = latency_ms,
        .download_bps = download_bps,
        .bytes = discarding.fullCount(),
        .status = @intFromEnum(response.head.status),
    };
}

fn printOk(io: Io, ts: []const u8, result: ProbeOk) !void {
    var speed_buf: [32]u8 = undefined;
    const speed = tui.formatBps(&speed_buf, result.download_bps);

    var out_buf: [256]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), io, &out_buf);
    try stdout.interface.print(
        "{s}  ok  latency={d:.1}ms  download={s}/s  bytes={d}  status={d}\n",
        .{ ts, result.latency_ms, speed, result.bytes, result.status },
    );
    try stdout.interface.flush();
}

fn printFail(io: Io, ts: []const u8, attempt: u8, err_name: []const u8) !void {
    var out_buf: [256]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), io, &out_buf);
    try stdout.interface.print(
        "{s}  FAIL  attempt={d}/{d}  error={s}\n",
        .{ ts, attempt, max_attempts, err_name },
    );
    try stdout.interface.flush();
}

fn printRetry(io: Io, delay_ms: u64) !void {
    var out_buf: [128]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), io, &out_buf);
    try stdout.interface.print("retrying in {d}ms\n", .{delay_ms});
    try stdout.interface.flush();
}
