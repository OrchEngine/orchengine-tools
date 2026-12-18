//! ## What This Rule Does
//! Enforces the canonical aliases for `std.mem` and `std.mem.Allocator`.
//!
//! Files that use `std.mem` should import it as `mem` and reference the alias
//! instead of spelling out `std.mem` at every call site. Files that use
//! `std.mem.Allocator` should import it as `Allocator`, derived from the `mem`
//! alias.
//!
//! The canonical header is:
//! ```zig
//! const std = @import("std");
//! const mem = std.mem;
//! const Allocator = mem.Allocator;
//! ```
//!
//! The alias declarations themselves are not reported. References to a
//! different `mem` namespace (for example a struct field or parameter named
//! `mem`) are ignored.
//!
//! ## Examples
//!
//! Examples of **incorrect** code for this rule:
//! ```zig
//! const std = @import("std");
//!
//! fn eql(a: []const u8, b: []const u8) bool {
//!   return std.mem.eql(u8, a, b);
//! }
//!
//! fn allocatorCopy(allocator: std.mem.Allocator) ![]u8 {
//!   return allocator.dupe(u8, "x");
//! }
//! ```
//!
//! Examples of **correct** code for this rule:
//! ```zig
//! const std = @import("std");
//! const mem = std.mem;
//! const Allocator = mem.Allocator;
//!
//! fn eql(a: []const u8, b: []const u8) bool {
//!   return mem.eql(u8, a, b);
//! }
//!
//! fn allocatorCopy(allocator: Allocator) ![]u8 {
//!   return allocator.dupe(u8, "x");
//! }
//! ```

const std = @import("std");
const mem = std.mem;
const zlint = @import("zlint");

const Semantic = zlint.Semantic;
const Ast = Semantic.Ast;
const Node = Ast.Node;
const TokenIndex = Ast.TokenIndex;
const LinterContext = zlint.linter.lint_context;
const Rule = zlint.linter.rule.Rule;
const NodeWrapper = zlint.linter.rule.NodeWrapper;
const ast_utils = zlint.linter.ast_utils;
const Error = zlint.Error;

const StdAliases = @This();
pub const meta: Rule.Meta = .{
    .name = "std-aliases",
    .category = .style,
    .default = .off,
};

/// Number of leading identifiers kept from a chain. The rule never looks past
/// `std.mem.<member>`, so longer chains only need their length and last token.
const kept_segments = 3;

const Chain = struct {
    /// The original chain node.
    node: Node.Index,
    /// The left-most identifier node.
    leftmost: Node.Index,
    /// The first `min(len, kept_segments)` identifiers in source order.
    segments: [kept_segments][]const u8 = undefined,
    /// Token of each identifier in `segments`.
    tokens: [kept_segments]TokenIndex = undefined,
    /// Token of the final identifier, whatever the chain length.
    last_token: TokenIndex = undefined,
    /// Total number of identifiers in the chain.
    len: usize = 0,

    fn startsWith(self: Chain, prefix: []const u8) bool {
        return self.len > 0 and mem.eql(u8, self.segments[0], prefix);
    }
};

/// Split a field access chain into its identifiers.
///
/// `foo.bar.baz` -> `{ "foo", "bar", "baz" }`
///
/// Chains of any length are accepted. Only the first `kept_segments`
/// identifiers are stored, so arbitrarily deep chains cannot overflow a buffer.
fn getChain(ctx: *LinterContext, node: Node.Index) ?Chain {
    const ast = ctx.ast();

    // First pass: validate the shape and count the identifiers.
    var total: usize = 0;
    var curr = node;
    while (true) {
        switch (ast.nodeTag(curr)) {
            .field_access => {
                total += 1;
                curr = ast.nodeData(curr).node_and_token[0];
            },
            .identifier => {
                total += 1;
                break;
            },
            else => return null,
        }
    }

    // Second pass: walk from the right and keep what the rule needs.
    var chain: Chain = .{ .node = node, .leftmost = .root, .len = total };
    var index = total;
    curr = node;
    while (true) {
        index -= 1;
        switch (ast.nodeTag(curr)) {
            .field_access => {
                const data = ast.nodeData(curr).node_and_token;
                const token: TokenIndex = data[1];
                if (index == total - 1) chain.last_token = token;
                if (index < kept_segments) {
                    chain.segments[index] = ctx.semantic.tokenSlice(token);
                    chain.tokens[index] = token;
                }
                curr = data[0];
            },
            .identifier => {
                const token = ast.nodeMainToken(curr);
                if (index == total - 1) chain.last_token = token;
                if (index < kept_segments) {
                    chain.segments[index] = ctx.semantic.tokenSlice(token);
                    chain.tokens[index] = token;
                }
                chain.leftmost = curr;
                break;
            },
            else => unreachable,
        }
    }
    return chain;
}

