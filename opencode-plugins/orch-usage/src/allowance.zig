//! Per-model subscription multipliers from quota history. Owner: allowance agent.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");

pub fn estimate(arena: Allocator, readings: []const types.Reading, messages: []const types.Message, now_ms: i64, only: ?[]const u8) !types.AllowanceReport {
    _ = arena;
    _ = readings;
    _ = messages;
    _ = only;
    return .{ .generated_at_ms = now_ms, .pools = &.{} };
}
