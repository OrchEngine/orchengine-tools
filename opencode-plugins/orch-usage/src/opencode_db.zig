//! Read-only access to OpenCode's `opencode.db`. Owner: data-layer agent.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");

/// Every stored login (no refresh; an expired token is reported by the provider).
pub fn readCredentials(arena: Allocator, io: std.Io, db_path: []const u8) ![]types.Credential {
    _ = arena;
    _ = io;
    _ = db_path;
    return error.Unimplemented;
}

/// Assistant messages with `since_ms <= time < until_ms`, oldest first.
pub fn readMessages(arena: Allocator, io: std.Io, db_path: []const u8, since_ms: i64, until_ms: i64) ![]types.Message {
    _ = arena;
    _ = io;
    _ = db_path;
    _ = since_ms;
    _ = until_ms;
    return error.Unimplemented;
}
