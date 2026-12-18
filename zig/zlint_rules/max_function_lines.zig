//! ## What This Rule Does
//!
//! Flags functions longer than `max_lines` source lines.
//!
//! This is a zdepends fork rule. It is off by default and enabled by the
//! project's `zlint.json`.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const zlint = @import("zlint");

const Rule = zlint.linter.rule.Rule;
const NodeWrapper = zlint.linter.rule.NodeWrapper;
const LinterContext = zlint.linter.lint_context;
const Ast = zlint.Semantic.Ast;

const MaxFunctionLines = @This();

max_lines: u32 = 60,
allow_tests: bool = true,

pub const meta: Rule.Meta = .{
    .name = "max-function-lines",
    .category = .style,
    .default = .off,
};

pub fn runOnNode(self: *const MaxFunctionLines, wrapper: NodeWrapper, ctx: *LinterContext) void {
    if (wrapper.node.tag != .fn_decl) return;
    if (self.allow_tests and zlint.linter.ast_utils.isInTest(ctx, wrapper.idx)) return;

    const ast = ctx.ast();
    const span = ctx.semantic.nodeSpan(wrapper.idx);
    const text = ctx.source.text()[span.start..span.end];
    var nested: std.ArrayList(ByteRange) = .empty;
    defer nested.deinit(ctx.gpa);
    // On allocation failure the scan falls back to the whole function.
    collectNestedFns(ctx, wrapper.idx, span.start, &nested) catch nested.clearRetainingCapacity();
    const lines = countOwnLines(text, nested.items);
    if (lines <= self.max_lines) return;

    var buf: [1]zlint.Semantic.Ast.Node.Index = undefined;
    const proto = ast.fullFnProto(&buf, wrapper.idx) orelse return;
    const name_tok = proto.name_token orelse wrapper.node.main_token;
    ctx.report(ctx.diagnosticf(
        "function `{s}` is {d} lines long (max {d})",
        .{ ast.tokenSlice(name_tok), lines, self.max_lines },
        .{ctx.spanT(name_tok)},
    ));
}

/// Byte offsets into the function text, end exclusive.
const ByteRange = struct { start: usize, end: usize };

/// Byte ranges, relative to the start of `outer`, of the functions declared
/// inside it, such as methods of a struct returned from a generic function.
/// Their lines belong to those functions, which are measured on their own.
/// A doc comment above a nested function is part of its range.
fn collectNestedFns(
    ctx: *LinterContext,
    outer: Ast.Node.Index,
    outer_start: usize,
    ranges: *std.ArrayList(ByteRange),
) Allocator.Error!void {
    const ast = ctx.ast();
    const outer_first = ast.firstToken(outer);
    const outer_last = ast.lastToken(outer);
    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        if (tag != .fn_decl) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        if (node == outer) continue;
        var first = ast.firstToken(node);
        const last = ast.lastToken(node);
        if (first < outer_first or last > outer_last) continue;
        while (first > outer_first and ast.tokenTag(first - 1) == .doc_comment) first -= 1;
        try ranges.append(ctx.gpa, .{
            .start = ast.tokenStart(first) - outer_start,
            .end = ast.tokenStart(last) + ast.tokenSlice(last).len - outer_start,
        });
    }
}

/// Number of lines in `text` that are not part of a nested function. A line
/// belongs to a nested function when its first non-blank byte (or, for a
/// blank line, its line break) lies inside the nested function's range.
fn countOwnLines(text: []const u8, nested: []const ByteRange) u32 {
    var count: u32 = 0;
    var it = mem.splitScalar(u8, text, '\n');
    var offset: usize = 0;
    while (it.next()) |line| : (offset += line.len + 1) {
        const lead = mem.findNone(u8, line, " \t\r") orelse line.len;
        const pos = offset + lead;
        const covered = for (nested) |range| {
            if (pos >= range.start and pos < range.end) break true;
        } else false;
        if (!covered) count += 1;
    }
    return count;
}

