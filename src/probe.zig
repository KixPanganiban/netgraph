const std = @import("std");
const Io = std.Io;
const http = std.http;
const history_store = @import("history_store.zig");
const tui = @import("tui.zig");

const probe_url = "https://www.google.com/";

pub fn run(gpa: std.mem.Allocator, io: Io) !void {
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
    const ts = try history_store.formatUtcIso(&ts_buf, wall.raw.toSeconds());

    try history_store.append(io, .{
        .ts = ts,
        .latency_ms = latency_ms,
        .download_bps = download_bps,
    });

    var speed_buf: [32]u8 = undefined;
    const speed = tui.formatBps(&speed_buf, download_bps);

    var out_buf: [256]u8 = undefined;
    var stdout: Io.File.Writer = .init(.stdout(), io, &out_buf);
    try stdout.interface.print(
        "{s}  latency={d:.1}ms  download={s}/s  bytes={d}  status={d}\n",
        .{ ts, latency_ms, speed, discarding.fullCount(), @intFromEnum(response.head.status) },
    );
    try stdout.interface.flush();
}
