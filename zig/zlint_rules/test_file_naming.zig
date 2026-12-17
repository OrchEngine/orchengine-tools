//! Checks that test-only files are named for how they are treated: files
//! containing tests and no production API are `<subject>_test.zig`; shared
//! fixture modules are `<subject>_fixtures_test.zig` and contain no tests.
//! Legacy test-like names are reported unless grandfathered through
//! `allow_paths`. Off by default: an arbitrary pub-API module cannot be
//! distinguished from a production library without cross-file graph analysis.

const std = @import("std");
const mem = std.mem;
const zlint = @import("zlint");

const Rule = zlint.linter.rule.Rule;
const LinterContext = zlint.linter.lint_context;
const Ast = zlint.Semantic.Ast;
const Node = Ast.Node;
const TestFileNaming = @This();

allow_paths: []const []const u8 = &.{},

pub const meta: Rule.Meta = .{
    .name = "test-file-naming",
    .category = .style,
    .default = .off,
};

pub fn runOnce(self: *const TestFileNaming, ctx: *LinterContext) void {
    const pathname = ctx.source.pathname orelse return;
    for (self.allow_paths) |allowed| {
        if (mem.eql(u8, pathname, allowed)) return;
        if (mem.endsWith(u8, pathname, allowed) and pathname.len > allowed.len and
            pathname[pathname.len - allowed.len - 1] == '/') return;
    }
    const basename = if (mem.findScalarLast(u8, pathname, '/')) |slash| pathname[slash + 1 ..] else pathname;
    const decls = ctx.ast().rootDecls();
    if (decls.len == 0) return;
    if (isLegacyTestName(basename)) {
        report(ctx, decls[0], "name test-only files <subject>_test.zig and shared fixtures <subject>_fixtures_test.zig; grandfather existing files in allow_paths");
        return;
    }

    const has_tests = hasTestDecl(ctx, decls);
    const has_public = hasPublicDecl(ctx, decls);
    const has_entry = hasProductionEntry(ctx, decls);
    const is_test = mem.endsWith(u8, basename, "_test.zig");
    const is_fixture = mem.endsWith(u8, basename, "_fixtures_test.zig");

    if (is_fixture) {
        if (has_tests) {
            report(ctx, decls[0], "fixture modules contain no tests; name test files <subject>_test.zig");
        } else if (!has_public) {
            report(ctx, decls[0], "shared fixture modules expose public helpers; name test roots <subject>_test.zig");
        }
        return;
    }
    if (!is_test) {
        if (has_tests and !has_public and !has_entry) {
            report(ctx, decls[0], "test-only file contains tests; name test files <subject>_test.zig");
        }
        return;
    }
    if (!has_tests and has_public) {
        report(ctx, decls[0], "test file has no tests and exposes public helpers; name shared fixture modules <subject>_fixtures_test.zig");
    } else if (has_tests and has_public) {
        report(ctx, decls[0], "test file exposes public helpers; move shared fixtures to <subject>_fixtures_test.zig");
    }
}

fn report(ctx: *LinterContext, decl: Node.Index, comptime message: []const u8) void {
    ctx.report(ctx.diagnostic(message, .{ctx.spanN(decl)}));
}

fn isLegacyTestName(basename: []const u8) bool {
    return mem.endsWith(u8, basename, "_tests.zig") or
        mem.eql(u8, basename, "tests.zig") or
        mem.endsWith(u8, basename, "_test_support.zig") or
        mem.eql(u8, basename, "test_support.zig") or
        mem.endsWith(u8, basename, "_test_fixtures.zig") or
        mem.eql(u8, basename, "test_fixtures.zig") or
        mem.endsWith(u8, basename, "_test_fixture.zig") or
        mem.eql(u8, basename, "test_fixture.zig");
}

fn hasTestDecl(ctx: *LinterContext, decls: []const Node.Index) bool {
    const ast = ctx.ast();
    for (decls) |decl| {
        if (ast.nodeTag(decl) == .test_decl) return true;
    }
    return false;
}

