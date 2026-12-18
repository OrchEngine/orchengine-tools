//! ## What This Rule Does
//!
//! Reports private, file-scope declarations whose every (non-self)
//! reference lies inside test blocks, or inside other declarations that
//! are themselves test-only. Off by default; see docs for rollout.
//!
//! ## Rule Details
//!
//! Such a declaration is test scaffolding living in the production
//! section of the file: readers of the production code must skip it, and
//! it inflates the production surface (e.g. compiled into the file's
//! scope and read as if it were reachable from production). The fix is
//! to move the declaration inside the single test that uses it. A function
//! can be placed in a struct declared inside that test.
//!
//! References are followed transitively through other private file-scope
//! declarations: a fake transport type, its vtable constant, and the
//! `fn makeClient` wrapper around it are one test-only cluster, and
//! every member of a cluster used by one test is reported. Diagnostics
//! carry the number of *distinct* tests in the propagated set.
//!
//! ## Exemptions
//!
//! - `pub`, `export`, and `extern` declarations: public API, even if
//!   this file's tests are currently its only in-file users.
//! - Declarations used by at least `min_shared_tests` distinct tests
//!   (default 2): shared doubles. They stay at file scope in this file,
//!   or move to a test-support file described below. Set
//!   `min_shared_tests` to a large value to flag shared doubles too.
//! - `@import` aliases, pure re-export aliases rooted at an import
//!   (e.g. `const node_contract = definitions_mod.node_contract;`), and
//!   pure `std.*` aliases (`mem`, `Allocator`, `assert`, `testing`):
//!   governed by the test-only-import project rule,
//!   `test-alias-placement`, and `prefer-std-alias`. Aliases rooted at a
//!   candidate (e.g. a fake's vtable) are not exempt.
//! - Shared fixture modules ending in `_fixtures_test.zig`, and explicitly
//!   configured `allow_paths`. Dedicated test files are still checked.
//! - Declarations with no references: owned by
//!   `uncalled-private-function` / `unused-decls`, not double-flagged.
//! - Standard suppressions, e.g.
//!   `// zlint-disable-next-line test-only-scope -- shared dead-simple fake`.
//!
//! Severity is the rule's configured severity for every finding; the
//! single-vs-shared distinction is the `min_shared_tests` threshold,
//! not two severities (zlint applies one severity per rule).

const std = @import("std");
const mem = std.mem;
const zlint = @import("zlint");

const Rule = zlint.linter.rule.Rule;
const LinterContext = zlint.linter.lint_context;
const Ast = zlint.Semantic.Ast;
const Node = Ast.Node;
const Symbol = zlint.Semantic.Symbol;

const TestOnlyScope = @This();

/// Distinct tests a declaration must serve (directly or through other
/// test-only declarations) to be treated as a shared double and exempt.
min_shared_tests: u32 = 2,
/// Extra pathname suffixes exempt from the rule (test-support files).
allow_paths: []const []const u8 = &[_][]const u8{},

pub const meta: Rule.Meta = .{
    .name = "test-only-scope",
    .category = .style,
    .default = .off,
};

const Range = struct { start: u32, end: u32 };
const RootSpan = struct { decl: Node.Index, start: u32, end: u32 };

const Candidate = struct {
    name: []const u8,
    token: u32,
    decl: Node.Index,
    span_start: u32,
    span_end: u32,
    /// `direct_tests[i]` is true when a reference sits in test `i`.
    direct_tests: []bool,
    /// Candidate indexes (in collection order) whose declaration holds a
    /// reference to this candidate.
    referrers: std.ArrayList(usize),
    /// A reference from production code or a non-candidate declaration.
    has_prod_ref: bool = false,
    has_ref: bool = false,
};

