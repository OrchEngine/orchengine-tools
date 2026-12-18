//! The sampled quota history (orch-usage's own SQLite database).
//! Owner: data-layer agent.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");

/// One reading per row that has a percent.
pub fn readingsFromSnapshot(arena: Allocator, snapshot: types.Snapshot) ![]types.Reading {
    _ = arena;
    _ = snapshot;
    return error.Unimplemented;
}

/// Append readings, skipping a reading equal to the row's latest stored one.
pub fn record(arena: Allocator, io: std.Io, db_path: []const u8, readings: []const types.Reading) !void {
    _ = arena;
    _ = io;
    _ = db_path;
    _ = readings;
    return error.Unimplemented;
}

/// Readings with `t_ms >= since_ms`, ordered by row then time.
pub fn load(arena: Allocator, io: std.Io, db_path: []const u8, since_ms: i64) ![]types.Reading {
    _ = arena;
    _ = io;
    _ = db_path;
    _ = since_ms;
    return error.Unimplemented;
}
