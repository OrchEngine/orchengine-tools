//! ## What This Rule Does
//!
//! Flags `std.testing`, `std.log`, and `std.debug.assert` when they are
//! spelled out instead of going through the canonical alias. The canonical
//! header is:
//!
//! ```zig
//! const log = std.log;
//! const assert = std.debug.assert;
//! ```
//!
//! and the test alias is declared in the test section, below the production
//! declarations (placement is enforced by `test-alias-placement`):
//!
//! ```zig
//! const testing = std.testing;
//! ```
//!
//! Using the alias keeps call sites short, keeps the test surface uniform
//! across files, and makes the dependency on `std` visible in one place.
//!
//! `prefer-unmanaged`, `std-aliases`, and this rule are complementary:
//! `std-aliases` owns `std.mem` and `std.mem.Allocator`, this rule owns the
//! test/log/assert surface.
//!
//! ### Examples
//!
//! Examples of **incorrect** code for this rule:
//! ```zig
//! const std = @import("std");
//!
//! test "adds" {
//!     std.log.info("adding", .{});
//!     try std.testing.expect(1 + 1 == 2);
//!     std.debug.assert(1 + 1 == 2);
//! }
//! ```
//!
//! Examples of **correct** code for this rule:
//! ```zig
//! const std = @import("std");
//! const log = std.log;
//! const assert = std.debug.assert;
//!
//! const testing = std.testing;
//!
//! test "adds" {
//!     log.info("adding", .{});
//!     try testing.expect(1 + 1 == 2);
//!     assert(1 + 1 == 2);
//! }
//! ```
//!
//! The alias suggestion is only made where it can be followed. A call such as
//! `const log = std.log.scoped(.worker);` (the scoped logger idiom) is not
//! reported, and neither is a use of `std.log` when the file already binds a
//! different `log` of its own (a top-level `const`/`fn`, a parameter or a
//! local), since `const log = std.log;` would collide. The same applies to the
//! "name this alias" suggestion.
//! Other call initializers (`var tmp = std.testing.tmpDir(.{});`) are ordinary
//! uses and are still reported.
//!
//! ### Limitations
//!
//! ZLint does not have a type checker. A receiver whose value happens to be
//! `std.testing` but is not reached through a `std` path or a constant alias
//! (for example a struct field) is not detected. An alias declared with the
//! canonical name is exempt from the diagnostic at its declaration site.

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
const Span = zlint.span.Span;
const LabeledSpan = zlint.span.LabeledSpan;

const PreferStdAlias = @This();
pub const meta: Rule.Meta = .{
    .name = "prefer-std-alias",
    .category = .style,
    .default = .off,
};

const Alias = struct {
    /// Path below `std`, e.g. `testing` or `debug.assert`.
    path: []const u8,
    /// Canonical local name.
    name: []const u8,
};

const aliases = [_]Alias{
    .{ .path = "debug.assert", .name = "assert" },
    .{ .path = "log", .name = "log" },
    .{ .path = "testing", .name = "testing" },
};

const Chain = struct {
    node: Node.Index,
    leftmost: Node.Index,
    segments: [8][]const u8 = undefined,
    tokens: [8]TokenIndex = undefined,
    len: usize = 0,

    fn startsWith(self: Chain, prefix: []const u8) bool {
        return self.len > 0 and mem.eql(u8, self.segments[0], prefix);
    }
};

const Rel = struct {
    segments: [8][]const u8 = undefined,
    len: usize = 0,
};

/// Split a field access chain into its identifiers.
///
/// `foo.bar.baz` -> `{ "foo", "bar", "baz" }`
fn getChain(ctx: *LinterContext, node: Node.Index) ?Chain {
    const ast = ctx.ast();
    var chain: Chain = .{ .node = node, .leftmost = .root };
    var curr = node;

    while (true) {
        switch (ast.nodeTag(curr)) {
            .field_access => {
                if (chain.len == chain.segments.len) return null;
                const data = ast.nodeData(curr).node_and_token;
                const token: TokenIndex = data[1];
                chain.segments[chain.len] = ctx.semantic.tokenSlice(token);
                chain.tokens[chain.len] = token;
                chain.len += 1;
                curr = data[0];
            },
            .identifier => {
                if (chain.len == chain.segments.len) return null;
                const token = ast.nodeMainToken(curr);
                chain.segments[chain.len] = ctx.semantic.tokenSlice(token);
                chain.tokens[chain.len] = token;
                chain.len += 1;
                chain.leftmost = curr;
                break;
            },
            else => return null,
        }
    }

    mem.reverse([]const u8, chain.segments[0..chain.len]);
    mem.reverse(TokenIndex, chain.tokens[0..chain.len]);
    return chain;
}

