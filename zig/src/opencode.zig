//! OpenCode agent SDK wrapper for the tools workers.
//!
//! Runs a headless `opencode run` assessment and parses its structured
//! JSON verdict. The model is advisory only: it reads files the caller
//! already fetched from allowlisted sources and writes a verdict file;
//! the caller enforces hard gates and decides whether to act. Chain of
//! models mirrors the nightly workers: primary first, one fallback retry
//! on any spawn/thrash/parse failure, then the caller fails closed.
//!
//! The worker writes the prompt (with concrete paths/versions substituted)
//! to a prompt file and passes its path contents as the run argument,
//! exactly like `watchdog.sh` does with `$(cat prompt.txt)`.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;

pub const primary_model = "opencode/muse-ember-1.1-free";
pub const fallback_model = "opencode-go/subq-savant-1.4-free";

pub const VerdictKind = enum { auto_upgrade, needs_approval };

pub const Assessment = struct {
    kind: VerdictKind,
    reasons: []const []const u8,
    model_used: []const u8,
};

const VerdictJson = struct {
    verdict: []const u8,
    reasons: []const []const u8 = &.{},
};

/// Parses and validates a verdict JSON document. Unknown verdict strings
/// are an error: callers must fail closed to `needs_approval`.
pub fn parseVerdict(allocator: Allocator, bytes: []const u8) !VerdictKind {
    const parsed = std.json.parseFromSlice(VerdictJson, allocator, bytes, .{}) catch
        return error.InvalidVerdictJson;
    defer parsed.deinit();
    if (mem.eql(u8, parsed.value.verdict, "AUTO_UPGRADE")) return .auto_upgrade;
    if (mem.eql(u8, parsed.value.verdict, "NEEDS_APPROVAL")) return .needs_approval;
    return error.UnknownVerdict;
}

/// Runs the assessment model(s) until one produces a parseable verdict
/// file at `decision_path`. `prompt` is passed verbatim as the
/// `opencode run` argument. Stdout/stderr are inherited (systemd journal).
pub fn assess(
    allocator: Allocator,
    io: std.Io,
    prompt: []const u8,
    decision_path: []const u8,
    cwd: ?[]const u8,
) !Assessment {
    const models = [_][]const u8{ primary_model, fallback_model };
    for (models) |model| {
        std.Io.Dir.cwd().deleteFile(io, decision_path) catch {};
        const argv = [_][]const u8{
            "timeout",    "900s",
            "opencode",   "run",
            "--model",    model,
            "--archived", "--auto",
            "--title",    "Worker assessment",
            prompt,
        };
        var child = std.process.spawn(io, .{
            .argv = &argv,
            .cwd = if (cwd) |path| .{ .path = path } else .inherit,
            .stdin = .ignore,
        }) catch continue;
        const term = child.wait(io) catch continue;
        if (!term.success()) continue;
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, decision_path, allocator, .limited(64 * 1024)) catch continue;
        const kind = parseVerdict(allocator, bytes) catch continue;
        const parsed = std.json.parseFromSlice(VerdictJson, allocator, bytes, .{}) catch continue;
        // Leak-free enough for a short-lived worker process: keep reasons
        // alive for the caller by not deinitializing `parsed` here.
        return .{ .kind = kind, .reasons = parsed.value.reasons, .model_used = model };
    }
    return error.AssessmentUnavailable;
}

test "parseVerdict accepts only the two verdicts" {
    try std.testing.expectEqual(VerdictKind.auto_upgrade, try parseVerdict(std.testing.allocator, "{\"verdict\":\"AUTO_UPGRADE\",\"reasons\":[\"ok\"]}"));
    try std.testing.expectEqual(VerdictKind.needs_approval, try parseVerdict(std.testing.allocator, "{\"verdict\":\"NEEDS_APPROVAL\",\"reasons\":[]}"));
    try std.testing.expectError(error.UnknownVerdict, parseVerdict(std.testing.allocator, "{\"verdict\":\"SHIP_IT\"}"));
    try std.testing.expectError(error.InvalidVerdictJson, parseVerdict(std.testing.allocator, "not json"));
}
