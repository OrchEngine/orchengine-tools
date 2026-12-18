//! ## What This Rule Does
//!
//! Requires `const testing = std.testing;` to sit with the tests, below the
//! production declarations, instead of at the top of the file with the imports.
//!
//! ## Rule Details
//!
//! `std.testing` is only reachable from tests, so its alias marks where the
//! test section begins. Declaring it in the file header puts a test-only
//! dependency among the production declarations and hides the boundary the
//! alias exists to draw.
//!
//! In a file that declares tests, the alias must be declared after the first
//! function or type declaration and before the first `test`. Test-only imports
//! and helpers may sit on either side of it; what matters is that it is not
//! part of the header.
//!
//! Files without a `test` declaration are not inspected: there is no test
//! section to place the alias in.
//!
//! ### Examples
//!
//! Examples of **incorrect** code for this rule:
//! ```zig
//! const std = @import("std");
//! const testing = std.testing;
//!
//! pub fn find(kind: []const u8) ?[]const u8 {
//!     return if (kind.len == 0) null else kind;
//! }
//!
//! test "every kind describes itself" {
//!     try testing.expect(find("data") != null);
//! }
//! ```
//!
//! Examples of **correct** code for this rule:
//! ```zig
//! const std = @import("std");
//!
//! pub fn find(kind: []const u8) ?[]const u8 {
//!     return if (kind.len == 0) null else kind;
//! }
//!
//! const testing = std.testing;
//!
//! test "every kind describes itself" {
//!     try testing.expect(find("data") != null);
//! }
//! ```
//!
//! Off by default; enabled by `zlint.json`.

const std = @import("std");
const mem = std.mem;
const zlint = @import("zlint");

const Ast = zlint.Semantic.Ast;
const Node = Ast.Node;
const Rule = zlint.linter.rule.Rule;
const LinterContext = zlint.linter.lint_context;
const ast_utils = zlint.linter.ast_utils;

const TestAliasPlacement = @This();

pub const meta: Rule.Meta = .{
    .name = "test-alias-placement",
    .category = .style,
    .default = .off,
};

pub fn runOnce(_: *const TestAliasPlacement, ctx: *LinterContext) void {
    const ast = ctx.ast();
    const decls = ast.rootDecls();

    var first_test: ?usize = null;
    var first_code: ?usize = null;
    for (decls, 0..) |decl, i| {
        if (first_test == null and ast.nodeTag(decl) == .test_decl) first_test = i;
        if (first_code == null and isCodeDecl(ctx, decl)) first_code = i;
    }
    const test_index = first_test orelse return;

    for (decls, 0..) |decl, i| {
        if (!isTestingAlias(ctx, decl)) continue;
        if (i > test_index) {
            ctx.report(ctx.diagnostic(
                "`const testing = std.testing;` must be declared before the first test",
                .{ctx.spanN(decl)},
            ));
            return;
        }
        if (first_code) |code_index| {
            if (i < code_index) {
                ctx.report(ctx.diagnostic(
                    "`const testing = std.testing;` belongs in the test section, " ++
                        "not at the top of the file",
                    .{ctx.spanN(decl)},
                ));
                return;
            }
        }
        return;
    }
}

/// Is `decl` a `const testing = std.testing;` declaration?
fn isTestingAlias(ctx: *LinterContext, decl: Node.Index) bool {
    const ast = ctx.ast();
    const var_decl = ast.fullVarDecl(decl) orelse return false;
    const name_token = var_decl.ast.mut_token + 1;
    if (!mem.eql(u8, ctx.semantic.tokenSlice(name_token), "testing")) return false;
    const init = var_decl.ast.init_node.unwrap() orelse return false;
    return isStdTesting(ctx, init);
}

fn isStdTesting(ctx: *LinterContext, node: Node.Index) bool {
    const ast = ctx.ast();
    if (ast.nodeTag(node) != .field_access) return false;
    const base, const field_token = ast.nodeData(node).node_and_token;
    if (!mem.eql(u8, ctx.semantic.tokenSlice(field_token), "testing")) return false;
    return isStd(ctx, base);
}

fn isStd(ctx: *LinterContext, node: Node.Index) bool {
    const ast = ctx.ast();
    var curr = node;
    var depth: usize = 0;
    while (depth < 16) : (depth += 1) {
        switch (ast.nodeTag(curr)) {
            .identifier => {
                const name = ctx.semantic.tokenSlice(ast.nodeMainToken(curr));
                if (mem.eql(u8, name, "std")) return true;
                curr = ast_utils.resolveConstAlias(ctx, curr) orelse return false;
            },
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                const name = ast.tokenSlice(ast.nodeMainToken(curr));
                return mem.eql(u8, name, "@import");
            },
            else => return false,
        }
    }
    return false;
}

/// A function or a type definition: the production declarations the test
/// section follows.
fn isCodeDecl(ctx: *LinterContext, decl: Node.Index) bool {
    const ast = ctx.ast();
    switch (ast.nodeTag(decl)) {
        .fn_decl => return true,
        else => {},
    }
    const var_decl = ast.fullVarDecl(decl) orelse return false;
    const init = var_decl.ast.init_node.unwrap() orelse return false;
    return isContainerDecl(ast.nodeTag(init));
}