/// Path below `std` for the chain, through a module alias when one is used.
///
/// `spelled` is false when the chain reaches `std` through an alias of a std
/// namespace (for example `testing.expect`). Those call sites already use the
/// canonical form and must not be reported.
const Resolution = struct {
    rel: Rel,
    spelled: bool,
};

fn resolve(ctx: *LinterContext, chain: Chain) ?Resolution {
    var rel: Rel = .{};

    if (chain.startsWith("std")) {
        for (chain.segments[1..chain.len]) |segment| {
            if (rel.len == rel.segments.len) return null;
            rel.segments[rel.len] = segment;
            rel.len += 1;
        }
        return if (rel.len == 0) null else .{ .rel = rel, .spelled = true };
    }

    const init = ast_utils.resolveConstAlias(ctx, chain.leftmost) orelse return null;
    const target = getChain(ctx, init) orelse return null;
    if (!target.startsWith("std")) return null;

    for (target.segments[1..target.len]) |segment| {
        if (rel.len == rel.segments.len) return null;
        rel.segments[rel.len] = segment;
        rel.len += 1;
    }
    const alias_prefix_len = target.len - 1;
    for (chain.segments[1..chain.len]) |segment| {
        if (rel.len == rel.segments.len) return null;
        rel.segments[rel.len] = segment;
        rel.len += 1;
    }

    if (rel.len == 0) return null;
    // An alias of `std` itself still spells out the path (`s.log`); an alias of
    // the namespace (`const testing = std.testing;`) does not.
    return .{ .rel = rel, .spelled = alias_prefix_len == 0 };
}

fn matchAlias(rel: Rel) ?struct { alias: Alias, exact: bool } {
    for (aliases) |alias| {
        var path_segments = mem.splitScalar(u8, alias.path, '.');
        var i: usize = 0;
        var matches = true;
        while (path_segments.next()) |segment| : (i += 1) {
            if (i >= rel.len or !mem.eql(u8, rel.segments[i], segment)) {
                matches = false;
                break;
            }
        }
        if (matches and i > 0) return .{ .alias = alias, .exact = i == rel.len };
    }
    return null;
}

/// Name of the declaration whose initializer is `node`, if any.
fn declaredName(ctx: *LinterContext, node: Node.Index) ?[]const u8 {
    var parents = ctx.links().iterParentIds(node);
    while (parents.next()) |parent| {
        if (parent == node) continue;
        const var_decl = ctx.ast().fullVarDecl(parent) orelse continue;
        const init = var_decl.ast.init_node.unwrap() orelse continue;
        if (init != node) continue;
        return ctx.semantic.tokenSlice(var_decl.ast.mut_token + 1);
    }
    return null;
}

/// Is `decl` the canonical `const <alias.name> = std.<alias.path>;`?
fn isCanonicalAlias(ctx: *LinterContext, decl: Node.Index, alias: Alias) bool {
    const var_decl = ctx.ast().fullVarDecl(decl) orelse return false;
    const init = var_decl.ast.init_node.unwrap() orelse return false;
    const chain = getChain(ctx, init) orelse return false;
    const resolution = resolve(ctx, chain) orelse return false;
    const match = matchAlias(resolution.rel) orelse return false;
    return match.exact and mem.eql(u8, match.alias.path, alias.path);
}

