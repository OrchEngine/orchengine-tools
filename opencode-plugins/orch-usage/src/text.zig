//! Plain-text rendering for terminals. `snapshot`: providers agent;
//! `allowance`: allowance agent.
const std = @import("std");
const mem = std.mem;
const types = @import("types.zig");

test "snapshot text names accounts and errors" {
    var buffer: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    const rows = [_]types.Row{
        .{ .id = "openai.a.five_hour", .provider_id = "openai", .account = "Plus", .label = "5h", .value_text = "88% left", .detail_text = "resets in 1h 0m" },
        .{ .id = "openai.a.weekly", .provider_id = "openai", .account = "Plus", .label = "Weekly", .value_text = "60% left" },
    };
    const providers = [_]types.ProviderResult{.{ .id = "openai", .name = "OpenAI", .ok = false, .error_text = "second login failed", .rows = &rows }};
    try snapshot(&out, .{ .generated_at_ms = 0, .providers = &providers });
    try std.testing.expectEqualStrings(
        "OpenAI\n  error: second login failed\n  Plus\n    5h               88% left         resets in 1h 0m\n    Weekly           60% left         \n",
        out.buffered(),
    );
}

pub fn snapshot(out: *std.Io.Writer, value: types.Snapshot) !void {
    for (value.providers) |provider| {
        try out.print("{s}\n", .{provider.name});
        if (provider.error_text) |reason| try out.print("  error: {s}\n", .{reason});
        var previous_account: ?[]const u8 = null;
        for (provider.rows) |row| {
            // Rows of one login are adjacent: name the account when it changes.
            if (row.account) |account| {
                if (previous_account == null or !mem.eql(u8, previous_account.?, account)) {
                    try out.print("  {s}\n", .{account});
                }
            }
            previous_account = row.account;
            const indent: []const u8 = if (row.account == null) "  " else "    ";
            try out.print("{s}{s:<16} {s:<16} {s}\n", .{ indent, row.label, row.value_text, row.detail_text });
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
