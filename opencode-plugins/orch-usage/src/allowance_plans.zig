//! Monthly plan prices (USD) the allowance estimate converts quota percent with.
//!
//! The embedded `data/plans.json` holds a default per provider; the user's own
//! `$XDG_CONFIG_HOME/orch-usage/plans.json` (default `~/.config`) overrides it key by key:
//! `{"providers": {"<provider_id>": USD}, "pools": {"<provider_id>[.<family>]": USD},
//! "credentials": {"<credential_id>": USD}}`. A credential price beats a pool price, which
//! beats the provider default. A pool without any price reports a percent-of-month rate
//! instead of a dollar multiplier.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const embedded = @embedFile("data/plans.json");

const Table = std.array_hash_map.String(f64);

const Raw = struct {
    providers: std.json.ArrayHashMap(f64) = .{},
    pools: std.json.ArrayHashMap(f64) = .{},
    credentials: std.json.ArrayHashMap(f64) = .{},
};

/// Where a price came from, so a pool note can say the plan was only assumed.
pub const Source = enum { credential, pool, provider };

pub const Price = struct { usd: f64, source: Source };

/// A view over arena memory: the arena handed to `load` or `parse` must outlive it.
pub const Plans = struct {
    providers: Table = .empty,
    pools: Table = .empty,
    credentials: Table = .empty,

    /// `pool_base` is `provider_id` or `provider_id.family`.
    pub fn lookup(self: Plans, provider_id: []const u8, pool_base: []const u8, credential_id: ?[]const u8) ?Price {
        if (credential_id) |id| {
            if (valid(self.credentials.get(id))) |usd| return .{ .usd = usd, .source = .credential };
        }
        if (valid(self.pools.get(pool_base))) |usd| return .{ .usd = usd, .source = .pool };
        if (valid(self.providers.get(provider_id))) |usd| return .{ .usd = usd, .source = .provider };
        return null;
    }
};

fn valid(price: ?f64) ?f64 {
    const usd = price orelse return null;
    if (!std.math.isFinite(usd) or usd <= 0) return null;
    return usd;
}

fn parseRaw(arena: Allocator, bytes: []const u8) !Raw {
    return std.json.parseFromSliceLeaky(Raw, arena, bytes, .{ .ignore_unknown_fields = true });
}

fn mergeTable(arena: Allocator, into: *Table, from: std.json.ArrayHashMap(f64)) !void {
    var it = from.map.iterator();
    while (it.next()) |entry| try into.put(arena, entry.key_ptr.*, entry.value_ptr.*);
}

/// Embedded defaults, then each entry of `override` (a plans.json document) on top.
pub fn parse(arena: Allocator, override: ?[]const u8) !Plans {
    var plans: Plans = .{};
    try layer(arena, &plans, try parseRaw(arena, embedded));
    if (override) |bytes| try layer(arena, &plans, try parseRaw(arena, bytes));
    return plans;
}

fn layer(arena: Allocator, plans: *Plans, raw: Raw) !void {
    try mergeTable(arena, &plans.providers, raw.providers);
    try mergeTable(arena, &plans.pools, raw.pools);
    try mergeTable(arena, &plans.credentials, raw.credentials);
}

/// `$XDG_CONFIG_HOME/orch-usage/plans.json`, falling back to `$HOME/.config`.
pub fn overridePath(arena: Allocator, env: *const std.process.Environ.Map) !?[]const u8 {
    if (env.get("XDG_CONFIG_HOME")) |dir| {
        if (dir.len > 0) return try std.fmt.allocPrint(arena, "{s}/orch-usage/plans.json", .{dir});
    }
    const home = env.get("HOME") orelse return null;
    return try std.fmt.allocPrint(arena, "{s}/.config/orch-usage/plans.json", .{home});
}

/// Embedded defaults plus the user's override file when it exists.
pub fn load(arena: Allocator, io: Io, env: *const std.process.Environ.Map) !Plans {
    const path = try overridePath(arena, env) orelse return parse(arena, null);
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return parse(arena, null),
        else => return err,
    };
    return parse(arena, bytes);
}

test "embedded plans carry provider defaults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const plans = try parse(arena.allocator(), null);
    const price = plans.lookup("openai", "openai", null).?;
    try std.testing.expectEqual(@as(f64, 20), price.usd);
    try std.testing.expectEqual(Source.provider, price.source);
    try std.testing.expect(plans.lookup("nobody", "nobody", null) == null);
}

test "override beats credential, pool and provider in that order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const plans = try parse(arena.allocator(),
        \\{"providers":{"openai":8},"pools":{"openai":9},"credentials":{"c1":42,"bad":-1}}
    );
    try std.testing.expectEqual(@as(f64, 42), plans.lookup("openai", "openai", "c1").?.usd);
    try std.testing.expectEqual(@as(f64, 9), plans.lookup("openai", "openai", "c2").?.usd);
    try std.testing.expectEqual(Source.pool, plans.lookup("openai", "openai", null).?.source);
    try std.testing.expectEqual(@as(f64, 20), plans.lookup("anthropic", "anthropic", "bad").?.usd);
}