/// Does the file already bind `alias.name` to something other than the
/// canonical `const <name> = std.<path>;`?
///
/// The suggested `const log = std.log;` would collide with it: a top-level
/// `const`, `var` or `fn`, a parameter, or a local anywhere in the file (Zig
/// rejects a local that shadows a container-level declaration, and a local
/// would shadow the new alias). Container fields are not bindings.
fn nameTakenByOther(ctx: *LinterContext, alias: Alias) bool {
    const symbols = ctx.symbols().symbols;
    const names = symbols.items(.name);
    const decls = symbols.items(.decl);
    const flags = symbols.items(.flags);
    for (names, decls, flags) |name, decl, flag| {
        if (flag.s_member) continue;
        if (!mem.eql(u8, name, alias.name)) continue;
        if (!isCanonicalAlias(ctx, decl, alias)) return true;
    }
    return false;
}

fn chainSpan(ctx: *LinterContext, chain: Chain) Span {
    const first = ctx.semantic.tokenSpan(chain.tokens[0]);
    const last = ctx.semantic.tokenSpan(chain.tokens[chain.len - 1]);
    return .new(first.start, last.end);
}

fn aliasDiagnostic(ctx: *LinterContext, chain: Chain, alias: Alias) Error {
    return ctx.diagnosticf(
        "Use the `{s}` alias instead of `{s}`. Declare `const {s} = std.{s};`.",
        .{ alias.name, ctx.ast().getNodeSource(chain.node), alias.name, alias.path },
        .{LabeledSpan.unlabeled(chainSpan(ctx, chain))},
    );
}

fn renameDiagnostic(ctx: *LinterContext, chain: Chain, alias: Alias, found: []const u8) Error {
    return ctx.diagnosticf(
        "Name this alias `{s}` instead of `{s}`: `const {s} = std.{s};`.",
        .{ alias.name, found, alias.name, alias.path },
        .{LabeledSpan.unlabeled(chainSpan(ctx, chain))},
    );
}

pub fn runOnNode(_: *const PreferStdAlias, wrapper: NodeWrapper, ctx: *LinterContext) void {
    const node = wrapper.idx;
    if (ctx.ast().nodeTag(node) != .field_access) return;
    // Only inspect the outermost field access in a chain: `std.debug` inside
    // `std.debug.assert` would otherwise report twice.
    if (ctx.links().getParent(node)) |parent| {
        if (ctx.ast().nodeTag(parent) == .field_access and
            ctx.ast().nodeData(parent).node_and_token[0] == node)
        {
            return;
        }
    }

    const chain = getChain(ctx, node) orelse return;
    const resolution = resolve(ctx, chain) orelse return;
    if (!resolution.spelled) return;
    const match = matchAlias(resolution.rel) orelse return;

    if (!match.exact) {
        // `const log = std.log.scoped(.foo);` declares the alias name itself
        // with something that is not a plain path to the namespace.
        if (nameTakenByOther(ctx, match.alias)) return;
        ctx.report(aliasDiagnostic(ctx, chain, match.alias));
        return;
    }

    // `const testing = std.testing;` is the target; a different local name is
    // reported once at the declaration instead of at every call site.
    if (declaredName(ctx, node)) |name| {
        if (mem.eql(u8, name, match.alias.name)) return;
        // Renaming to a name that is already taken would not compile.
        if (nameTakenByOther(ctx, match.alias)) return;
        ctx.report(renameDiagnostic(ctx, chain, match.alias, name));
        return;
    }

    if (nameTakenByOther(ctx, match.alias)) return;
    ctx.report(aliasDiagnostic(ctx, chain, match.alias));
}

pub fn rule(self: *PreferStdAlias) Rule {
    return Rule.init(self);
}

