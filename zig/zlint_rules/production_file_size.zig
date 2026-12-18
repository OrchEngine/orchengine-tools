//! ## What This Rule Does
//!
//! Reports production files larger than `max_lines` non-blank, non-comment
//! lines outside `test` blocks. Advisory; off by default.

const std = @import("std");
const mem = std.mem;
const zlint = @import("zlint");

const Rule = zlint.linter.rule.Rule;
const LinterContext = zlint.linter.lint_context;
const Ast = zlint.Semantic.Ast;

const ProductionFileSize = @This();

max_lines: u32 = 500,

pub const meta: Rule.Meta = .{
    .name = "production-file-size",
    .category = .style,
    .default = .off,
};

pub fn runOnce(self: *const ProductionFileSize, ctx: *LinterContext) void {
    const ast = ctx.ast();
    const source = ctx.source.text();

    var test_ranges: std.ArrayList(struct { start: u32, end: u32 }) = .empty;
    defer test_ranges.deinit(ctx.gpa);
    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        if (tag != .test_decl) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        const span = ctx.semantic.nodeSpan(node);
        // An indented `test` starts after its line start; count its header
        // line as test code too.
        const start = lineStartIfIndent(source, span.start);
        test_ranges.append(ctx.gpa, .{ .start = start, .end = span.end }) catch return;
    }

    var prod_lines: u32 = 0;
    var offset: u32 = 0;
    var lines = mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const line_start = offset;
        const line_end = offset + @as(u32, @intCast(line.len));
        offset = line_end + 1;

        var in_test = false;
        for (test_ranges.items) |range| {
            if (line_start >= range.start and line_start < range.end) {
                in_test = true;
                break;
            }
        }
        if (in_test) continue;

        const trimmed = mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (mem.startsWith(u8, trimmed, "//")) continue;
        prod_lines += 1;
    }

    if (prod_lines <= self.max_lines) return;
    ctx.report(ctx.diagnosticf(
        "production file has {d} lines (max {d})",
        .{ prod_lines, self.max_lines },
        .{ctx.spanT(0)},
    ));
}

/// The start of the line containing `offset` when only whitespace precedes
/// `offset` on that line, else `offset`.
fn lineStartIfIndent(source: []const u8, offset: u32) u32 {
    var start: u32 = offset;
    while (start > 0) : (start -= 1) {
        switch (source[start - 1]) {
            '\n' => return start,
            ' ', '\t' => {},
            else => return offset,
        }
    }
    return 0;
}

pub fn rule(self: *ProductionFileSize) Rule {
    return Rule.init(self);
}

const support = @import("tests/production_file_size_support.zig");

test ProductionFileSize {
    const t = std.testing;

    // Two production lines (the struct braces), then a nested test.
    const nested_test =
        \\const S = struct {
        \\    test "a" {
        \\        _ = 1;
        \\    }
        \\};
        \\
    ;

    // The header, body and closing brace of the test are not production code.
    var at_limit = ProductionFileSize{ .max_lines = 2 };
    try support.expectPass(t.allocator, at_limit.rule(), nested_test);

    var below_limit = ProductionFileSize{ .max_lines = 1 };
    try support.expectFailCount(t.allocator, below_limit.rule(), nested_test, 1);

    // A top-level test is excluded as well.
    const top_test =
        \\const a = 1;
        \\test "a" {
        \\    _ = a;
        \\}
        \\
    ;
    var one_line = ProductionFileSize{ .max_lines = 1 };
    try support.expectPass(t.allocator, one_line.rule(), top_test);

    // Production lines still count; blank and comment lines do not.
    const production =
        \\const a = 1;
        \\
        \\// Comment.
        \\const b = 2;
        \\const c = 3;
        \\
    ;
    var three = ProductionFileSize{ .max_lines = 3 };
    try support.expectPass(t.allocator, three.rule(), production);
    var two = ProductionFileSize{ .max_lines = 2 };
    try support.expectFailCount(t.allocator, two.rule(), production, 1);

    // Code before a `test` on the same line stays production code.
    const same_line =
        \\const a = 1; test "a" {}
        \\const b = 2;
        \\
    ;
    var same = ProductionFileSize{ .max_lines = 1 };
    try support.expectFailCount(t.allocator, same.rule(), same_line, 1);
}