/// Check whether `node` is the initializer of a declaration named `name`.
///
/// This exempts `const mem = std.mem;` and `const Allocator = mem.Allocator;`.
fn isDeclInit(ctx: *LinterContext, node: Node.Index, name: []const u8) bool {
    var parents = ctx.links().iterParentIds(node);
    while (parents.next()) |parent| {
        if (parent == node) continue;

        const var_decl = ctx.ast().fullVarDecl(parent) orelse continue;
        const init = var_decl.ast.init_node.unwrap() orelse continue;
        if (init != node) continue;

        const name_token = var_decl.ast.mut_token + 1;
        return mem.eql(u8, name, ctx.semantic.tokenSlice(name_token));
    }
    return false;
}

/// Check for a top-level alias declaration whose initializer is exactly
/// `expected`.
fn hasTopLevelAlias(ctx: *LinterContext, name: []const u8, expected: []const u8) bool {
    const ast = ctx.ast();
    for (ast.rootDecls()) |decl| {
        const var_decl = ast.fullVarDecl(decl) orelse continue;
        const name_token = var_decl.ast.mut_token + 1;
        if (!mem.eql(u8, name, ctx.semantic.tokenSlice(name_token))) continue;

        const init = var_decl.ast.init_node.unwrap() orelse continue;
        if (mem.eql(u8, expected, ast.getNodeSource(init))) return true;
    }
    return false;
}

fn hasMemAlias(ctx: *LinterContext) bool {
    return hasTopLevelAlias(ctx, "mem", "std.mem");
}

fn hasAllocatorAlias(ctx: *LinterContext) bool {
    return hasTopLevelAlias(ctx, "Allocator", "mem.Allocator") or
        hasTopLevelAlias(ctx, "Allocator", "std.mem.Allocator");
}

/// Does the chain's left-most identifier resolve to `std.mem`?
fn resolvesToStdMem(ctx: *LinterContext, chain: Chain) bool {
    const init = ast_utils.resolveConstAlias(ctx, chain.leftmost) orelse return false;
    return mem.eql(u8, "std.mem", ctx.ast().getNodeSource(init));
}

/// Span of the whole chain.
fn chainSpan(ctx: *LinterContext, chain: Chain) zlint.span.Span {
    const first = ctx.semantic.tokenSpan(chain.tokens[0]);
    const last = ctx.semantic.tokenSpan(chain.last_token);
    return .new(first.start, last.end);
}

/// Span of the first `count` identifiers, e.g. `std.mem.Allocator` within
/// `std.mem.Allocator.Error`. `count` must not exceed `kept_segments` or `chain.len`.
fn prefixSpan(ctx: *LinterContext, chain: Chain, count: usize) zlint.span.Span {
    const first = ctx.semantic.tokenSpan(chain.tokens[0]);
    const last = ctx.semantic.tokenSpan(chain.tokens[count - 1]);
    return .new(first.start, last.end);
}

fn memDiagnostic(ctx: *LinterContext, chain: Chain) Error {
    return ctx.diagnosticf(
        "Use the `mem` alias instead of `std.mem.{s}`. Declare `const mem = std.mem;`.",
        .{chain.segments[2]},
        .{zlint.span.LabeledSpan.unlabeled(prefixSpan(ctx, chain, 3))},
    );
}

fn memNamespaceDiagnostic(ctx: *LinterContext, chain: Chain) Error {
    return ctx.diagnostic(
        "Use the `mem` alias instead of `std.mem`. Declare `const mem = std.mem;`.",
        .{zlint.span.LabeledSpan.unlabeled(chainSpan(ctx, chain))},
    );
}

/// `allocator_len` is the number of identifiers that spell the allocator type:
/// 3 for `std.mem.Allocator`, 2 for `mem.Allocator`. A longer chain such as
/// `std.mem.Allocator.Error` reports only that prefix.
fn allocatorDiagnostic(ctx: *LinterContext, chain: Chain, allocator_len: usize) Error {
    const span = prefixSpan(ctx, chain, allocator_len);
    return ctx.diagnosticf(
        "Use the `Allocator` alias instead of `{s}`. Declare `const Allocator = mem.Allocator;`.",
        .{ctx.source.text()[span.start..span.end]},
        .{zlint.span.LabeledSpan.unlabeled(span)},
    );
}

pub fn runOnNode(_: *const StdAliases, wrapper: NodeWrapper, ctx: *LinterContext) void {
    const node = wrapper.idx;
    if (ctx.ast().nodeTag(node) != .field_access) return;
    // Only inspect the outermost field access in a chain.
    if (ctx.links().getParent(node)) |parent| {
        if (ctx.ast().nodeTag(parent) == .field_access and
            ctx.ast().nodeData(parent).node_and_token[0] == node)
        {
            return;
        }
    }

    const chain = getChain(ctx, node) orelse return;

    // `std.mem` used as a value, outside of `const mem = std.mem;`.
    if (chain.startsWith("std") and chain.len == 2 and
        mem.eql(u8, chain.segments[1], "mem") and
        !isDeclInit(ctx, node, "mem"))
    {
        ctx.report(memNamespaceDiagnostic(ctx, chain));
        return;
    }

    // `std.mem.<member>[.<more>...]`, however long the chain is.
    if (chain.startsWith("std") and chain.len >= 3 and mem.eql(u8, chain.segments[1], "mem")) {
        if (mem.eql(u8, chain.segments[2], "Allocator")) {
            ctx.report(allocatorDiagnostic(ctx, chain, 3));
            return;
        }

        ctx.report(memDiagnostic(ctx, chain));
        return;
    }

    // `mem.Allocator[.<more>...]`, but only when `mem` resolves to `std.mem`.
    // The alias declaration `const Allocator = mem.Allocator;` is exempt; a
    // longer chain such as `mem.Allocator.Error` is a use and is reported.
    if (chain.len >= 2 and chain.startsWith("mem") and
        mem.eql(u8, chain.segments[1], "Allocator") and
        !(chain.len == 2 and isDeclInit(ctx, node, "Allocator")) and
        resolvesToStdMem(ctx, chain))
    {
        ctx.report(allocatorDiagnostic(ctx, chain, 2));
    }
}