const support = @import("tests/prefer_std_alias_support.zig");
test PreferStdAlias {
    const testing = std.testing;
    var rule_impl = PreferStdAlias{};
    const rule_value = rule_impl.rule();

    const pass = &[_][:0]const u8{
        \\const std = @import("std");
        \\const testing = std.testing;
        \\test "adds" {
        \\    try testing.expect(1 + 1 == 2);
        \\}
        \\
        ,
        \\const std = @import("std");
        \\const log = std.log;
        \\fn run() void {
        \\    log.info("x", .{});
        \\}
        \\
        ,
        \\const std = @import("std");
        \\const assert = std.debug.assert;
        \\fn run(ok: bool) void {
        \\    assert(ok);
        \\}
        \\
        ,
        \\const other = struct {
        \\    fn log() void {}
        \\};
        \\fn run() void {
        \\    other.log();
        \\}
        \\
        ,
        // The scoped logger idiom declares the alias name with a call.
        \\const std = @import("std");
        \\const log = std.log.scoped(.worker);
        \\fn run() void {
        \\    log.info("x", .{});
        \\}
        \\
        ,
        // A local scoped logger initializer is a call, not a namespace path.
        \\const std = @import("std");
        \\fn run() void {
        \\    const log = std.log.scoped(.worker);
        \\    log.info("x", .{});
        \\}
        \\
        ,
        // A top-level fn named like the alias takes the name.
        \\const std = @import("std");
        \\fn assert(ok: bool) void {
        \\    _ = ok;
        \\}
        \\fn run(ok: bool) void {
        \\    std.debug.assert(ok);
        \\}
        \\
        ,
        // A name declared in the enclosing function body takes the name too:
        // the suggested top-level alias would be shadowed.
        \\const std = @import("std");
        \\fn run() void {
        \\    const log = std.log.scoped(.w);
        \\    std.log.info("x", .{});
        \\    _ = log;
        \\}
        \\
        ,
        // The scoped logger and a differently named alias of `std.log`: the
        // rename suggestion would collide with the scoped logger.
        \\const std = @import("std");
        \\const log = std.log.scoped(.x);
        \\const base_log = std.log;
        \\fn run() void {
        \\    log.info("x", .{});
        \\    base_log.info("y", .{});
        \\}
        \\
        ,
        // `log` is already taken by something else, so `const log = std.log;`
        // cannot be declared and must not be suggested.
        \\const std = @import("std");
        \\const log = std.log.scoped(.worker);
        \\fn run() void {
        \\    std.log.info("x", .{});
        \\}
        \\
        ,
        \\const std = @import("std");
        \\fn eql(a: []const u8, b: []const u8) bool {
        \\    return std.mem.eql(u8, a, b);
        \\}
        \\
        ,
    };

    for (pass) |source| {
        try support.expectPass(testing.allocator, rule_value, source);
    }

    const fail = &[_]struct {
        source: [:0]const u8,
        count: usize,
    }{
        .{
            .source =
            \\const std = @import("std");
            \\test "adds" {
            \\    try std.testing.expect(1 + 1 == 2);
            \\}
            \\
            ,
            .count = 1,
        },
        .{
            .source =
            \\const std = @import("std");
            \\fn run() void {
            \\    std.log.info("x", .{});
            \\}
            \\
            ,
            .count = 1,
        },
        .{
            .source =
            \\const std = @import("std");
            \\fn run(ok: bool) void {
            \\    std.debug.assert(ok);
            \\}
            \\
            ,
            .count = 1,
        },
        .{
            // A local name that is not the canonical alias.
            .source =
            \\const std = @import("std");
            \\const t = std.testing;
            \\test "adds" {
            \\    try t.expect(true);
            \\}
            \\
            ,
            .count = 1,
        },
        .{
            // The canonical alias exists and `std.log` is still spelled out.
            .source =
            \\const std = @import("std");
            \\const log = std.log;
            \\fn run() void {
            \\    std.log.info("x", .{});
            \\}
            \\
            ,
            .count = 1,
        },
        .{
            // A call initializer that does not take the alias name is an
            // ordinary use of the namespace.
            .source =
            \\const std = @import("std");
            \\test "tmp" {
            \\    var tmp = std.testing.tmpDir(.{});
            \\    defer tmp.cleanup();
            \\}
            \\
            ,
            .count = 1,
        },
        .{
            // No alias declared: a plain `std.log.scoped` call site elsewhere
            // than a declaration initializer is still flagged.
            .source =
            \\const std = @import("std");
            \\fn run() void {
            \\    std.log.scoped(.worker).info("x", .{});
            \\}
            \\
            ,
            .count = 1,
        },
        .{
            // Namespace alias to `std`.
            .source =
            \\const std = @import("std");
            \\const s = std;
            \\fn run() void {
            \\    s.log.info("x", .{});
            \\}
            \\
            ,
            .count = 1,
        },
    };

    for (fail) |case| {
        try support.expectFailCount(testing.allocator, rule_value, case.source, case.count);
    }
}
