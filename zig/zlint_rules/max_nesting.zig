//! ## What This Rule Does
//!
//! Flags control-flow nesting deeper than `max_depth` inside a function.
//! Off by default; enabled by `zlint.json`.

const std = @import("std");
const zlint = @import("zlint");

const Rule = zlint.linter.rule.Rule;
const NodeWrapper = zlint.linter.rule.NodeWrapper;
const LinterContext = zlint.linter.lint_context;
const Ast = zlint.Semantic.Ast;

const MaxNesting = @This();

max_depth: u32 = 4,
allow_tests: bool = true,

pub const meta: Rule.Meta = .{
    .name = "max-nesting",
    .category = .style,
    .default = .off,
};

fn isControl(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .if_simple, .@"if", .while_simple, .while_cont, .@"while", .for_simple, .@"for", .@"switch", .switch_comma, .@"catch" => true,
        else => false,
    };
}

/// `child` is the `else if` continuation of `parent`. The inner `if` is
/// `.if_simple` when it has no `else` of its own and `.@"if"` when it does.
fn isElseIf(ast: *const Ast, parent: Ast.Node.Index, child: Ast.Node.Index) bool {
    if (ast.fullIf(child) == null) return false;
    const info = ast.fullIf(parent) orelse return false;
    const else_expr = info.ast.else_expr.unwrap() orelse return false;
    return else_expr == child;
}

fn nestingDepth(ctx: *LinterContext, fn_node: Ast.Node.Index) u32 {
    const ast = ctx.ast();
    const links = ctx.links();
    var max: u32 = 0;

    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        if (!isControl(tag)) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));

        // Only control nodes whose nearest function ancestor is this function.
        var belongs = false;
        var ancestor = links.getParent(node);
        while (ancestor) |parent| {
            if (parent == fn_node) {
                belongs = true;
                break;
            }
            if (ast.nodeTag(parent) == .fn_decl) break;
            ancestor = links.getParent(parent);
        }
        if (!belongs) continue;

        var depth: u32 = 1;
        var child = node;
        ancestor = links.getParent(node);
        while (ancestor) |parent| {
            if (parent == fn_node) break;
            const parent_tag = ast.nodeTag(parent);
            if (isControl(parent_tag) and !isElseIf(ast, parent, child)) depth += 1;
            child = parent;
            ancestor = links.getParent(parent);
        }
        if (depth > max) max = depth;
    }
    return max;
}

pub fn runOnNode(self: *const MaxNesting, wrapper: NodeWrapper, ctx: *LinterContext) void {
    if (wrapper.node.tag != .fn_decl) return;
    if (self.allow_tests and zlint.linter.ast_utils.isInTest(ctx, wrapper.idx)) return;

    const ast = ctx.ast();
    const depth = nestingDepth(ctx, wrapper.idx);
    if (depth <= self.max_depth) return;

    var buf: [1]Ast.Node.Index = undefined;
    const proto = ast.fullFnProto(&buf, wrapper.idx) orelse return;
    const name_tok = proto.name_token orelse wrapper.node.main_token;
    ctx.report(ctx.diagnosticf(
        "function `{s}` has control-flow nesting {d} (max {d})",
        .{ ast.tokenSlice(name_tok), depth, self.max_depth },
        .{ctx.spanT(name_tok)},
    ));
}

pub fn rule(self: *MaxNesting) Rule {
    return Rule.init(self);
}

const support = @import("tests/max_nesting_support.zig");

test MaxNesting {
    const t = std.testing;

    const pass = &[_][:0]const u8{
        // A single `if` is depth one.
        \\fn single(a: u32) void {
        \\    if (a == 1) {}
        \\}
        \\
        ,
        // `else if` continues the chain: depth one with a final `else`.
        \\fn chain_else(a: u32) void {
        \\    if (a == 1) {} else if (a == 2) {} else {}
        \\}
        \\
        ,
        // `else if` with no final `else` parses as `.if_simple` inside the
        // outer `if`; it is still a continuation, not a deeper level.
        \\fn chain_no_else(a: u32) void {
        \\    if (a == 1) {} else if (a == 2) {}
        \\}
        \\
        ,
        // A longer chain that ends in an `if_simple`.
        \\fn long_chain(a: u32) void {
        \\    if (a == 1) {} else if (a == 2) {} else if (a == 3) {} else if (a == 4) {}
        \\}
        \\
        ,
        // Sibling statements do not nest.
        \\fn siblings(a: u32) void {
        \\    if (a == 1) {}
        \\    while (a > 5) {}
        \\}
        \\
        ,
        // A nested function's control flow belongs to that function.
        \\fn Wrap(comptime T: type) type {
        \\    _ = T;
        \\    return struct {
        \\        fn inner(a: u32) void {
        \\            if (a == 1) {}
        \\        }
        \\    };
        \\}
        \\
        ,
    };

    for (pass) |source| {
        var rule_impl = MaxNesting{ .max_depth = 1 };
        try support.expectPass(t.allocator, rule_impl.rule(), source);
    }

    const fail = [_]struct { source: [:0]const u8, count: usize }{
        // An `if` inside an `if` is depth two.
        .{
            .source =
            \\fn nested(a: u32, b: u32) void {
            \\    if (a == 1) {
            \\        if (b == 1) {}
            \\    }
            \\}
            \\
            ,
            .count = 1,
        },
        // A block in `else` is a real nesting level, unlike `else if`.
        .{
            .source =
            \\fn else_block(a: u32, b: u32) void {
            \\    if (a == 1) {} else {
            \\        if (b == 1) {}
            \\    }
            \\}
            \\
            ,
            .count = 1,
        },
        // An `else if` chain inside another `if` still counts the outer level.
        .{
            .source =
            \\fn chain_inside(a: u32, b: u32) void {
            \\    if (a == 1) {
            \\        if (b == 1) {} else if (b == 2) {}
            \\    }
            \\}
            \\
            ,
            .count = 1,
        },
        // A loop inside an `else if` body is depth two.
        .{
            .source =
            \\fn loop_in_chain(a: u32) void {
            \\    if (a == 1) {} else if (a == 2) {
            \\        while (a > 0) : (a -= 1) {}
            \\    }
            \\}
            \\
            ,
            .count = 1,
        },
    };

    for (fail) |case| {
        var rule_impl = MaxNesting{ .max_depth = 1 };
        try support.expectFailCount(t.allocator, rule_impl.rule(), case.source, case.count);
    }
}
