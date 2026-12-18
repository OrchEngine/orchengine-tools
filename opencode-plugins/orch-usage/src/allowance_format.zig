//! Display-ready text for the allowance report: model values, pool labels and notes.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Writer = std.Io.Writer;
const calibrate = @import("allowance_calibrate.zig");
const models = @import("allowance_models.zig");
const plans_mod = @import("allowance_plans.zig");
const types = @import("types.zig");

const high_intervals = 8;
const medium_intervals = 3;
const high_spread = 0.25;
const medium_spread = 0.6;

/// Confidence rests on the clean intervals behind a model's multiplier and on how well they
/// agree (their interquartile range over their median), not on the count alone:
/// at least 8 intervals within 25% spread is high, at least 3 within 60% is medium, anything
/// less, or any wider scatter, is low.
pub fn confidenceOf(stat: models.ModelStat) types.Confidence {
    if (stat.samples >= high_intervals and stat.spread <= high_spread) return .high;
    if (stat.samples >= medium_intervals and stat.spread <= medium_spread) return .medium;
    return .low;
}

/// A multiplier with as many digits as its size needs: ×12, ×1.8, ×0.25, ×0.015.
pub fn number(arena: Allocator, value: f64) ![]u8 {
    if (value >= 10) return arena.print("{d:.0}", .{value});
    if (value >= 1) return arena.print("{d:.1}", .{value});
    if (value >= 0.1) return arena.print("{d:.2}", .{value});
    return arena.print("{d:.3}", .{value});
}

/// List-price dollars per month: $420, $4.2k, $12k.
pub fn usdCap(arena: Allocator, usd: f64) ![]u8 {
    if (usd >= 10_000) return arena.print("${d:.0}k", .{usd / 1000});
    if (usd >= 1000) return arena.print("${d:.1}k", .{usd / 1000});
    if (usd >= 10) return arena.print("${d:.0}", .{usd});
    return arena.print("${d:.1}", .{usd});
}

/// "≈42× list ($4.2k/mo cap) ±8%": how many list-price dollars one plan dollar buys, the
/// monthly list-price cap and the uncertainty. Without a plan price only the cap is known;
/// before any sample, "not enough data yet".
pub fn modelValue(arena: Allocator, stat: models.ModelStat, plan_usd: ?f64) ![]u8 {
    const rate = stat.rate orelse return arena.dupe(u8, "not enough data yet");
    if (rate <= 0) return arena.dupe(u8, "not enough data yet");
    const cap = try usdCap(arena, 1 / rate);
    const range = if (rangeOf(stat)) |fraction| try arena.print(" ±{d:.0}%", .{fraction * 100}) else "";
    if (plan_usd) |usd| {
        return arena.print("≈{s}× list ({s}/mo cap){s}", .{ try number(arena, 1 / (usd * rate)), cap, range });
    }
    return arena.print("{s}/mo list-price cap{s}", .{ cap, range });
}

/// Half-width of the 68% interval over the rate when the joint fit produced one from at least
/// two intervals (one cannot be resampled).
pub fn rangeOf(stat: models.ModelStat) ?f64 {
    const rate = stat.rate orelse return null;
    if (stat.low == null or stat.high == null or rate <= 0 or stat.samples < 2) return null;
    return stat.spread;
}

pub fn providerName(provider_id: []const u8) []const u8 {
    const names = [_][2][]const u8{
        .{ "openai", "OpenAI" },
        .{ "anthropic", "Anthropic" },
        .{ "google-agy", "Antigravity" },
        .{ "opencode-go", "OpenCode Go" },
        .{ "copilot", "Copilot" },
    };
    for (names) |entry| {
        if (mem.eql(u8, entry[0], provider_id)) return entry[1];
    }
    return provider_id;
}

fn windowName(window: types.Window) []const u8 {
    return switch (window) {
        .five_hour => "5-hour",
        .daily => "daily",
        .weekly => "weekly",
        .monthly => "monthly",
        .other => "other",
    };
}

/// "Antigravity · gemini", with the login's first characters when the provider has several.
pub fn poolLabel(arena: Allocator, provider_id: []const u8, pool: []const u8, login: ?[]const u8) ![]u8 {
    const name = providerName(provider_id);
    const head = if (pool.len > 0)
        try arena.print("{s} · {s}", .{ name, pool })
    else
        try arena.dupe(u8, name);
    const id = login orelse return head;
    return arena.print("{s} (login {s})", .{ head, id[0..@min(id.len, 8)] });
}

/// "12% of burn unattributed", or "" when nothing is unexplained.
pub fn unattributedText(arena: Allocator, share: f64) ![]const u8 {
    if (share < 0.005) return "";
    return arena.print("{d:.0}% of burn unattributed", .{share * 100});
}

fn priceText(arena: Allocator, usd: f64) ![]const u8 {
    if (usd == @round(usd)) return arena.print("${d:.0}/mo", .{usd});
    return arena.print("${d:.2}/mo", .{usd});
}

/// One line for the pool header: "$20/mo · baseline gpt-5.5 · observed on the 5-hour window".
pub fn summaryText(
    arena: Allocator,
    price: ?plans_mod.Price,
    plan: []const u8,
    cap_multiplier: ?f64,
    baseline_model: ?[]const u8,
    calibration: ?calibrate.Calibration,
) ![]const u8 {
    var aw: Writer.Allocating = .init(arena);
    const out = &aw.writer;
    if (plan.len > 0) try out.print("{c}{s} · ", .{ std.ascii.toUpper(plan[0]), plan[1..] });
    const cost = if (price) |known| try priceText(arena, known.usd) else "no plan price";
    try out.writeAll(cost);
    if (cap_multiplier) |cap| try out.print(" · ≈{s}× list blended", .{try number(arena, cap)});
    if (baseline_model) |model| try out.print(" · baseline {s}", .{model});
    if (calibration) |c| try out.print(" · observed on the {s} window", .{windowName(c.observe)});
    return aw.toOwnedSlice();
}

