//! ## What This Rule Does
//!
//! Reports private, container-level free functions with no semantic
//! references. Test references count as uses. Off by default.
//!
//! zlint does not resolve member calls, so a root-scope function that is
//! reached as `x.name(...)` (a method of a file-as-struct such as
//! `self.add(1)`) would look unused. A function is therefore skipped when the
//! file contains any member access `.name`, or an enum literal `.name`, with
//! the same identifier. Truly unused functions are still reported.

const std = @import("std");
const mem = std.mem;
const zlint = @import("zlint");

const Rule = zlint.linter.rule.Rule;
const LinterContext = zlint.linter.lint_context;
const Semantic = zlint.Semantic;
const Ast = Semantic.Ast;
const Symbol = Semantic.Symbol;

const UncalledPrivateFunction = @This();

allow_tests: bool = true,

pub const meta: Rule.Meta = .{
    .name = "uncalled-private-function",
    .category = .suspicious,
    .default = .off,
};

pub fn runOnSymbol(self: *const UncalledPrivateFunction, symbol: Symbol.Id, ctx: *LinterContext) void {
    _ = self;
    const symbols = ctx.symbols().symbols.slice();
    const s = symbol.int();

    const flags: Symbol.Flags = symbols.items(.flags)[s];
    if (!flags.s_fn or flags.s_export or flags.s_extern) return;
    if (symbols.items(.visibility)[s] != .private) return;

    // Only root scope; nested containers are not analyzed.
    if (!symbols.items(.scope)[s].eql(.root)) return;

    const references = symbols.items(.references)[s].items;
    if (references.len != 0) return;

    const name = symbols.items(.name)[s];
    if (name.len == 0 or mem.eql(u8, name, "main")) return;

    // Root-scope functions of a file-as-struct are methods called through a
    // member access, which is not a resolved reference.
    if (hasMemberAccess(ctx, name)) return;

    const token = symbols.items(.token)[s].unwrap() orelse return;
    ctx.report(ctx.diagnosticf(
        "private function `{s}` has no references",
        .{name},
        .{ctx.spanT(token.int())},
    ));
}

/// Whether the file has `x.name` or an enum literal `.name` anywhere.
fn hasMemberAccess(ctx: *LinterContext, name: []const u8) bool {
    const ast = ctx.ast();
    const tags = ast.nodes.items(.tag);
    for (tags, 0..) |tag, i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        const token = switch (tag) {
            .field_access => ast.nodeData(node).node_and_token[1],
            .enum_literal => ast.nodeMainToken(node),
            else => continue,
        };
        if (mem.eql(u8, ctx.semantic.tokenSlice(token), name)) return true;
    }
    return false;
}

pub fn rule(self: *UncalledPrivateFunction) Rule {
    return Rule.init(self);
}

const support = @import("tests/uncalled_private_function_support.zig");

test UncalledPrivateFunction {
    const t = std.testing;
    var rule_impl = UncalledPrivateFunction{};
    const rule_value = rule_impl.rule();

    const pass = [_][:0]const u8{
        // File-as-struct method called through `self` (regression).
        \\count: u32,
        \\const Counter = @This();
        \\pub fn bump(self: *Counter) void { self.add(1); }
        \\fn add(self: *Counter, n: u32) void { self.count += n; }
        \\
        ,
        // Used free function.
        \\fn helper() void {}
        \\pub fn run() void { helper(); }
        \\
        ,
        // Public function.
        \\pub fn api() void {}
        \\
        ,
        // Method called through an inferred-type enum literal.
        \\const Counter = @This();
        \\pub fn bump() void { call(.add); }
        \\fn add() void {}
        \\fn call(_: anytype) void {}
        \\
        ,
    };
    for (pass) |source| try support.expectPass(t.allocator, rule_value, source);

    const fail = [_]struct { source: [:0]const u8, count: usize }{
        .{
            // Unused free function.
            .source =
            \\fn unused() void {}
            \\pub fn run() void {}
            \\
            ,
            .count = 1,
        },
        .{
            // Unused private function in a file-as-struct stays reported.
            .source =
            \\count: u32,
            \\const Counter = @This();
            \\pub fn bump(self: *Counter) void { self.add(1); }
            \\fn add(self: *Counter, n: u32) void { self.count += n; }
            \\fn orphan(self: *Counter) void { self.count = 0; }
            \\
            ,
            .count = 1,
        },
        .{
            // A different member name does not hide the function.
            .source =
            \\fn add() void {}
            \\pub fn run(x: anytype) void { x.sub(); }
            \\
            ,
            .count = 1,
        },
    };
    for (fail) |case| {
        try support.expectFailCount(t.allocator, rule_value, case.source, case.count);
    }
}
