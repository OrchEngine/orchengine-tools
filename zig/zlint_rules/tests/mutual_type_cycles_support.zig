//! Snapshot-free helpers for testing the mutual-type-cycles rule.

const std = @import("std");
const zlint = @import("zlint");

const Diagnostic = zlint.linter.lint_context.Diagnostic;

pub fn expectPass(
    allocator: std.mem.Allocator,
    rule: zlint.lint.Rule,
    source_text: [:0]const u8,
) !void {
    const diagnostics = try run(allocator, rule, source_text);
    if (diagnostics) |list| {
        deinit(allocator, list);
        return error.ExpectedPass;
    }
}

pub fn expectFailCount(
    allocator: std.mem.Allocator,
    rule: zlint.lint.Rule,
    source_text: [:0]const u8,
    expected: usize,
) !void {
    const diagnostics = try run(allocator, rule, source_text);
    if (diagnostics == null) {
        std.debug.print("Expected a diagnostic, got none for:\n{s}\n", .{source_text});
        return error.ExpectedFailure;
    }
    const list = diagnostics.?;
    defer deinit(allocator, list);

    if (list.items.len != expected) {
        std.debug.print(
            "Expected {d} diagnostics, got {d} for:\n{s}\n",
            .{ expected, list.items.len, source_text },
        );
        return error.UnexpectedDiagnosticCount;
    }
}

/// Expects exactly `expected.len` diagnostics, and each expected type name to
/// appear in backticks in one of them. Report order follows the cycle search,
/// so it is not checked.
pub fn expectFailNames(
    allocator: std.mem.Allocator,
    rule: zlint.lint.Rule,
    source_text: [:0]const u8,
    expected: []const []const u8,
) !void {
    const diagnostics = try run(allocator, rule, source_text);
    if (diagnostics == null) {
        std.debug.print("Expected a diagnostic, got none for:\n{s}\n", .{source_text});
        return error.ExpectedFailure;
    }
    const list = diagnostics.?;
    defer deinit(allocator, list);

    if (list.items.len != expected.len) {
        std.debug.print(
            "Expected {d} diagnostics, got {d} for:\n{s}\n",
            .{ expected.len, list.items.len, source_text },
        );
        return error.UnexpectedDiagnosticCount;
    }
    for (expected) |name| {
        var quoted_buf: [128]u8 = undefined;
        const quoted = try std.fmt.bufPrint(&quoted_buf, "`{s}`", .{name});
        const found = for (list.items) |diagnostic| {
            if (std.mem.find(u8, diagnostic.err.message.borrow(), quoted) != null) break true;
        } else false;
        if (!found) {
            std.debug.print("Expected a diagnostic naming `{s}` for:\n{s}\n", .{ name, source_text });
            for (list.items) |diagnostic| std.debug.print("  got: {s}\n", .{diagnostic.err.message.borrow()});
            return error.UnexpectedMessage;
        }
    }
}

fn run(
    allocator: std.mem.Allocator,
    rule: zlint.lint.Rule,
    source_text: [:0]const u8,
) !?Diagnostic.List {
    var source = try zlint.Source.fromString(
        allocator,
        try allocator.dupeSentinel(u8, source_text, 0),
        try allocator.dupe(u8, "test.zig"),
    );
    defer source.deinit();

    var builder = zlint.Semantic.Builder.init(allocator);
    defer builder.deinit();
    builder.withSource(&source);

    var result = try builder.build(source.text());
    defer result.deinit();
    if (result.hasErrors()) return error.AnalysisFailed;

    var linter = zlint.lint.Linter.initEmpty(allocator);
    defer linter.deinit();
    try linter.registerRule(.err, rule);

    var diagnostics: ?Diagnostic.List = null;
    linter.runOnSource(std.testing.io, &result.value, &source, &diagnostics) catch |err| {
        if (err != error.LintingFailed) return err;
    };
    return diagnostics;
}

fn deinit(allocator: std.mem.Allocator, list: Diagnostic.List) void {
    var owned = list;
    for (owned.items) |*diagnostic| diagnostic.deinit(allocator);
    owned.deinit();
}