pub fn runOnce(self: *const TestOnlyScope, ctx: *LinterContext) void {
    if (isExemptPath(self, ctx)) return;

    const ast = ctx.ast();
    const root_decls = ast.rootDecls();

    // Dynamic reflection/export can refer to a private declaration without
    // a semantic identifier reference. Do not guess in files that use it.
    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        switch (tag) {
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                const node: Node.Index = @fromBackingInt(@intCast(raw));
                const name = ast.tokenSlice(ast.nodeMainToken(node));
                if (mem.eql(u8, name, "@field") or mem.eql(u8, name, "@hasDecl") or
                    mem.eql(u8, name, "@export")) return;
            },
            else => {},
        }
    }

    // Test ranges, in source order; index identifies the distinct test.
    var test_ranges: std.ArrayList(Range) = .empty;
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    for (root_decls) |decl| {
        if (ast.nodeTag(decl) != .test_decl) continue;
        const span = ctx.semantic.nodeSpan(decl);
        test_ranges.append(alloc, .{ .start = span.start, .end = span.end }) catch return;
    }
    if (test_ranges.items.len == 0) return;
    const n_tests = test_ranges.items.len;

    // Root declaration spans, for attributing a reference to the root
    // declaration that contains it (candidate, other, or test).
    var root_spans: std.ArrayList(RootSpan) = .empty;
    for (root_decls) |decl| {
        const span = ctx.semantic.nodeSpan(decl);
        root_spans.append(alloc, .{ .decl = decl, .start = span.start, .end = span.end }) catch return;
    }

    var candidates: std.ArrayList(Candidate) = .empty;
    const symbols = ctx.symbols().symbols.slice();
    const references = ctx.symbols().references;
    for (0..symbols.len) |s| {
        const flags: Symbol.Flags = symbols.items(.flags)[s];
        if (flags.s_export or flags.s_extern) continue;
        if (!flags.s_fn and !flags.s_variable) continue;
        if (symbols.items(.visibility)[s] != .private) continue;
        if (!symbols.items(.scope)[s].eql(.root)) continue;
        const name = symbols.items(.name)[s];
        if (name.len == 0 or mem.eql(u8, name, "main") or mem.eql(u8, name, "testing")) continue;
        const decl: Node.Index = symbols.items(.decl)[s];
        if (isImportAlias(ctx, decl)) continue;
        const token = symbols.items(.token)[s].unwrap() orelse continue;
        const span = ctx.semantic.nodeSpan(decl);
        candidates.append(alloc, .{
            .name = name,
            .token = token.int(),
            .decl = decl,
            .span_start = span.start,
            .span_end = span.end,
            .direct_tests = alloc.alloc(bool, n_tests) catch return,
            .referrers = .empty,
        }) catch return;
        @memset(candidates.items[candidates.items.len - 1].direct_tests, false);
    }
    if (candidates.items.len == 0) return;

    // Attribute every reference of every candidate.
    for (symbols.items(.references), 0..) |refs_list, s| {
        const target = candidateIndex(candidates.items, symbols.items(.decl)[s]) orelse continue;
        for (refs_list.items) |ref_id| {
            const reference = references.get(ref_id.int());
            const ref_span = ctx.semantic.tokenSpan(reference.token);
            // Self-references (a struct type naming itself in its own
            // methods, a recursive fn) say nothing about production use.
            if (ref_span.start >= candidates.items[target].span_start and
                ref_span.start < candidates.items[target].span_end) continue;
            candidates.items[target].has_ref = true;
            if (testIndexAt(test_ranges.items, ref_span.start)) |ti| {
                candidates.items[target].direct_tests[ti] = true;
                continue;
            }
            const container = containingDecl(root_spans.items, ref_span.start) orelse {
                candidates.items[target].has_prod_ref = true;
                continue;
            };
            if (candidateIndex(candidates.items, container)) |src| {
                candidates.items[target].referrers.append(alloc, src) catch return;
            } else {
                candidates.items[target].has_prod_ref = true;
            }
        }
    }

    // Member references are not resolved by zlint. Treat matching field
    // names outside a test as production uses; this may miss findings, but
    // prevents e.g. `@This().helper()` being mistaken for test-only code.
    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        if (tag != .field_access) continue;
        const node: Node.Index = @fromBackingInt(@intCast(raw));
        const token = ast.nodeData(node).node_and_token[1];
        const span = ctx.semantic.tokenSpan(token);
        if (testIndexAt(test_ranges.items, span.start) != null) continue;
        const name = ast.tokenSlice(token);
        for (candidates.items) |*candidate| {
            if (mem.eql(u8, candidate.name, name)) candidate.has_prod_ref = true;
        }
    }

    // Fixpoint: a candidate is test-only when it has a reference, no
    // production reference, a propagated (non-empty) test set, and every
    // referring candidate is itself test-only.
    var alive: []bool = alloc.alloc(bool, candidates.items.len) catch return;
    for (candidates.items, 0..) |cand, i| {
        alive[i] = cand.has_ref and !cand.has_prod_ref;
        if (alive[i] and cand.direct_tests.len == 0) alive[i] = false;
    }
    var test_sets: [][]bool = alloc.alloc([]bool, candidates.items.len) catch return;
    for (0..candidates.items.len) |i| {
        test_sets[i] = alloc.alloc(bool, n_tests) catch return;
        @memset(test_sets[i], false);
    }

    var changed = true;
    while (changed) {
        changed = false;
        // Propagate test sets referrer -> candidate until stable.
        for (test_sets, 0..) |set, i| {
            _ = set;
            @memset(test_sets[i], false);
            for (candidates.items[i].direct_tests, 0..) |direct, ti| {
                if (direct) test_sets[i][ti] = true;
            }
        }
        var propagated = true;
        var rounds: usize = 0;
        while (propagated and rounds <= candidates.items.len) : (rounds += 1) {
            propagated = false;
            for (candidates.items, 0..) |cand, i| {
                if (!alive[i]) continue;
                for (cand.referrers.items) |src| {
                    if (!alive[src]) continue;
                    for (test_sets[src], 0..) |has, ti| {
                        if (has and !test_sets[i][ti]) {
                            test_sets[i][ti] = true;
                            propagated = true;
                        }
                    }
                }
            }
        }
        for (candidates.items, 0..) |cand, i| {
            if (!alive[i]) continue;
            var n: u32 = 0;
            for (test_sets[i]) |has| {
                if (has) n += 1;
            }
            var dead = n == 0;
            if (!dead) {
                for (cand.referrers.items) |src| {
                    if (!alive[src]) {
                        dead = true;
                        break;
                    }
                }
            }
            if (dead) {
                alive[i] = false;
                changed = true;
            }
        }
    }

    for (candidates.items, 0..) |cand, i| {
        if (!alive[i]) continue;
        var n: u32 = 0;
        for (test_sets[i]) |has| {
            if (has) n += 1;
        }
        if (n == 0 or n >= self.min_shared_tests) continue;
        ctx.report(ctx.diagnosticf(
            "test-only declaration `{s}` is used only by {d} test(s); " ++
                "move it inside its test block",
            .{ cand.name, n },
            .{ctx.spanT(cand.token)},
        ));
    }
}

