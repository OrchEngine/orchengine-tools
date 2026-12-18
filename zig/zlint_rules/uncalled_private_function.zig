//! ## What This Rule Does
//!
//! Reports private, container-level free functions with no semantic
//! references. Test references count as uses. Off by default.
//!
//! zlint does not resolve member calls, so a root-scope function of a
//! file-as-struct that is reached as `self.add(1)`, `Self.add()` or a decl
//! literal `.init()` would look unused. When the root container behaves like a
//! type, that is, it has top-level fields or a root-level `const X = @This();`
//! alias, a function is skipped if the file contains a member access `.name` or
//! an enum literal `.name` with the same identifier. Plain files of free
//! functions keep the strict check, so `x.open()` there does not hide an unused
//! `fn open()`. Truly unused functions are still reported.
//!
//! Limitation: string reflection such as `@field(self, "name")` or
//! `@hasDecl(@This(), "name")` is not seen.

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
    if (isFileAsStruct(ctx) and hasMemberAccess(ctx, name)) return;

    const token = symbols.items(.token)[s].unwrap() orelse return;
    ctx.report(ctx.diagnosticf(
        "private function `{s}` has no references",
        .{name},
        .{ctx.spanT(token.int())},
    ));
}

/// Whether the root container behaves like a type: it has top-level fields or
/// a root-level `const X = @This();` alias.
fn isFileAsStruct(ctx: *LinterContext) bool {
    const ast = ctx.ast();
    for (ast.rootDecls()) |decl| {
        switch (ast.nodeTag(decl)) {
            .container_field_init, .container_field_align, .container_field => return true,
            .simple_var_decl, .global_var_decl => {
                const init_node = ast.fullVarDecl(decl).?.ast.init_node.unwrap() orelse continue;
                if (isThisCall(ctx, init_node)) return true;
            },
            else => {},
        }
    }
    return false;
}

fn isThisCall(ctx: *LinterContext, node: Ast.Node.Index) bool {
    const ast = ctx.ast();
    switch (ast.nodeTag(node)) {
        .builtin_call_two, .builtin_call_two_comma => {},
        else => return false,
    }
    return mem.eql(u8, ctx.semantic.tokenSlice(ast.nodeMainToken(node)), "@This");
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
        // Decl literal in a file-as-struct.
        \\count: u32,
        \\const Counter = @This();
        \\pub fn make() Counter { const c: Counter = .init(); return c; }
        \\fn init() Counter { return .{ .count = 0 }; }
        \\
        ,
        // `Self.add()` without `self`.
        \\count: u32,
        \\const Self = @This();
        \\pub fn run() void { Self.add(); }
        \\fn add() void {}
        \\
        ,
        // `@This().add()` without `self`.
        \\count: u32,
        \\const Self = @This();
        \\pub fn run() void { @This().add(); }
        \\fn add() void {}
        \\
        ,
        // `@This()` alias without fields.
        \\const Self = @This();
        \\pub fn run() void { Self.add(); }
        \\fn add() void {}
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
            // Plain non-struct file: `x.open()` does not hide an unused fn.
            .source =
            \\fn open() void {}
            \\pub fn f(x: anytype) void { x.open(); }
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
