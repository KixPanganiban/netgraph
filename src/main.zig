const std = @import("std");
const probe = @import("probe.zig");
const history = @import("history.zig");
const stats = @import("stats.zig");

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

    std.log.err("usage: netgraph | netgraph history [--daily|--table] | netgraph stats", .{});
    std.process.exit(2);
}