fn hasPublicDecl(ctx: *LinterContext, decls: []const Node.Index) bool {
    const ast = ctx.ast();
    var fbuf: [1]Node.Index = undefined;
    for (decls) |decl| {
        switch (ast.nodeTag(decl)) {
            .fn_decl => {
                const proto = ast.fullFnProto(&fbuf, decl) orelse continue;
                if (proto.visib_token != null) return true;
            },
            .simple_var_decl, .global_var_decl, .local_var_decl, .aligned_var_decl => {
                const var_decl = ast.fullVarDecl(decl) orelse continue;
                const mut = var_decl.ast.mut_token;
                if (mut > 0 and mem.eql(u8, ctx.semantic.tokenSlice(mut - 1), "pub")) return true;
            },
            else => {},
        }
    }
    return false;
}

fn hasProductionEntry(ctx: *LinterContext, decls: []const Node.Index) bool {
    const ast = ctx.ast();
    var fbuf: [1]Node.Index = undefined;
    for (decls) |decl| {
        if (ast.nodeTag(decl) != .fn_decl) continue;
        const proto = ast.fullFnProto(&fbuf, decl) orelse continue;
        if (proto.name_token) |name_tok| {
            if (mem.eql(u8, ctx.semantic.tokenSlice(name_tok), "main")) return true;
        }
        if (proto.extern_export_inline_token) |tok| {
            const modifier = ctx.semantic.tokenSlice(tok);
            if (mem.eql(u8, modifier, "export") or mem.eql(u8, modifier, "extern")) return true;
        }
    }
    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        switch (tag) {
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                const node: Node.Index = @fromBackingInt(@intCast(raw));
                if (mem.eql(u8, ctx.semantic.tokenSlice(ast.nodeMainToken(node)), "@export")) return true;
            },
            else => {},
        }
    }
    return false;
}

pub fn rule(self: *TestFileNaming) Rule {
    return Rule.init(self);
}

const support = @import("tests/test_file_naming_support.zig");

test TestFileNaming {
    const allocator = std.testing.allocator;
    var impl = TestFileNaming{ .allow_paths = &.{"src/legacy_tests.zig"} };
    const r = impl.rule();
    const tests = "test \"works\" {}\n";
    const fixtures = "pub fn fixture() void {}\n";
    const public_tests = "pub fn helper() void {}\ntest \"works\" {}\n";
    try support.expectPassPath(allocator, r, "src/new_test.zig", tests);
    try support.expectPassPath(allocator, r, "src/item_fixtures_test.zig", fixtures);
    try support.expectPassPath(allocator, r, "src/types_fixtures_test.zig", "pub const Helper = struct {};\n");
    try support.expectPassPath(allocator, r, "/repo/src/legacy_tests.zig", tests);
    try support.expectPassPath(allocator, r, "src/fixture.zig", fixtures);
    try support.expectPassPath(allocator, r, "src/root_test.zig", "test { _ = @import(\"item_test.zig\"); }\n");
    try support.expectPassPath(allocator, r, "src/entry.zig", "export fn entry() void {}\ntest \"works\" {}\n");
    try support.expectPassPath(allocator, r, "src/module_entry.zig", "fn entry() void {}\ncomptime { @export(&entry, .{ .name = \"entry\" }); }\ntest \"works\" {}\n");
    try support.expectFailCountPath(allocator, r, "src/new_tests.zig", tests, 1);
    try support.expectFailCountPath(allocator, r, "src/otherlegacy_tests.zig", tests, 1);
    try support.expectFailCountPath(allocator, r, "src/test_support.zig", tests, 1);
    try support.expectFailCountPath(allocator, r, "src/item_test_fixtures.zig", tests, 1);
    try support.expectFailCountPath(allocator, r, "src/test_fixtures.zig", tests, 1);
    try support.expectFailCountPath(allocator, r, "src/scale_test_fixture.zig", fixtures, 1);
    try support.expectFailCountPath(allocator, r, "src/tests.zig", tests, 1);
    try support.expectFailCountPath(allocator, r, "src/helpers.zig", tests, 1);
    try support.expectFailCountPath(allocator, r, "src/item_fixtures_test.zig", tests, 1);
    try support.expectFailCountPath(allocator, r, "src/api_test.zig", fixtures, 1);
    try support.expectFailCountPath(allocator, r, "src/helper_test.zig", public_tests, 1);
    try support.expectFailCountPath(allocator, r, "src/empty_fixtures_test.zig", "const std = @import(\"std\");\n", 1);
}
