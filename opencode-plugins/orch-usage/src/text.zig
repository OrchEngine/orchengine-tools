//! Plain-text rendering for terminals. `snapshot`: providers agent;
//! `allowance`: allowance agent.
const std = @import("std");
const types = @import("types.zig");

pub fn snapshot(out: *std.Io.Writer, value: types.Snapshot) !void {
    for (value.providers) |provider| {
        try out.print("{s}\n", .{provider.name});
        if (provider.error_text) |reason| try out.print("  error: {s}\n", .{reason});
        for (provider.rows) |row| {
            try out.print("  {s:<10} {s:<16} {s}\n", .{ row.label, row.value_text, row.detail_text });
        }
    }
}

pub fn allowance(out: *std.Io.Writer, value: types.AllowanceReport) !void {
    for (value.pools) |pool| {
        try out.print("{s}\n", .{pool.label});
        for (pool.models) |model| try out.print("  {s:<32} {s}\n", .{ model.model_id, model.value_text });
    }
}