fn candidateIndex(candidates: []const Candidate, decl: Node.Index) ?usize {
    for (candidates, 0..) |cand, i| {
        if (cand.decl == decl) return i;
    }
    return null;
}

fn testIndexAt(ranges: []const Range, offset: u32) ?usize {
    for (ranges, 0..) |range, i| {
        if (offset >= range.start and offset < range.end) return i;
    }
    return null;
}

fn containingDecl(spans: []const RootSpan, offset: u32) ?Node.Index {
    for (spans) |span| {
        if (offset >= span.start and offset < span.end) return span.decl;
    }
    return null;
}

fn isExemptPath(self: *const TestOnlyScope, ctx: *LinterContext) bool {
    const pathname = ctx.source.pathname orelse return false;
    const builtins = [_][]const u8{"_fixtures_test.zig"};
    for (builtins) |suffix| {
        if (mem.endsWith(u8, pathname, suffix)) return true;
    }
    for (self.allow_paths) |allowed| {
        if (mem.endsWith(u8, pathname, allowed)) return true;
    }
    return false;
}

fn isImportAlias(ctx: *LinterContext, decl: Node.Index) bool {
    const ast = ctx.ast();
    const var_decl = ast.fullVarDecl(decl) orelse return false;
    const init = var_decl.ast.init_node.unwrap() orelse return false;
    return isModuleAliasInit(ctx, init);
}

