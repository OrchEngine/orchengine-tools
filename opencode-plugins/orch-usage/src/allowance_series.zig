//! Turns sampled readings into consumption intervals, grouped into pools.
//!
//! A series is one row of one login (`row_id` + `credential_id`); its pool comes from the
//! reading's `pool`, never from parsing the row id. Consecutive readings of a
//! series inside one reset epoch pair into intervals of percent consumed; a reading without a
//! reset time never pairs. A pool is every series of one provider, pool name and login.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const calibrate = @import("allowance_calibrate.zig");
const types = @import("types.zig");

const Interval = calibrate.Interval;

/// Reset times of one epoch jitter between fetches (providers compute them from a countdown);
/// readings whose resets differ by less than this are the same epoch.
pub const epoch_tolerance_ms: i64 = 120_000;

pub const PoolKey = struct {
    provider_id: []const u8,
    /// `Reading.pool`: "" meters the provider's whole quota, a name one of its pools.
    pool: []const u8,
    credential_id: ?[]const u8,
};

pub const WindowIntervals = calibrate.WindowIntervals;

pub const Pool = struct {
    key: PoolKey,
    /// The latest non-empty `Reading.plan` among the pool's readings, or "".
    plan: []const u8,
    windows: []const WindowIntervals,
};

const SeriesEntry = struct {
    key: PoolKey,
    plan: []const u8,
    plan_ms: i64,
    window: types.Window,
    intervals: []const Interval,
};

fn sameEpoch(a: ?i64, b: ?i64) bool {
    const left = a orelse return false;
    const right = b orelse return false;
    return @abs(left - right) <= epoch_tolerance_ms;
}

fn optionalEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return mem.eql(u8, a.?, b.?);
}

fn optionalOrder(a: ?[]const u8, b: ?[]const u8) std.math.Order {
    if (a == null or b == null) return std.math.order(@intFromBool(a != null), @intFromBool(b != null));
    return mem.order(u8, a.?, b.?);
}

fn seriesOrder(_: void, a: types.Reading, b: types.Reading) bool {
    const by_provider = mem.order(u8, a.provider_id, b.provider_id);
    if (by_provider != .eq) return by_provider == .lt;
    const by_row = mem.order(u8, a.row_id, b.row_id);
    if (by_row != .eq) return by_row == .lt;
    const by_login = optionalOrder(a.credential_id, b.credential_id);
    if (by_login != .eq) return by_login == .lt;
    return a.t_ms < b.t_ms;
}

fn sameSeries(a: types.Reading, b: types.Reading) bool {
    return mem.eql(u8, a.provider_id, b.provider_id) and
        mem.eql(u8, a.row_id, b.row_id) and
        optionalEql(a.credential_id, b.credential_id);
}

fn usable(reading: types.Reading, only: ?[]const u8) bool {
    const window = reading.window orelse return false;
    if (calibrate.windowRank(window) == null) return false;
    if (!std.math.isFinite(reading.percent_remaining)) return false;
    if (only) |provider| return mem.eql(u8, provider, reading.provider_id);
    return true;
}

/// One series' readings (oldest first) reduced to the points that can bound an interval:
/// a later reading at the same instant replaces the earlier one, and a reading repeating the
/// previous percent in the same epoch is dropped, so a duplicate appended later by another
/// process cannot shrink the interval that follows.
fn reduce(arena: Allocator, run: []const types.Reading) ![]types.Reading {
    var kept: std.ArrayList(types.Reading) = .empty;
    for (run) |reading| {
        if (kept.items.len > 0) {
            const last = &kept.items[kept.items.len - 1];
            if (last.t_ms == reading.t_ms) {
                last.* = reading;
                continue;
            }
            if (last.percent_remaining == reading.percent_remaining and
                sameEpoch(last.resets_at_ms, reading.resets_at_ms)) continue;
        }
        try kept.append(arena, reading);
    }
    return kept.items;
}

/// The burn between two consecutive kept readings of one series, when it is attributable.
fn intervalBetween(prev: types.Reading, cur: types.Reading) ?Interval {
    if (sameEpoch(prev.resets_at_ms, cur.resets_at_ms)) {
        const delta = prev.percent_remaining - cur.percent_remaining;
        if (delta <= 0) return null;
        return .{ .from_ms = prev.t_ms, .to_ms = cur.t_ms, .delta = delta };
    }
    return epochStart(prev, cur);
}

/// A new epoch's first reading already shows burn since the reset (the window restarted at
/// 100%): count it from the previous epoch's reset instant, so that burn is not lost.
fn epochStart(prev: types.Reading, cur: types.Reading) ?Interval {
    const reset_ms = prev.resets_at_ms orelse return null;
    if (cur.resets_at_ms == null) return null;
    if (reset_ms <= prev.t_ms or reset_ms >= cur.t_ms) return null;
    if (cur.percent_remaining >= 100) return null;
    return .{ .from_ms = reset_ms, .to_ms = cur.t_ms, .delta = 100 - cur.percent_remaining };
}

fn pairIntervals(arena: Allocator, kept: []const types.Reading) ![]Interval {
    var list: std.ArrayList(Interval) = .empty;
    for (1..kept.len) |index| {
        if (intervalBetween(kept[index - 1], kept[index])) |interval| try list.append(arena, interval);
    }
    return list.items;
}

fn entryFor(arena: Allocator, run: []const types.Reading) !?SeriesEntry {
    const last = run[run.len - 1];
    const window = last.window orelse return null;
    const kept = try reduce(arena, run);
    const latest = latestPlan(run);
    return .{
        .plan = latest.plan,
        .plan_ms = latest.t_ms,
        .key = .{
            .provider_id = last.provider_id,
            .pool = last.pool,
            .credential_id = last.credential_id,
        },
        .window = window,
        .intervals = try pairIntervals(arena, kept),
    };
}

