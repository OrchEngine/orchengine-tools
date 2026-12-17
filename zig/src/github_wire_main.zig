//! Maintainer CLI: github-wire [--check] --commit <sha> <upstream.json> <wire_gen.zig>
//! Writes only after full success; --check compares without writing.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const wire = @import("github_wire.zig");

pub fn main(init: std.process.Init) !void {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    _ = args.next();
    var check = false;
    var commit: ?[]const u8 = null;
    var positionals = std.ArrayList([]const u8).empty;
    while (args.next()) |arg| {
        if (mem.eql(u8, arg, "--check")) {
            check = true;
        } else if (mem.eql(u8, arg, "--commit")) {
            commit = args.next() orelse return usage();
        } else {
            try positionals.append(allocator, arg);
        }
    }
    if (commit == null or positionals.items.len != 2) return usage();
    try run(allocator, init, check, commit.?, positionals.items[0], positionals.items[1]);
}

fn usage() error{InvalidArgument} {
    std.log.err("usage: github-wire [--check] --commit <sha> <upstream.json> <wire_gen.zig>", .{});
    return error.InvalidArgument;
}

fn run(allocator: Allocator, init: std.process.Init, check: bool, commit: []const u8, upstream_path: []const u8, output_path: []const u8) !void {
    const upstream = try std.Io.Dir.cwd().readFileAlloc(init.io, upstream_path, allocator, .limited(64 << 20));
    var unsupported_path: []const u8 = "";
    const text = wire.generateFromUpstream(allocator, upstream, commit, &unsupported_path) catch |err| {
        std.log.err("generation failed: {t} at {s}", .{ err, unsupported_path });
        std.process.exit(1);
    };
    if (!check) {
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = output_path, .data = text });
        std.log.info("wrote generated wire types to {s}", .{output_path});
        return;
    }
    const committed = try std.Io.Dir.cwd().readFileAlloc(init.io, output_path, allocator, .limited(1 << 20));
    if (!mem.eql(u8, committed, text)) {
        std.log.err("generated wire types drift from the upstream description; regenerate {s}", .{output_path});
        std.process.exit(1);
    }
    std.log.info("generated wire types in {s} are current", .{output_path});
}