pub fn rule(self: *MaxFunctionLines) Rule {
    return Rule.init(self);
}

const support = @import("tests/max_function_lines_support.zig");

test MaxFunctionLines {
    const t = std.testing;

    // The documented semantics are "longer than max_lines": exactly at the
    // threshold passes, one more line fires.
    {
        var rule_impl = MaxFunctionLines{ .max_lines = 5 };
        const at = try support.functionWithBodyLines(t.allocator, "f", 3);
        defer t.allocator.free(at);
        try support.expectPass(t.allocator, rule_impl.rule(), at);

        const over = try support.functionWithBodyLines(t.allocator, "f", 4);
        defer t.allocator.free(over);
        try support.expectOneMessage(t.allocator, rule_impl.rule(), over, "function `f` is 6 lines long (max 5)");
    }

    // A one-line function is one line; max_lines = 0 flags everything.
    {
        var rule_impl = MaxFunctionLines{ .max_lines = 1 };
        try support.expectPass(t.allocator, rule_impl.rule(), "fn f() void {}\n");
        var zero = MaxFunctionLines{ .max_lines = 0 };
        try support.expectOneMessage(t.allocator, zero.rule(), "fn f() void {}\n", "is 1 lines long (max 0)");
    }

    // Defaults: 60 lines passes, 61 fires.
    {
        var rule_impl = MaxFunctionLines{};
        const at = try support.functionWithBodyLines(t.allocator, "f", 58);
        defer t.allocator.free(at);
        try support.expectPass(t.allocator, rule_impl.rule(), at);
        const over = try support.functionWithBodyLines(t.allocator, "f", 59);
        defer t.allocator.free(over);
        try support.expectFailCount(t.allocator, rule_impl.rule(), over, 1);
    }

    // A multiline signature counts toward the length.
    {
        const source =
            \\fn f(
            \\    a: u8,
            \\    b: u8,
            \\) void {
            \\    _ = a;
            \\    _ = b;
            \\}
            \\
        ;
        var at = MaxFunctionLines{ .max_lines = 7 };
        try support.expectPass(t.allocator, at.rule(), source);
        var under = MaxFunctionLines{ .max_lines = 6 };
        try support.expectOneMessage(t.allocator, under.rule(), source, "is 7 lines long (max 6)");
    }

    // Blank lines and comments inside the body count: the rule measures
    // source lines, not statements.
    {
        const source =
            \\fn f() void {
            \\    // comment
            \\
            \\    _ = 0;
            \\}
            \\
        ;
        var at = MaxFunctionLines{ .max_lines = 5 };
        try support.expectPass(t.allocator, at.rule(), source);
        var under = MaxFunctionLines{ .max_lines = 4 };
        try support.expectFailCount(t.allocator, under.rule(), source, 1);
    }

    // Methods inside structs are measured; the diagnostic names the method.
    {
        const source =
            \\const S = struct {
            \\    pub fn long(self: S) void {
            \\        _ = self;
            \\        _ = 0;
            \\        _ = 1;
            \\    }
            \\    fn short() void {}
            \\};
            \\
        ;
        var rule_impl = MaxFunctionLines{ .max_lines = 3 };
        try support.expectOneMessage(t.allocator, rule_impl.rule(), source, "function `long` is 5 lines long");
    }

    // A generic type function is measured without the methods it contains;
    // each method is measured on its own. `List` has five own lines and
    // `first` has three.
    {
        const source =
            \\fn List(comptime T: type) type {
            \\    return struct {
            \\        items: []T,
            \\        fn first(self: @This()) T {
            \\            return self.items[0];
            \\        }
            \\    };
            \\}
            \\
        ;
        var both = MaxFunctionLines{ .max_lines = 2 };
        try support.expectFailCount(t.allocator, both.rule(), source, 2);
        var outer_only = MaxFunctionLines{ .max_lines = 4 };
        try support.expectOneMessage(t.allocator, outer_only.rule(), source, "function `List` is 5 lines long");
        var neither = MaxFunctionLines{ .max_lines = 5 };
        try support.expectPass(t.allocator, neither.rule(), source);
    }

    // Many short methods never add up to a long generic wrapper, and a doc
    // comment above a method belongs to the method.
    {
        const source =
            \\fn Wrap(comptime T: type) type {
            \\    return struct {
            \\        /// Doc comment.
            \\        pub fn a() T {
            \\            return 0;
            \\        }
            \\
            \\        pub fn b() T {
            \\            return 1;
            \\        }
            \\    };
            \\}
            \\
        ;
        var rule_impl = MaxFunctionLines{ .max_lines = 5 };
        try support.expectPass(t.allocator, rule_impl.rule(), source);
        var tight = MaxFunctionLines{ .max_lines = 4 };
        try support.expectOneMessage(t.allocator, tight.rule(), source, "function `Wrap` is 5 lines long (max 4)");
    }

    // A local type inside a function does not add its methods to the function.
    {
        const source =
            \\fn outer() void {
            \\    const S = struct {
            \\        fn inner() void {
            \\            _ = 0;
            \\            _ = 1;
            \\        }
            \\    };
            \\    _ = S;
            \\}
            \\
        ;
        var rule_impl = MaxFunctionLines{ .max_lines = 5 };
        try support.expectPass(t.allocator, rule_impl.rule(), source);
    }

    // Prototypes without a body (extern declarations, function types) are
    // not fn_decl nodes and are never measured.
    {
        const source =
            \\extern fn c_call(
            \\    a: u8,
            \\    b: u8,
            \\    c: u8,
            \\) void;
            \\const Cb = *const fn (
            \\    a: u8,
            \\    b: u8,
            \\) void;
            \\
        ;
        var rule_impl = MaxFunctionLines{ .max_lines = 1 };
        try support.expectPass(t.allocator, rule_impl.rule(), source);
    }

    // allow_tests: functions declared inside a test block are skipped by
    // default and measured when allow_tests is off.
    {
        const inner = try support.functionWithBodyLines(t.allocator, "helper", 4);
        defer t.allocator.free(inner);
        const source = try support.inTestBlock(t.allocator, inner);
        defer t.allocator.free(source);

        var allowed = MaxFunctionLines{ .max_lines = 3 };
        try support.expectPass(t.allocator, allowed.rule(), source);
        var strict = MaxFunctionLines{ .max_lines = 3, .allow_tests = false };
        try support.expectOneMessage(t.allocator, strict.rule(), source, "function `helper`");
    }

    // A test block is a test_decl, not a function: a long test body never
    // fires, whatever allow_tests says.
    {
        const source =
            \\test "long" {
            \\    _ = 0;
            \\    _ = 1;
            \\    _ = 2;
            \\    _ = 3;
            \\}
            \\
        ;
        var strict = MaxFunctionLines{ .max_lines = 1, .allow_tests = false };
        try support.expectPass(t.allocator, strict.rule(), source);
    }

    // Methods of a struct declared inside a test are test code too.
    {
        const source =
            \\test "t" {
            \\    const S = struct {
            \\        fn long() void {
            \\            _ = 0;
            \\            _ = 1;
            \\        }
            \\    };
            \\    _ = S;
            \\}
            \\
        ;
        var allowed = MaxFunctionLines{ .max_lines = 2 };
        try support.expectPass(t.allocator, allowed.rule(), source);
        var strict = MaxFunctionLines{ .max_lines = 2, .allow_tests = false };
        try support.expectFailCount(t.allocator, strict.rule(), source, 1);
    }

    // Production functions next to a test are still measured.
    {
        const long = try support.functionWithBodyLines(t.allocator, "prod", 4);
        defer t.allocator.free(long);
        const source = try mem.concatWithSentinel(t.allocator, u8, &.{ long, "test \"t\" {}\n" }, 0);
        defer t.allocator.free(source);
        var rule_impl = MaxFunctionLines{ .max_lines = 3 };
        try support.expectOneMessage(t.allocator, rule_impl.rule(), source, "function `prod`");
    }
}