const LatestPlan = struct { plan: []const u8 = "", t_ms: i64 = std.math.minInt(i64) };

fn latestPlan(run: []const types.Reading) LatestPlan {
    var latest: LatestPlan = .{};
    for (run) |reading| {
        if (reading.plan.len > 0 and reading.t_ms >= latest.t_ms) latest = .{ .plan = reading.plan, .t_ms = reading.t_ms };
    }
    return latest;
}

fn keyOrder(a: PoolKey, b: PoolKey) std.math.Order {
    const by_provider = mem.order(u8, a.provider_id, b.provider_id);
    if (by_provider != .eq) return by_provider;
    const by_pool = mem.order(u8, a.pool, b.pool);
    if (by_pool != .eq) return by_pool;
    return optionalOrder(a.credential_id, b.credential_id);
}

fn entryLess(_: void, a: SeriesEntry, b: SeriesEntry) bool {
    const by_key = keyOrder(a.key, b.key);
    if (by_key != .eq) return by_key == .lt;
    return calibrate.windowRank(a.window).? < calibrate.windowRank(b.window).?;
}

/// Every series of the readings (filtered to `only` provider), as one entry per series.
fn seriesEntries(arena: Allocator, readings: []const types.Reading, only: ?[]const u8) ![]SeriesEntry {
    var sorted: std.ArrayList(types.Reading) = .empty;
    for (readings) |reading| {
        if (usable(reading, only)) try sorted.append(arena, reading);
    }
    mem.sort(types.Reading, sorted.items, {}, seriesOrder);
    var entries: std.ArrayList(SeriesEntry) = .empty;
    var start: usize = 0;
    while (start < sorted.items.len) {
        var end = start + 1;
        while (end < sorted.items.len and sameSeries(sorted.items[start], sorted.items[end])) end += 1;
        if (try entryFor(arena, sorted.items[start..end])) |entry| try entries.append(arena, entry);
        start = end;
    }
    mem.sort(SeriesEntry, entries.items, {}, entryLess);
    return entries.items;
}

/// Pools in key order. When one pool has several series on the same window the one with the
/// most intervals wins, so a window is never counted twice.
pub fn buildPools(arena: Allocator, readings: []const types.Reading, only: ?[]const u8) ![]Pool {
    const entries = try seriesEntries(arena, readings, only);
    var pools: std.ArrayList(Pool) = .empty;
    var start: usize = 0;
    while (start < entries.len) {
        var end = start + 1;
        while (end < entries.len and keyOrder(entries[start].key, entries[end].key) == .eq) end += 1;
        try pools.append(arena, .{
            .key = entries[start].key,
            .plan = poolPlan(entries[start..end]),
            .windows = try windowsOf(arena, entries[start..end]),
        });
        start = end;
    }
    return pools.items;
}

fn poolPlan(group: []const SeriesEntry) []const u8 {
    var latest: LatestPlan = .{};
    for (group) |entry| {
        if (entry.plan.len > 0 and entry.plan_ms >= latest.t_ms) latest = .{ .plan = entry.plan, .t_ms = entry.plan_ms };
    }
    return latest.plan;
}

fn windowsOf(arena: Allocator, group: []const SeriesEntry) ![]WindowIntervals {
    var windows: std.ArrayList(WindowIntervals) = .empty;
    for (group) |entry| {
        const item: WindowIntervals = .{ .window = entry.window, .intervals = entry.intervals };
        const last = if (windows.items.len > 0) &windows.items[windows.items.len - 1] else null;
        if (last == null or last.?.window != entry.window) {
            try windows.append(arena, item);
        } else if (entry.intervals.len > last.?.intervals.len) {
            last.?.* = item;
        }
    }
    return windows.items;
}

/// How many distinct logins (a missing credential id counts as one) a provider has readings for.
pub fn accountCount(readings: []const types.Reading, provider_id: []const u8) usize {
    var count: usize = 0;
    for (readings, 0..) |reading, index| {
        if (!mem.eql(u8, reading.provider_id, provider_id)) continue;
        if (!firstOfLogin(readings[0..index], reading)) continue;
        count += 1;
    }
    return count;
}

fn firstOfLogin(earlier: []const types.Reading, reading: types.Reading) bool {
    for (earlier) |other| {
        if (!mem.eql(u8, other.provider_id, reading.provider_id)) continue;
        if (optionalEql(other.credential_id, reading.credential_id)) return false;
    }
    return true;
}

test "accountCount counts distinct logins per provider" {
    const rows = [_]types.Reading{
        .{ .t_ms = 1, .row_id = "openai.weekly", .provider_id = "openai", .credential_id = "a", .percent_remaining = 1 },
        .{ .t_ms = 2, .row_id = "openai.weekly", .provider_id = "openai", .credential_id = "a", .percent_remaining = 1 },
        .{ .t_ms = 3, .row_id = "openai.weekly", .provider_id = "openai", .credential_id = "b", .percent_remaining = 1 },
        .{ .t_ms = 4, .row_id = "anthropic.weekly", .provider_id = "anthropic", .percent_remaining = 1 },
    };
    try std.testing.expectEqual(@as(usize, 2), accountCount(&rows, "openai"));
    try std.testing.expectEqual(@as(usize, 1), accountCount(&rows, "anthropic"));
    try std.testing.expectEqual(@as(usize, 0), accountCount(&rows, "nobody"));
}
