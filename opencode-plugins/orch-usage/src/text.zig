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
    if (value.pools.len == 0) try out.writeAll("No subscription pools observed yet.\n");
    for (value.pools) |pool| {
        try out.print("{s}", .{pool.label});
        if (pool.plan_usd_month) |usd| try out.print("  (plan ${d:.0}/month)", .{usd});
        try out.writeByte('\n');
        for (pool.models) |model| try allowanceModel(out, model);
        if (pool.unattributed_share > 0.005) {
            try out.print("  unattributed burn: {d:.0}%\n", .{pool.unattributed_share * 100});
        }
        if (pool.note.len > 0) try out.print("  note: {s}\n", .{pool.note});
    }
}

fn allowanceModel(out: *std.Io.Writer, model: types.ModelMultiplier) !void {
    try out.print("  {s:<32} {s}", .{ model.model_id, model.value_text });
    if (model.relative) |relative| try out.print("  [{d:.2}x baseline, {t} confidence]", .{ relative, model.confidence });
    try out.writeByte('\n');
}
