//! ## What This Rule Does
//!
//! Approximates cyclomatic complexity by counting decision keywords in a
//! function body. Off by default; enabled by `zlint.json`.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const zlint = @import("zlint");

const Rule = zlint.linter.rule.Rule;
const NodeWrapper = zlint.linter.rule.NodeWrapper;
const LinterContext = zlint.linter.lint_context;
const Ast = zlint.Semantic.Ast;

const MaxComplexity = @This();

max_complexity: u32 = 20,
allow_tests: bool = true,

pub const meta: Rule.Meta = .{
    .name = "max-complexity",
    .category = .style,
    .default = .off,
};

pub fn runOnNode(self: *const MaxComplexity, wrapper: NodeWrapper, ctx: *LinterContext) void {
    if (wrapper.node.tag != .fn_decl) return;
    if (self.allow_tests and zlint.linter.ast_utils.isInTest(ctx, wrapper.idx)) return;

    const ast = ctx.ast();
    var nested: std.ArrayList(TokenRange) = .empty;
    defer nested.deinit(ctx.gpa);
    // On allocation failure the scan falls back to the whole function.
    collectNestedFns(ctx, wrapper.idx, &nested) catch nested.clearRetainingCapacity();

    const first = ast.firstToken(wrapper.idx);
    const last = ast.lastToken(wrapper.idx);
    var complexity: u32 = 1;
    var tok = first;
    while (tok <= last) : (tok += 1) {
        if (nestedEnd(nested.items, tok)) |end| {
            tok = end;
            continue;
        }
        switch (ast.tokenTag(tok)) {
            .keyword_if, .keyword_while, .keyword_for, .keyword_switch, .keyword_catch, .keyword_orelse, .keyword_and, .keyword_or => complexity += 1,
            else => {},
        }
    }
    if (complexity <= self.max_complexity) return;

    var buf: [1]Ast.Node.Index = undefined;
    const proto = ast.fullFnProto(&buf, wrapper.idx) orelse return;
    const name_tok = proto.name_token orelse wrapper.node.main_token;
    ctx.report(ctx.diagnosticf(
        "function `{s}` has cyclomatic complexity {d} (max {d})",
        .{ ast.tokenSlice(name_tok), complexity, self.max_complexity },
        .{ctx.spanT(name_tok)},
    ));
}

const TokenRange = struct { first: Ast.TokenIndex, last: Ast.TokenIndex };

/// Token ranges of the functions declared inside `outer`, such as methods of a
/// struct returned from a generic function. Their branches belong to those
/// functions, not to `outer`.
fn collectNestedFns(
    ctx: *LinterContext,
    outer: Ast.Node.Index,
    ranges: *std.ArrayList(TokenRange),
) Allocator.Error!void {
    const ast = ctx.ast();
    const outer_first = ast.firstToken(outer);
    const outer_last = ast.lastToken(outer);
    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        if (tag != .fn_decl) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        if (node == outer) continue;
        const first = ast.firstToken(node);
        const last = ast.lastToken(node);
        if (first < outer_first or last > outer_last) continue;
        try ranges.append(ctx.gpa, .{ .first = first, .last = last });
    }
}

/// The last token of the nested function containing `tok`, if any.
fn nestedEnd(ranges: []const TokenRange, tok: Ast.TokenIndex) ?Ast.TokenIndex {
    for (ranges) |range| {
        if (tok >= range.first and tok <= range.last) return range.last;
    }
    return null;
}

pub fn rule(self: *MaxComplexity) Rule {
    return Rule.init(self);
}

const support = @import("tests/max_complexity_support.zig");

test MaxComplexity {
    const t = std.testing;

    const pass = &[_][:0]const u8{
        // Complexity two at the limit.
        \\fn limit(a: u32) void {
        \\    if (a == 1) {}
        \\}
        \\
        ,
        // A generic wrapper: the methods of the returned struct count against
        // the methods, not against `Wrap`. Each method has complexity two, so
        // summing them into `Wrap` would give three.
        \\fn Wrap(comptime T: type) type {
        \\    _ = T;
        \\    return struct {
        \\        pub fn a(x: u32) void {
        \\            if (x == 1) {}
        \\        }
        \\        pub fn b(x: u32) void {
        \\            if (x == 2) {}
        \\        }
        \\    };
        \\}
        \\
        ,
        // A local type inside a function does not add to the function.
        \\fn outer(a: u32) void {
        \\    const S = struct {
        \\        fn inner(x: u32) void {
        \\            if (x == 1) {}
        \\        }
        \\    };
        \\    _ = S;
        \\    if (a == 1) {}
        \\}
        \\
        ,
    };

    for (pass) |source| {
        var rule_impl = MaxComplexity{ .max_complexity = 2 };
        try support.expectPass(t.allocator, rule_impl.rule(), source);
    }

    const fail = [_]struct { source: [:0]const u8, count: usize }{
        // Complexity three: two `if`s plus the base path.
        .{
            .source =
            \\fn busy(a: u32) void {
            \\    if (a == 1) {}
            \\    if (a == 2) {}
            \\}
            \\
            ,
            .count = 1,
        },
        // Boolean operators count.
        .{
            .source =
            \\fn bools(a: u32) bool {
            \\    return a == 1 or a == 2 or a == 3;
            \\}
            \\
            ,
            .count = 1,
        },
        // Only the nested method is complex; the wrapper is not reported.
        .{
            .source =
            \\fn Wrap(comptime T: type) type {
            \\    _ = T;
            \\    return struct {
            \\        pub fn a(x: u32) void {
            \\            if (x == 1 or x == 2) {}
            \\        }
            \\    };
            \\}
            \\
            ,
            .count = 1,
        },
        // The enclosing function's own branches still count next to a nested
        // function: `outer` has complexity three on its own.
        .{
            .source =
            \\fn outer(a: u32) void {
            \\    const S = struct {
            \\        fn inner() void {}
            \\    };
            \\    _ = S;
            \\    if (a == 1) {}
            \\    if (a == 2) {}
            \\}
            \\
            ,
            .count = 1,
        },
    };

    for (fail) |case| {
        var rule_impl = MaxComplexity{ .max_complexity = 2 };
        try support.expectFailCount(t.allocator, rule_impl.rule(), case.source, case.count);
    }
}