fn isContainerDecl(tag: Node.Tag) bool {
    return switch (tag) {
        .container_decl,
        .container_decl_trailing,
        .container_decl_two,
        .container_decl_two_trailing,
        .container_decl_arg,
        .container_decl_arg_trailing,
        // Duplicated in mutual_type_cycles.zig: each rule file is compiled
        // standalone, so there is no shared module to import it from.
        .tagged_union,
        .tagged_union_trailing,
        .tagged_union_two,
        .tagged_union_two_trailing,
        .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing,
        => true,
        else => false,
    };
}

pub fn rule(self: *TestAliasPlacement) Rule {
    return Rule.init(self);
}

const support = @import("tests/test_alias_placement_support.zig");

test TestAliasPlacement {
    const testing = std.testing;
    var rule_impl = TestAliasPlacement{};
    const rule_value = rule_impl.rule();

    const pass = &[_][:0]const u8{
        // Alias in the test section, below the production code.
        \\const std = @import("std");
        \\const mem = std.mem;
        \\
        \\pub fn find(kind: []const u8) ?[]const u8 {
        \\    return if (kind.len == 0) null else kind;
        \\}
        \\
        \\const testing = std.testing;
        \\
        \\test "every kind describes itself" {
        \\    try testing.expect(mem.eql(u8, "a", "a"));
        \\}
        \\
        ,
        // A file with nothing but imports and tests already has the alias
        // directly above the tests.
        \\const std = @import("std");
        \\const testing = std.testing;
        \\
        \\test "adds" {
        \\    try testing.expect(1 + 1 == 2);
        \\}
        \\
        ,
        // No alias at all.
        \\const std = @import("std");
        \\test "adds" {
        \\    try std.testing.expect(1 + 1 == 2);
        \\}
        \\
        ,
        // No tests: there is no test section to place the alias in.
        \\const std = @import("std");
        \\const testing = std.testing;
        \\fn run() void {
        \\    _ = testing;
        \\}
        \\
        ,
        // A nested alias is not a root declaration.
        \\const std = @import("std");
        \\const Holder = struct {
        \\    const testing = std.testing;
        \\    fn expectTrue(value: bool) !void {
        \\        try testing.expect(value);
        \\    }
        \\};
        \\test "adds" {
        \\    try Holder.expectTrue(1 + 1 == 2);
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
            // Alias in the header, imports below it.
            .source =
            \\const std = @import("std");
            \\const testing = std.testing;
            \\const mem = std.mem;
            \\
            \\pub fn find(kind: []const u8) ?[]const u8 {
            \\    return if (kind.len == 0) null else kind;
            \\}
            \\
            \\test "every kind describes itself" {
            \\    try testing.expect(mem.eql(u8, "a", "a"));
            \\}
            \\
            ,
            .count = 1,
        },
        .{
            // Alias in the header, above a test helper.
            .source =
            \\const std = @import("std");
            \\const testing = std.testing;
            \\
            \\fn helper() void {}
            \\
            \\test "every kind describes itself" {
            \\    helper();
            \\    try testing.expect(true);
            \\}
            \\
            ,
            .count = 1,
        },
        .{
            // Alias in the header, above a type declaration.
            .source =
            \\const std = @import("std");
            \\const testing = std.testing;
            \\
            \\const Holder = struct {
            \\    value: u8 = 0,
            \\};
            \\
            \\test "adds" {
            \\    const holder = Holder{};
            \\    try testing.expect(holder.value == 0);
            \\}
            \\
            ,
            .count = 1,
        },
        .{
            // Alias in the header, above a `union(enum)` declaration.
            .source =
            \\const std = @import("std");
            \\const testing = std.testing;
            \\
            \\const Shape = union(enum) {
            \\    circle: f32,
            \\    square: f32,
            \\};
            \\
            \\test "adds" {
            \\    const shape: Shape = .{ .circle = 1 };
            \\    try testing.expect(shape.circle == 1);
            \\}
            \\
            ,
            .count = 1,
        },
        .{
            // Alias after the first test.
            .source =
            \\const std = @import("std");
            \\
            \\fn helper() void {}
            \\
            \\test "first" {
            \\    helper();
            \\    try std.testing.expect(true);
            \\}
            \\
            \\const testing = std.testing;
            \\
            \\test "second" {
            \\    try testing.expect(true);
            \\}
            \\
            ,
            .count = 1,
        },
        .{
            // Alias reached through an alias of `std` is still the alias.
            .source =
            \\const std = @import("std");
            \\const s = std;
            \\const testing = s.testing;
            \\const mem = std.mem;
            \\
            \\pub fn find(kind: []const u8) ?[]const u8 {
            \\    return if (kind.len == 0) null else kind;
            \\}
            \\
            \\test "adds" {
            \\    try testing.expect(mem.eql(u8, "a", "a"));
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
