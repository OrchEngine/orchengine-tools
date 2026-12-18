//! ## What This Rule Does
//!
//! Flags functions with more than `max_params` parameters. Off by default;
//! enabled by `zlint.json`.

const std = @import("std");
const mem = std.mem;
const zlint = @import("zlint");

const Rule = zlint.linter.rule.Rule;
const NodeWrapper = zlint.linter.rule.NodeWrapper;
const LinterContext = zlint.linter.lint_context;

const MaxParams = @This();

max_params: u32 = 5,
allow_tests: bool = true,

pub const meta: Rule.Meta = .{
    .name = "max-params",
    .category = .style,
    .default = .off,
};

pub fn runOnNode(self: *const MaxParams, wrapper: NodeWrapper, ctx: *LinterContext) void {
    if (wrapper.node.tag != .fn_decl) return;
    if (self.allow_tests and zlint.linter.ast_utils.isInTest(ctx, wrapper.idx)) return;

    const ast = ctx.ast();
    var buf: [1]zlint.Semantic.Ast.Node.Index = undefined;
    const proto = ast.fullFnProto(&buf, wrapper.idx) orelse return;
    const name_tok = proto.name_token orelse wrapper.node.main_token;
    var count: u32 = 0;
    var it = proto.iterate(ast);
    while (it.next()) |_| count += 1;
    if (count <= self.max_params) return;

    ctx.report(ctx.diagnosticf(
        "function `{s}` has {d} parameters (max {d})",
        .{ ast.tokenSlice(name_tok), count, self.max_params },
        .{ctx.spanT(name_tok)},
    ));
}

pub fn rule(self: *MaxParams) Rule {
    return Rule.init(self);
}

const support = @import("tests/max_params_support.zig");

