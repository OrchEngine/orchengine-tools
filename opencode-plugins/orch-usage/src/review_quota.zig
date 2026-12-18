//! The review's quota section: the latest stored reading of each quota row
//! from orch-usage's own history (`orch-usage quota --record`). No network
//! access; a stale reading says when it was taken.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const review_time = @import("review_time.zig");
const review_types = @import("review_types.zig");
const types = @import("types.zig");

/// Only readings from the last week are shown.
pub const lookback_ms: i64 = 7 * review_time.ms_per_day;
/// A reading older than this is labelled with its age.
const stale_after_ms: i64 = 6 * review_time.ms_per_hour;
/// At or below this many percent left a row is flagged.
pub const low_percent: f64 = 20;

fn windowLabel(window: ?types.Window) []const u8 {
    const value = window orelse return "Quota";
    return switch (value) {
        .five_hour => "5h",
        .daily => "Daily",
        .weekly => "Weekly",
        .monthly => "Monthly",
        .other => "Balance",
    };
}

fn labelOf(arena: Allocator, reading: types.Reading) Allocator.Error![]const u8 {
    const scope = if (reading.pool.len > 0) reading.pool else reading.plan;
    if (scope.len == 0) return windowLabel(reading.window);
    return arena.print("{s} {s}", .{ scope, windowLabel(reading.window) });
}

fn sameRow(left: types.Reading, right: types.Reading) bool {
    if (!mem.eql(u8, left.row_id, right.row_id)) return false;
    return mem.eql(u8, left.credential_id orelse "", right.credential_id orelse "");
}

/// The newest reading of every row and login. `readings` is ordered by row,
/// then login, then time (as `history.load` returns it).
fn latest(arena: Allocator, readings: []const types.Reading) Allocator.Error![]types.Reading {
    var list: std.ArrayList(types.Reading) = .empty;
    for (readings) |reading| {
        if (list.items.len > 0 and sameRow(list.items[list.items.len - 1], reading)) {
            list.items[list.items.len - 1] = reading;
        } else {
            try list.append(arena, reading);
        }
    }
    return list.toOwnedSlice(arena);
}

fn byProvider(_: void, left: review_types.QuotaLine, right: review_types.QuotaLine) bool {
    return mem.order(u8, left.provider_id, right.provider_id) == .lt;
}

/// Lines for the report, grouped by provider.
pub fn lines(arena: Allocator, readings: []const types.Reading, now_ms: i64) Allocator.Error![]review_types.QuotaLine {
    var list: std.ArrayList(review_types.QuotaLine) = .empty;
    for (try latest(arena, readings)) |reading| {
        if (reading.t_ms < now_ms - lookback_ms) continue;
        const remaining = std.math.clamp(reading.percent_remaining, 0, 100);
        var detail: std.ArrayList(u8) = .empty;
        if (reading.resets_at_ms) |at| try detail.appendSlice(arena, try arena.print("resets {s}", .{try review_time.formatDateTime(arena, at)}));
        if (now_ms - reading.t_ms > stale_after_ms) {
            if (detail.items.len > 0) try detail.appendSlice(arena, " · ");
            try detail.appendSlice(arena, try arena.print("read {s}", .{try review_time.formatDateTime(arena, reading.t_ms)}));
        }
        try list.append(arena, .{
            .provider_id = reading.provider_id,
            .row_id = reading.row_id,
            .label = try labelOf(arena, reading),
            .window = reading.window,
            .percent_remaining = remaining,
            .resets_at_ms = reading.resets_at_ms,
            .read_at_ms = reading.t_ms,
            .value_text = try arena.print("{d}% left", .{@as(i64, @intFromFloat(review_time.jsRound(remaining)))}),
            .detail_text = detail.items,
            .low = remaining <= low_percent,
        });
    }
    mem.sort(review_types.QuotaLine, list.items, {}, byProvider);
    return list.toOwnedSlice(arena);
}

test "the latest reading per row wins and low rows are flagged" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const now: i64 = 1_794_000_000_000;
    const readings = [_]types.Reading{
        .{ .t_ms = now - 7_200_000, .row_id = "opencode-go.weekly", .provider_id = "opencode-go", .window = .weekly, .percent_remaining = 40 },
        .{ .t_ms = now - 3_600_000, .row_id = "opencode-go.weekly", .provider_id = "opencode-go", .window = .weekly, .percent_remaining = 14.4 },
        .{ .t_ms = now - 100, .row_id = "openai.a.weekly", .provider_id = "openai", .credential_id = "a", .plan = "plus", .window = .weekly, .percent_remaining = 80 },
        .{ .t_ms = now - 30 * review_time.ms_per_day, .row_id = "openai.old", .provider_id = "openai", .window = .daily, .percent_remaining = 10 },
        .{ .t_ms = now - 12 * review_time.ms_per_hour, .row_id = "z.monthly", .provider_id = "z", .window = .monthly, .percent_remaining = 130 },
    };
    const result = try lines(arena, &readings, now);
    try std.testing.expectEqual(@as(usize, 3), result.len);
    try std.testing.expectEqualStrings("openai", result[0].provider_id);
    try std.testing.expectEqualStrings("plus Weekly", result[0].label);
    try std.testing.expect(!result[0].low);
    try std.testing.expectEqualStrings("14% left", result[1].value_text);
    try std.testing.expect(result[1].low);
    try std.testing.expectEqualStrings("100% left", result[2].value_text);
    try std.testing.expect(mem.startsWith(u8, result[2].detail_text, "read "));
}