/// Everything a pool note may say.
pub const NoteFacts = struct {
    calibration: ?calibrate.Calibration,
    price: ?plans_mod.Price,
    login: ?[]const u8,
    provider_id: []const u8,
    /// The pool's reported plan ("" when unknown).
    plan: []const u8,
    unattributed: ?f64,
    /// Messages of unknown login in a multi-login provider, and the share of the burn that
    /// fell in intervals holding one.
    unassigned_messages: usize,
    unassigned_burn: f64,
    stats: []const models.ModelStat,
};

pub fn poolNote(arena: Allocator, facts: NoteFacts) ![]const u8 {
    var aw: Writer.Allocating = .init(arena);
    try writeNote(&aw.writer, arena, facts);
    return aw.toOwnedSlice();
}

fn writeNote(out: *Writer, arena: Allocator, facts: NoteFacts) Writer.Error!void {
    const calibration = facts.calibration orelse {
        try out.writeAll("No consumption observed yet.");
        return;
    };
    try writeWindows(out, calibration);
    try writePrice(out, facts);
    if (facts.unattributed) |share| {
        if (share >= 0.05) try out.print(" {d:.0}% of the burn is not explained by local messages (other clients?).", .{share * 100});
    }
    if (facts.unassigned_messages > 0) {
        try out.print(
            " {d:.0}% of the burn could not be attributed: {d} messages carry no login id and this provider has several logins.",
            .{ facts.unassigned_burn * 100, facts.unassigned_messages },
        );
    }
    try writeChanges(out, arena, facts);
}

fn writeWindows(out: *Writer, calibration: calibrate.Calibration) Writer.Error!void {
    try out.print("Observed on the {s} window", .{windowName(calibration.observe)});
    if (calibration.observe != calibration.anchor) {
        const hours = @divTrunc(calibration.common_ms, 3_600_000);
        try out.print(", calibrated to the {s} window over {d} h of shared tracking", .{ windowName(calibration.anchor), hours });
    }
    try out.writeByte('.');
    if (calibration.estimated) {
        try out.print(" No monthly window: the {s} window is assumed to be a nominal slice of the month.", .{windowName(calibration.anchor)});
    }
}

fn brand(provider_id: []const u8) []const u8 {
    if (mem.eql(u8, provider_id, "openai")) return "ChatGPT";
    if (mem.eql(u8, provider_id, "anthropic")) return "Claude";
    return providerName(provider_id);
}

fn writePrice(out: *Writer, facts: NoteFacts) Writer.Error!void {
    const known = facts.price orelse {
        try out.writeAll(" No plan price on file, so values are a share of a month, not dollars.");
        return;
    };
    switch (known.source) {
        .plan => try out.print(" Priced as {s} {s} at ${d:.0}/mo.", .{ brand(facts.provider_id), facts.plan, known.usd }),
        .provider => try writeDefault(out, facts, known.usd),
        .credential, .pool => {},
    }
}

fn writeDefault(out: *Writer, facts: NoteFacts, usd: f64) Writer.Error!void {
    if (facts.plan.len > 0) {
        try out.print(" No price for {s} {s}; using the provider default ${d:.0}/mo (set plans.{s}.{s} in plans.json).", .{ brand(facts.provider_id), facts.plan, usd, facts.provider_id, facts.plan });
        return;
    }
    try out.print(" Plan price ${d:.0}/month is the provider default", .{usd});
    if (facts.login) |id| try out.print("; set credentials.{s} in plans.json for this login", .{id});
    try out.writeByte('.');
}

fn writeChanges(out: *Writer, arena: Allocator, facts: NoteFacts) Writer.Error!void {
    const scale = if (facts.price) |price| price.usd else 100;
    for (facts.stats) |stat| {
        const change = stat.change orelse continue;
        const from = number(arena, change.from * scale) catch return error.WriteFailed;
        const to = number(arena, change.to * scale) catch return error.WriteFailed;
        try out.print(" {s} {s} from {s} to {s} lately.", .{ stat.model_id, if (change.up) "rose" else "fell", from, to });
    }
}

test "model values read as a cap multiplier with its range" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // $100 plan, 42x list: 1/42 plan dollar per API dollar, a rate of 1/4200 of a month.
    const rate = 1.0 / 4200.0;
    const stat: models.ModelStat = .{ .provider_id = "p", .model_id = "m", .rate = rate, .low = rate * 0.92, .high = rate * 1.08, .samples = 9, .spread = 0.08 };
    try std.testing.expectEqualStrings("≈42× list ($4.2k/mo cap) ±8%", try modelValue(arena.allocator(), stat, 100));
    try std.testing.expectEqualStrings("$4.2k/mo list-price cap ±8%", try modelValue(arena.allocator(), stat, null));
    var single = stat;
    single.samples = 1;
    try std.testing.expectEqualStrings("≈42× list ($4.2k/mo cap)", try modelValue(arena.allocator(), single, 100));
    try std.testing.expectEqualStrings("not enough data yet", try modelValue(arena.allocator(), .{ .provider_id = "p", .model_id = "m" }, 100));
    try std.testing.expectEqualStrings("$420", try usdCap(arena.allocator(), 420.4));
    try std.testing.expectEqualStrings("$12k", try usdCap(arena.allocator(), 12_300));
    try std.testing.expectEqualStrings("$4.6", try usdCap(arena.allocator(), 4.6));
}
