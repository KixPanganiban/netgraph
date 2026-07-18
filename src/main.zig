const std = @import("std");
const probe = @import("probe.zig");
const history = @import("history.zig");
const stats = @import("stats.zig");

const usage = "usage: netgraph [--auto --freq <Ns|Nm|Nh>] | netgraph history [--hourly [--days N]|--daily|--table] | netgraph stats";

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const gpa = init.gpa;
    const io = init.io;

    const args = try init.minimal.args.toSlice(arena);
    if (args.len <= 1) {
        try probe.run(gpa, io);
        return;
    }

    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "history")) {
        try history.run(gpa, io, args[2..]);
        return;
    }
    if (std.mem.eql(u8, cmd, "stats")) {
        try stats.run(gpa, io);
        return;
    }

    var auto = false;
    var freq: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--auto")) {
            auto = true;
        } else if (std.mem.eql(u8, a, "--freq")) {
            i += 1;
            if (i >= args.len) {
                std.log.err("--freq requires a value (e.g. 15m)", .{});
                std.process.exit(2);
            }
            freq = args[i];
        } else {
            std.log.err("unknown argument: {s}\n{s}", .{ a, usage });
            std.process.exit(2);
        }
    }

    if (!auto or freq == null) {
        std.log.err("{s}", .{usage});
        std.process.exit(2);
    }

    const interval_secs = probe.parseFreq(freq.?) catch {
        std.log.err("invalid --freq '{s}' (expected e.g. 30s, 15m, 1h)", .{freq.?});
        std.process.exit(2);
    };

    try probe.runAuto(gpa, io, interval_secs, freq.?);
}
