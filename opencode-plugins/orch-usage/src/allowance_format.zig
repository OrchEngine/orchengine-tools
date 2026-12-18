//! Display-ready text for the allowance report: model values, pool labels and notes.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const types = @import("types.zig");
const calibrate = @import("allowance_calibrate.zig");
const models = @import("allowance_models.zig");
const plans_mod = @import("allowance_plans.zig");

const high_samples = 10;
const medium_samples = 4;

pub fn confidenceOf(samples: u32) types.Confidence {
    if (samples >= high_samples) return .high;
    if (samples >= medium_samples) return .medium;
    return .low;
}

/// A multiplier with as many digits as its size needs: ×12, ×1.8, ×0.25, ×0.015.
pub fn number(arena: Allocator, value: f64) ![]u8 {
    if (value >= 10) return std.fmt.allocPrint(arena, "{d:.0}", .{value});
    if (value >= 1) return std.fmt.allocPrint(arena, "{d:.1}", .{value});
    if (value >= 0.1) return std.fmt.allocPrint(arena, "{d:.2}", .{value});
    return std.fmt.allocPrint(arena, "{d:.3}", .{value});
}

fn samplesText(arena: Allocator, samples: u32) ![]u8 {
    return std.fmt.allocPrint(arena, "{d} sample{s}", .{ samples, if (samples == 1) "" else "s" });
}

/// "×1.8 plan $/API $ (12 samples)", the percent-of-a-month rate when the plan has no price,
/// or "not enough data yet".
pub fn modelValue(arena: Allocator, stat: models.ModelStat, plan_usd: ?f64) ![]u8 {
    const rate = stat.rate orelse return arena.dupe(u8, "not enough data yet");
    const count = try samplesText(arena, stat.samples);
    if (plan_usd) |usd| {
        return std.fmt.allocPrint(arena, "×{s} plan $/API $ ({s})", .{ try number(arena, usd * rate), count });
    }
    return std.fmt.allocPrint(arena, "{s}% of a month per API $ ({s})", .{ try number(arena, rate * 100), count });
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
        if (std.mem.eql(u8, entry[0], provider_id)) return entry[1];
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
pub fn poolLabel(arena: Allocator, provider_id: []const u8, family: []const u8, login: ?[]const u8) ![]u8 {
    const name = providerName(provider_id);
    const head = if (family.len > 0)
        try std.fmt.allocPrint(arena, "{s} · {s}", .{ name, family })
    else
        try arena.dupe(u8, name);
    const id = login orelse return head;
    return std.fmt.allocPrint(arena, "{s} (login {s})", .{ head, id[0..@min(id.len, 8)] });
}

/// Everything a pool note may say.
pub const NoteFacts = struct {
    calibration: ?calibrate.Calibration,
    price: ?plans_mod.Price,
    login: ?[]const u8,
    unattributed: ?f64,
    /// Messages of unknown login that were not credited to any model.
    unassigned_messages: usize,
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
    try writePrice(out, facts.price, facts.login);
    if (facts.unattributed) |share| {
        if (share >= 0.05) try out.print(" {d:.0}% of the burn is not explained by local messages (other clients?).", .{share * 100});
    }
    if (facts.unassigned_messages > 0) {
        try out.print(" {d} messages without a login id were not attributed.", .{facts.unassigned_messages});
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

fn writePrice(out: *Writer, price: ?plans_mod.Price, login: ?[]const u8) Writer.Error!void {
    const known = price orelse {
        try out.writeAll(" No plan price on file, so values are a share of a month, not dollars.");
        return;
    };
    if (known.source != .provider) return;
    try out.print(" Plan price ${d:.0}/month is the provider default", .{known.usd});
    if (login) |id| {
        try out.print("; set credentials.{s} in plans.json for this login", .{id});
    }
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