pub fn rule(self: *StdAliases) Rule {
    return Rule.init(self);
}

const support = @import("tests/std_aliases_support.zig");
test StdAliases {
    const t = std.testing;
    var rule_impl = StdAliases{};
    const rule_value = rule_impl.rule();

    const pass = &[_][:0]const u8{
        \\const std = @import("std");
        \\const mem = std.mem;
        \\const Allocator = mem.Allocator;
        \\fn eql(a: []const u8, b: []const u8) bool {
        \\    return mem.eql(u8, a, b);
        \\}
        \\fn allocatorCopy(allocator: Allocator) ![]u8 {
        \\    return allocator.dupe(u8, "x");
        \\}
        \\
        ,
        \\const std = @import("std");
        \\fn foo() void {
        \\    _ = std.testing;
        \\}
        \\
        ,
        \\const mem = struct {
        \\    const Allocator = u32;
        \\};
        \\fn foo(allocator: mem.Allocator) void { _ = allocator; }
        \\
        ,
        \\fn foo(mem: struct { const Allocator = u32; }, allocator: mem.Allocator) void {
        \\    _ = allocator;
        \\}
        \\
        ,
        // A long chain that does not go through `std.mem` is not this rule's
        // business, and must not crash it.
        \\const std = @import("std");
        \\const x = std.fmt.a.b.c.d.e.f.g.h.i.j.k.l.m.n.o.p.q.r;
        \\
        ,
        \\const mem = struct {
        \\    const Allocator = struct { const Error = u32; };
        \\};
        \\fn foo() mem.Allocator.Error!void {}
        \\
        ,
    };

    for (pass) |source| {
        try support.expectPass(t.allocator, rule_value, source);
    }

    const fail = &[_]struct {
        source: [:0]const u8,
        count: usize,
    }{
        .{
            .source =
            \\const std = @import("std");
            \\fn eql(a: []const u8, b: []const u8) bool {
            \\    return std.mem.eql(u8, a, b);
            \\}
            \\
            ,
            .count = 1,
        },
        .{
            .source =
            \\const std = @import("std");
            \\fn foo(allocator: std.mem.Allocator) void { _ = allocator; }
            \\
            ,
            .count = 1,
        },
        .{
            .source =
            \\const std = @import("std");
            \\const Allocator = std.mem.Allocator;
            \\fn foo(allocator: Allocator) void { _ = allocator; }
            \\
            ,
            .count = 1,
        },
        .{
            .source =
            \\const std = @import("std");
            \\const mem = std.mem;
            \\const Allocator = mem.Allocator;
            \\fn foo(allocator: mem.Allocator) void { _ = allocator; }
            \\
            ,
            .count = 1,
        },
        .{
            .source =
            \\const std = @import("std");
            \\const mem = std.mem;
            \\fn eql(a: []const u8, b: []const u8) bool {
            \\    return std.mem.eql(u8, a, b);
            \\}
            \\
            ,
            .count = 1,
        },
        .{
            .source =
            \\const std = @import("std");
            \\const memory = std.mem;
            \\
            ,
            .count = 1,
        },
        .{
            // Four segments: `std.mem.Allocator.Error` was silently skipped.
            .source =
            \\const std = @import("std");
            \\fn foo() std.mem.Allocator.Error!void {}
            \\
            ,
            .count = 1,
        },
        .{
            // Four segments through the `mem` alias.
            .source =
            \\const std = @import("std");
            \\const mem = std.mem;
            \\fn foo() mem.Allocator.Error!void {}
            \\
            ,
            .count = 1,
        },
        .{
            // Four segments that are not the Allocator type.
            .source =
            \\const std = @import("std");
            \\fn foo() void {
            \\    _ = std.mem.Alignment.@"1";
            \\}
            \\
            ,
            .count = 1,
        },
        .{
            // Six segments.
            .source =
            \\const std = @import("std");
            \\const x = std.mem.a.b.c.d;
            \\
            ,
            .count = 1,
        },
        .{
            // A 20-segment chain is checked, not skipped and not a crash.
            .source =
            \\const std = @import("std");
            \\const x = std.mem.a.b.c.d.e.f.g.h.i.j.k.l.m.n.o.p.q.r;
            \\
            ,
            .count = 1,
        },
    };

    for (fail) |case| {
        try support.expectFailCount(t.allocator, rule_value, case.source, case.count);
    }
}
