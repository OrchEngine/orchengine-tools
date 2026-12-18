//! Snapshot-free helpers for the max-file-imports rule tests.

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
    if (diagnostics == null) return error.ExpectedFailure;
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

pub fn run(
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

pub fn deinit(allocator: std.mem.Allocator, list: Diagnostic.List) void {
    var owned = list;
    for (owned.items) |*diagnostic| diagnostic.deinit(allocator);
    owned.deinit();
}

/// Runs the rule and expects exactly one diagnostic whose message contains
/// `needle`.
pub fn expectOneMessage(
    allocator: std.mem.Allocator,
    rule: zlint.lint.Rule,
    source_text: [:0]const u8,
    needle: []const u8,
) !void {
    const diagnostics = try run(allocator, rule, source_text);
    if (diagnostics == null) return error.ExpectedFailure;
    const list = diagnostics.?;
    defer deinit(allocator, list);

    if (list.items.len != 1) {
        std.debug.print(
            "Expected 1 diagnostic, got {d} for:\n{s}\n",
            .{ list.items.len, source_text },
        );
        return error.UnexpectedDiagnosticCount;
    }
    if (std.mem.find(u8, list.items[0].err.message.borrow(), needle) == null) {
        std.debug.print(
            "Message `{s}` does not contain `{s}`\n",
            .{ list.items[0].err.message.borrow(), needle },
        );
        return error.UnexpectedMessage;
    }
}

/// One `const iN = @import("fileN.zig");` line per entry in `count`.
/// Caller frees.
pub fn distinctFileImports(allocator: std.mem.Allocator, count: usize) ![:0]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    for (0..count) |i| try out.writer.print("const i{d} = @import(\"file{d}.zig\");\n", .{ i, i });
    return out.toOwnedSliceSentinel(0);
}
