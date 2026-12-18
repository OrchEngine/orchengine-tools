//! Per-model subscription multipliers from quota history.
//!
//! A multiplier is plan dollars consumed per real-API dollar: 1% of a quota window costs
//! `plan_usd_month × window_share / 100`, compared with the API price of the messages sent in
//! the interval between two readings. Intervals where one model dominates the pool's messages
//! are attributed to it; mixed intervals are not. See `DESIGN.md` for the fixes over the
//! TypeScript estimator and `allowance_*.zig` for the pieces.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const calibrate = @import("allowance_calibrate.zig");
const format = @import("allowance_format.zig");
const models = @import("allowance_models.zig");
const observe = @import("allowance_observe.zig");
const plans_mod = @import("allowance_plans.zig");
const route = @import("allowance_route.zig");
const series = @import("allowance_series.zig");
const pricing = @import("pricing.zig");
const types = @import("types.zig");

pub const PricedMessage = route.PricedMessage;
pub const Plans = plans_mod.Plans;
pub const poolOfModel = route.poolOfModel;

/// Prices every message through `pricing.zig`, then runs the estimate.
pub fn estimate(
    arena: Allocator,
    readings: []const types.Reading,
    messages: []const types.Message,
    plans: Plans,
    now_ms: i64,
    only: ?[]const u8,
) !types.AllowanceReport {
    const priced = try arena.alloc(PricedMessage, messages.len);
    for (messages, priced) |message, *slot| slot.* = priceMessage(message);
    return estimateCore(arena, readings, priced, plans, now_ms, only);
}

/// INTEGRATION: the only place that touches `pricing.zig`; see the report for the exact edits.
fn priceMessage(message: types.Message) PricedMessage {
    return .{
        .message = message,
        .api_usd = pricing.apiCostUsd(message.provider_id, message.model_id, message.tokens),
        .free = pricing.isFree(message.provider_id, message.model_id),
    };
}

/// The pure estimate: no I/O, no price table. `only` limits the report to one provider.
/// Everything returned lives in `arena`; the readings' and messages' strings must outlive it.
pub fn estimateCore(
    arena: Allocator,
    readings: []const types.Reading,
    messages: []const PricedMessage,
    plans: Plans,
    now_ms: i64,
    only: ?[]const u8,
) !types.AllowanceReport {
    const pools = try series.buildPools(arena, readings, only);
    const out = try arena.alloc(types.AllowancePool, pools.len);
    for (pools, out) |pool, *slot| {
        slot.* = try buildPool(arena, .{ .readings = readings, .messages = messages, .plans = plans }, pool);
    }
    return .{ .generated_at_ms = now_ms, .pools = out };
}

const Context = struct {
    readings: []const types.Reading,
    messages: []const PricedMessage,
    plans: Plans,
};

fn poolId(arena: Allocator, key: series.PoolKey, login: ?[]const u8) ![]u8 {
    const base = try baseId(arena, key);
    const id = login orelse return base;
    return arena.print("{s}:{s}", .{ base, id });
}

fn baseId(arena: Allocator, key: series.PoolKey) ![]u8 {
    if (key.pool.len == 0) return arena.dupe(u8, key.provider_id);
    return arena.print("{s}.{s}", .{ key.provider_id, key.pool });
}

fn buildPool(arena: Allocator, context: Context, pool: series.Pool) !types.AllowancePool {
    const key = pool.key;
    const accounts = series.accountCount(context.readings, key.provider_id);
    const login = if (accounts > 1) key.credential_id else null;
    const scope: route.Scope = .{
        .provider_id = key.provider_id,
        .pool = key.pool,
        .credential_id = key.credential_id,
        .accounts_in_provider = accounts,
    };
    const messages = try route.poolMessages(arena, scope, context.messages);
    const base = try baseId(arena, key);
    const price = context.plans.lookup(.{ .provider_id = key.provider_id, .pool_base = base, .credential_id = key.credential_id, .plan = pool.plan });
    const calibration = calibrate.calibrate(pool.windows);
    const intervals = if (calibration) |c| calibrate.intervalsOf(pool.windows, c.observe) else &[_]calibrate.Interval{};
    const share = if (calibration) |c| c.share else 0;
    const stats = try models.buildStats(arena, try observe.collect(arena, messages, intervals, share));
    const residual = try models.residual(arena, messages, intervals, share, stats);
    return .{
        .id = try poolId(arena, key, login),
        .label = try format.poolLabel(arena, key.provider_id, key.pool, login),
        .plan_usd_month = if (price) |p| p.usd else null,
        .baseline_model = if (models.baseline(stats)) |b| b.model_id else null,
        .models = try modelRows(arena, stats, if (price) |p| p.usd else null),
        .unattributed_share = if (residual) |r| r.unattributed else 0,
        .unattributed_text = try format.unattributedText(arena, if (residual) |r| r.unattributed else 0),
        .summary_text = try format.summaryText(arena, price, pool.plan, if (models.baseline(stats)) |b| b.model_id else null, calibration),
        .note = try format.poolNote(arena, .{
            .calibration = calibration,
            .price = price,
            .login = key.credential_id,
            .provider_id = key.provider_id,
            .plan = pool.plan,
            .unattributed = if (residual) |r| r.unattributed else null,
            .unassigned_messages = countUnassigned(messages),
            .unassigned_burn = if (residual) |r| r.unassigned else 0,
            .stats = stats,
        }),
    };
}

fn countUnassigned(messages: []const route.PoolMessage) usize {
    var count: usize = 0;
    for (messages) |message| {
        if (!message.own) count += 1;
    }
    return count;
}

fn modelRows(arena: Allocator, stats: []const models.ModelStat, plan_usd: ?f64) ![]types.ModelMultiplier {
    const base_rate = if (models.baseline(stats)) |b| b.rate else null;
    const rows = try arena.alloc(types.ModelMultiplier, stats.len);
    for (stats, rows) |stat, *row| {
        row.* = .{
            .provider_id = stat.provider_id,
            .model_id = stat.model_id,
            .multiplier = if (stat.rate) |rate| if (plan_usd) |usd| usd * rate else null else null,
            .relative = relativeTo(stat.rate, base_rate),
            .samples = stat.samples,
            .confidence = format.confidenceOf(stat),
            .api_usd = stat.api_usd,
            .value_text = try format.modelValue(arena, stat, plan_usd),
        };
    }
    return rows;
}

fn relativeTo(rate: ?f64, base: ?f64) ?f64 {
    const value = rate orelse return null;
    const baseline = base orelse return null;
    if (baseline <= 0) return null;
    return value / baseline;
}