/// True when the initializer is an @import, a field-access chain rooted
/// at std, or a chain rooted at an import alias (a pure re-export).
/// Chains rooted at another declaration (a fake's vtable) are not exempt.
fn isModuleAliasInit(ctx: *LinterContext, init: Node.Index) bool {
    const ast = ctx.ast();
    var curr = init;
    var depth: usize = 0;
    while (depth < 16) : (depth += 1) {
        switch (ast.nodeTag(curr)) {
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                const name = ast.tokenSlice(ast.nodeMainToken(curr));
                return mem.eql(u8, name, "@import");
            },
            .field_access => {
                const base, _ = ast.nodeData(curr).node_and_token;
                curr = base;
            },
            .identifier => {
                const name = ctx.semantic.tokenSlice(ast.nodeMainToken(curr));
                if (mem.eql(u8, name, "std")) return true;
                curr = zlint.linter.ast_utils.resolveConstAlias(ctx, curr) orelse return false;
            },
            else => return false,
        }
    }
    return false;
}
pub fn rule(self: *TestOnlyScope) Rule {
    return Rule.init(self);
}

const support = @import("tests/test_only_scope_support.zig");

test TestOnlyScope {
    const testing = std.testing;
    var rule_impl = TestOnlyScope{};
    const rule_value = rule_impl.rule();

    const pass = &[_][:0]const u8{
        // Entry points and external API are production roots.
        \\fn helper() void {}
        \\pub fn main() void { helper(); }
        \\test "a" { helper(); }
        \\
        ,
        \\fn helper() void {}
        \\export fn entry() void { helper(); }
        \\test "a" { helper(); }
        \\
        ,
        // Member references may not resolve as semantic symbol references.
        \\fn helper() void {}
        \\pub fn production() void { @This().helper(); }
        \\test "a" { helper(); }
        \\
        ,
        // Dynamic reflection must not lead to an incorrect finding.
        \\fn helper() void {}
        \\pub fn production() void { @field(@This(), "helper")(); }
        \\test "a" { helper(); }
        \\
        ,
        // Production-referenced helper.
        \\const std = @import("std");
        \\fn helper() u32 { return 1; }
        \\pub fn run() u32 { return helper(); }
        \\test "a" { try std.testing.expectEqual(@as(u32, 1), run()); }
        \\
        ,
        // Shared by two tests: exempt at the default threshold.
        \\const std = @import("std");
        \\fn helper() u32 { return 1; }
        \\test "a" { try std.testing.expectEqual(@as(u32, 1), helper()); }
        \\test "b" { try std.testing.expectEqual(@as(u32, 1), helper()); }
        \\
        ,
        // pub API used only by in-file tests.
        \\const std = @import("std");
        \\pub fn helper() u32 { return 1; }
        \\test "a" { try std.testing.expectEqual(@as(u32, 1), helper()); }
        \\
        ,
        // Unreferenced: owned by uncalled-private-function, not here.
        \\const std = @import("std");
        \\fn unusedFn() u32 { return 1; }
        \\test "a" { try std.testing.expect(true); }
        \\
        ,
        // Already inside its test block (not a root declaration).
        \\const std = @import("std");
        \\test "a" {
        \\    const Fake = struct { fn get() u32 { return 1; } };
        \\    try std.testing.expectEqual(@as(u32, 1), Fake.get());
        \\}
        \\
        ,
        // Import aliases and the testing alias are exempt.
        \\const std = @import("std");
        \\const testing = std.testing;
        \\test "a" { try testing.expect(true); }
        \\
        ,
        // Self-naming struct type with a production user.
        \\const std = @import("std");
        \\const Holder = struct {
        \\    x: u32 = 1,
        \\    fn get(self: *Holder) u32 { return self.x; }
        \\};
        \\pub fn run() u32 { var h = Holder{}; return h.get(); }
        \\test "a" { try std.testing.expectEqual(@as(u32, 1), run()); }
        \\
        ,
        // No tests at all.
        \\const std = @import("std");
        \\fn helper() u32 { return helper2(); }
        \\fn helper2() u32 { return 1; }
        \\
        ,
        // Pure std alias used only by one test: prefer-std-alias owns it.
        \\const std = @import("std");
        \\const mem = std.mem;
        \\pub fn run() u32 { return 1; }
        \\test "a" { try std.testing.expectEqual(mem.findScalar(u8, "a", 'a').?, run()); }
        \\
        ,
        // Pure re-export alias used only by one test.
        \\const std = @import("std");
        \\const sub = @import("sub.zig");
        \\const thing = sub.thing;
        \\test "a" { try std.testing.expectEqual(@as(u32, 1), thing); }
        \\
        ,
    };
    for (pass) |source| {
        try support.expectPass(testing.allocator, rule_value, source);
    }

    // Shared fixture modules can serve tests in other files.
    try support.expectPassPath(
        testing.allocator,
        rule_value,
        "src/editor/request_fixtures_test.zig",
        "const std = @import(\"std\");\nfn helper() u32 { return 1; }\ntest \"a\" { try std.testing.expectEqual(@as(u32, 1), helper()); }\n",
    );
    try support.expectFailCountPath(
        testing.allocator,
        rule_value,
        "src/foo_test.zig",
        "const std = @import(\"std\");\nfn helper() u32 { return 1; }\ntest \"a\" { try std.testing.expectEqual(@as(u32, 1), helper()); }\n",
        1,
    );

    const fail = &[_]struct { source: [:0]const u8, count: usize }{
        .{
            // Single-test fn helper at file scope.
            .source =
            \\const std = @import("std");
            \\fn helper() u32 { return 1; }
            \\test "a" { try std.testing.expectEqual(@as(u32, 1), helper()); }
            \\
            ,
            .count = 1,
        },
        .{
            // Single-test struct double at file scope.
            .source =
            \\const std = @import("std");
            \\const Fake = struct { fn get() u32 { return 1; } };
            \\test "a" { try std.testing.expectEqual(@as(u32, 1), Fake.get()); }
            \\
            ,
            .count = 1,
        },
        .{
            // Transitive cluster: type + vtable + wrapper, one test.
            .source =
            \\const std = @import("std");
            \\const Fake = struct {
            \\    x: u32 = 1,
            \\    fn get(self: *Fake) u32 { return self.x; }
            \\};
            \\const fake_vtable = Fake.get;
            \\fn makeFake() *const Fake { return &.{ .x = 1 }; }
            \\test "a" {
            \\    _ = fake_vtable;
            \\    try std.testing.expectEqual(@as(u32, 1), makeFake().get());
            \\}
            \\
            ,
            .count = 3,
        },
        .{
            // Helper chain used by one test through an intermediate fn.
            .source =
            \\const std = @import("std");
            \\fn inner() u32 { return 1; }
            \\fn outer() u32 { return inner(); }
            \\test "a" { try std.testing.expectEqual(@as(u32, 1), outer()); }
            \\
            ,
            .count = 2,
        },
    };
    for (fail) |case| {
        try support.expectFailCount(testing.allocator, rule_value, case.source, case.count);
    }

    // With a large min_shared_tests, shared doubles are flagged too.
    var strict_impl = TestOnlyScope{ .min_shared_tests = 1000 };
    const strict = strict_impl.rule();
    try support.expectFailCount(
        testing.allocator,
        strict,
        "const std = @import(\"std\");\nfn helper() u32 { return 1; }\ntest \"a\" { try std.testing.expectEqual(@as(u32, 1), helper()); }\ntest \"b\" { try std.testing.expectEqual(@as(u32, 1), helper()); }\n",
        1,
    );
    // Suppression directive drops the finding.
    try support.expectPass(
        testing.allocator,
        rule_value,
        "const std = @import(\"std\");\n// zlint-disable-next-line test-only-scope -- shared fake\nfn helper() u32 { return 1; }\ntest \"a\" { try std.testing.expectEqual(@as(u32, 1), helper()); }\n",
    );
}