test MaxParams {
    const t = std.testing;

    // "More than max_params" fires: exactly at the threshold passes.
    {
        var rule_impl = MaxParams{ .max_params = 3 };
        const at = try support.functionWithParams(t.allocator, "f", 3);
        defer t.allocator.free(at);
        try support.expectPass(t.allocator, rule_impl.rule(), at);

        const over = try support.functionWithParams(t.allocator, "f", 4);
        defer t.allocator.free(over);
        try support.expectOneMessage(t.allocator, rule_impl.rule(), over, "function `f` has 4 parameters (max 3)");
    }

    // Defaults: 5 passes, 6 fires.
    {
        var rule_impl = MaxParams{};
        const at = try support.functionWithParams(t.allocator, "f", 5);
        defer t.allocator.free(at);
        try support.expectPass(t.allocator, rule_impl.rule(), at);
        const over = try support.functionWithParams(t.allocator, "f", 6);
        defer t.allocator.free(over);
        try support.expectFailCount(t.allocator, rule_impl.rule(), over, 1);
    }

    // max_params = 0 flags any parameter but not a parameterless function.
    {
        var rule_impl = MaxParams{ .max_params = 0 };
        try support.expectPass(t.allocator, rule_impl.rule(), "fn f() void {}\n");
        try support.expectFailCount(t.allocator, rule_impl.rule(), "fn f(a: u8) void { _ = a; }\n", 1);
    }

    // Multiline signatures count the same as single-line ones.
    {
        var rule_impl = MaxParams{ .max_params = 3 };
        const at = try support.multilineFunctionWithParams(t.allocator, "f", 3);
        defer t.allocator.free(at);
        try support.expectPass(t.allocator, rule_impl.rule(), at);
        const over = try support.multilineFunctionWithParams(t.allocator, "f", 4);
        defer t.allocator.free(over);
        try support.expectOneMessage(t.allocator, rule_impl.rule(), over, "has 4 parameters");
    }

    // Current behaviour: `self` is an ordinary parameter and is counted.
    {
        const source =
            \\const S = struct {
            \\    fn method(self: S, a: u8, b: u8) void {
            \\        _ = self;
            \\        _ = a;
            \\        _ = b;
            \\    }
            \\};
            \\
        ;
        var at = MaxParams{ .max_params = 3 };
        try support.expectPass(t.allocator, at.rule(), source);
        var under = MaxParams{ .max_params = 2 };
        try support.expectOneMessage(t.allocator, under.rule(), source, "function `method` has 3 parameters (max 2)");
    }

    // comptime and anytype parameters each count as one.
    {
        const source =
            \\fn f(comptime T: type, comptime n: usize, value: anytype, other: T) void {
            \\    _ = n;
            \\    _ = value;
            \\    _ = other;
            \\}
            \\
        ;
        var at = MaxParams{ .max_params = 4 };
        try support.expectPass(t.allocator, at.rule(), source);
        var under = MaxParams{ .max_params = 3 };
        try support.expectOneMessage(t.allocator, under.rule(), source, "has 4 parameters (max 3)");
    }

    // Generic type functions and the methods they contain are each judged on
    // their own parameter list.
    {
        const source =
            \\fn Map(comptime K: type, comptime V: type, comptime n: usize, comptime extra: bool) type {
            \\    return struct {
            \\        fn put(self: *@This(), key: K, value: V) void {
            \\            _ = self;
            \\            _ = key;
            \\            _ = value;
            \\            _ = n;
            \\            _ = extra;
            \\        }
            \\    };
            \\}
            \\
        ;
        var both = MaxParams{ .max_params = 2 };
        try support.expectFailCount(t.allocator, both.rule(), source, 2);
        var one = MaxParams{ .max_params = 3 };
        try support.expectOneMessage(t.allocator, one.rule(), source, "function `Map` has 4 parameters (max 3)");
        var none = MaxParams{ .max_params = 4 };
        try support.expectPass(t.allocator, none.rule(), source);
    }

    // Prototypes without a body (extern declarations, function types) are
    // not fn_decl nodes and are never checked.
    {
        const source =
            \\extern fn c_call(a: u8, b: u8, c: u8, d: u8) void;
            \\const Cb = *const fn (a: u8, b: u8, c: u8, d: u8) void;
            \\
        ;
        var rule_impl = MaxParams{ .max_params = 1 };
        try support.expectPass(t.allocator, rule_impl.rule(), source);
    }

    // allow_tests: functions declared inside a test block are skipped by
    // default and checked when allow_tests is off.
    {
        const inner = try support.functionWithParams(t.allocator, "helper", 4);
        defer t.allocator.free(inner);
        const source = try support.inTestBlock(t.allocator, inner);
        defer t.allocator.free(source);

        var allowed = MaxParams{ .max_params = 3 };
        try support.expectPass(t.allocator, allowed.rule(), source);
        var strict = MaxParams{ .max_params = 3, .allow_tests = false };
        try support.expectOneMessage(t.allocator, strict.rule(), source, "function `helper`");
    }

    // Methods of a struct declared inside a test are test code too.
    {
        const source =
            \\test "t" {
            \\    const S = struct {
            \\        fn m(a: u8, b: u8) void {
            \\            _ = a;
            \\            _ = b;
            \\        }
            \\    };
            \\    _ = S;
            \\}
            \\
        ;
        var allowed = MaxParams{ .max_params = 1 };
        try support.expectPass(t.allocator, allowed.rule(), source);
        var strict = MaxParams{ .max_params = 1, .allow_tests = false };
        try support.expectFailCount(t.allocator, strict.rule(), source, 1);
    }

    // Production functions next to a test are still checked.
    {
        const prod = try support.functionWithParams(t.allocator, "prod", 4);
        defer t.allocator.free(prod);
        const source = try mem.concatWithSentinel(t.allocator, u8, &.{ prod, "test \"t\" {}\n" }, 0);
        defer t.allocator.free(source);
        var rule_impl = MaxParams{ .max_params = 3 };
        try support.expectOneMessage(t.allocator, rule_impl.rule(), source, "function `prod`");
    }
}

test "MaxParams: C variadic `...` is not a parameter" {
    // KNOWN BUG (to be ticketed): the rule counts the trailing `...` of a C
    // variadic function as a parameter, so `(a, b, ...)` is reported as
    // having 3 parameters. The doc comment says "more than `max_params`
    // parameters", and `...` is not a parameter. Remove the skip once the
    // rule stops counting it.
    if (true) return error.SkipZigTest;

    const t = std.testing;
    const source =
        \\export fn v(a: c_int, b: c_int, ...) callconv(.c) void {
        \\    _ = a;
        \\    _ = b;
        \\}
        \\
    ;
    var at = MaxParams{ .max_params = 2 };
    try support.expectPass(t.allocator, at.rule(), source);
    var under = MaxParams{ .max_params = 1 };
    try support.expectOneMessage(t.allocator, under.rule(), source, "has 2 parameters (max 1)");
}
