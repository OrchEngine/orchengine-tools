//! Quota checks for each provider. Owner: providers agent.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");

/// Check every provider that has a usable credential (or only `only`).
/// A failing provider becomes `ok = false` with `error_text`; it never fails the call.
pub fn fetchAll(arena: Allocator, io: std.Io, creds: []const types.Credential, now_ms: i64, only: ?[]const u8) !types.Snapshot {
    _ = arena;
    _ = io;
    _ = creds;
    _ = only;
    return .{ .generated_at_ms = now_ms, .providers = &.{} };
}
