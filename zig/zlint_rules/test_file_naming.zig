//! Checks the local shape of dedicated tests, shared fixtures, test suite
//! roots, and test build steps. Legacy test-like names are always errors.
//! For ordinary names, only diagnose files that are clearly test-only from
//! their declarations. Import boundaries are checked separately by the
//! dependency analyzer.

const std = @import("std");
const mem = std.mem;
const zlint = @import("zlint");

const Rule = zlint.linter.rule.Rule;
const LinterContext = zlint.linter.lint_context;
const Ast = zlint.Semantic.Ast;
const Node = Ast.Node;
const TestFileNaming = @This();

pub const meta: Rule.Meta = .{
    .name = "test-file-naming",
    .category = .style,
    .default = .off,
};

pub fn runOnce(_: *const TestFileNaming, ctx: *LinterContext) void {
    const pathname = ctx.source.pathname orelse return;
    const basename = if (mem.findScalarLast(u8, pathname, '/')) |slash| pathname[slash + 1 ..] else pathname;
    const ast = ctx.ast();
    const decls = ast.rootDecls();
    const anchor = if (decls.len == 0) Node.Index.root else decls[0];
    if (isLegacyTestName(basename)) {
        report(ctx, anchor, "use <subject>_test.zig for tests, <subject>_fixtures_test.zig for fixtures, <subject>_test_root.zig for suite registration, or <subject>_test_steps.zig for build wiring");
        return;
    }

    if (mem.endsWith(u8, basename, "_test_root.zig")) {
        if (!isRegistrationRoot(ast, decls)) {
            report(ctx, anchor, "test roots must consist of comptime or anonymous test blocks that only register imports");
        }
        return;
    }

    const has_tests = hasTestDecl(ast, decls);
    if (mem.endsWith(u8, basename, "_test_steps.zig")) {
        if (has_tests) {
            report(ctx, anchor, "test build steps configure the build; put test declarations in a separate test file");
        } else if (!hasPublicDecl(ast, decls)) {
            report(ctx, anchor, "test build steps must expose a public build API");
        }
        return;
    }
    if (mem.endsWith(u8, basename, "_fixtures_test.zig")) {
        if (has_tests) {
            report(ctx, anchor, "fixture modules contain no tests; put tests in <subject>_test.zig");
        } else if (!hasPublicDecl(ast, decls)) {
            report(ctx, anchor, "shared fixture modules must expose public helpers");
        }
        return;
    }
    if (mem.endsWith(u8, basename, "_test.zig")) {
        if (isRegistrationRoot(ast, decls)) {
            report(ctx, anchor, "name a file that only registers tests <subject>_test_root.zig");
        } else if (!has_tests) {
            report(ctx, anchor, "dedicated test files must contain tests; name shared fixtures <subject>_fixtures_test.zig");
        } else if (hasPublicDecl(ast, decls)) {
            report(ctx, anchor, "test file exposes public helpers; move shared fixtures to <subject>_fixtures_test.zig");
        }
        return;
    }
    if (isRegistrationRoot(ast, decls)) {
        report(ctx, anchor, "name a file that only registers tests <subject>_test_root.zig");
    } else if (has_tests and onlyTestsAndImports(ast, decls)) {
        report(ctx, anchor, "name dedicated test files <subject>_test.zig");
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

fn hasTestDecl(ast: *const Ast, decls: []const Node.Index) bool {
    for (decls) |decl| {
        if (ast.nodeTag(decl) == .test_decl) return true;
    }
    return false;
}

fn hasPublicDecl(ast: *const Ast, decls: []const Node.Index) bool {
    var fbuf: [1]Node.Index = undefined;
    for (decls) |decl| {
        switch (ast.nodeTag(decl)) {
            .fn_decl => {
                const proto = ast.fullFnProto(&fbuf, decl) orelse continue;
                if (proto.visib_token != null) return true;
            },
            .simple_var_decl, .global_var_decl, .local_var_decl, .aligned_var_decl => {
                const var_decl = ast.fullVarDecl(decl) orelse continue;
                if (var_decl.visib_token != null) return true;
            },
            else => {},
        }
    }
    return false;
}

fn isRegistrationRoot(ast: *const Ast, decls: []const Node.Index) bool {
    if (decls.len == 0) return false;
    for (decls) |decl| {
        const block = switch (ast.nodeTag(decl)) {
            .@"comptime" => ast.nodeData(decl).node,
            .test_decl => blk: {
                const name, const body = ast.nodeData(decl).opt_token_and_node;
                if (name.unwrap() != null) return false;
                break :blk body;
            },
            else => return false,
        };
        var buffer: [2]Node.Index = undefined;
        const statements = ast.blockStatements(&buffer, block) orelse return false;
        if (statements.len == 0) return false;
        for (statements) |statement| {
            if (ast.nodeTag(statement) != .assign) return false;
            const lhs, const rhs = ast.nodeData(statement).node_and_node;
            if (ast.nodeTag(lhs) != .identifier or
                !mem.eql(u8, ast.tokenSlice(ast.nodeMainToken(lhs)), "_") or
                !isRegistrationImport(ast, rhs)) return false;
        }
    }
    return true;
}

fn isImport(ast: *const Ast, node: Node.Index) bool {
    var buffer: [2]Node.Index = undefined;
    const args = ast.builtinCallParams(&buffer, node) orelse return false;
    return args.len == 1 and ast.nodeTag(args[0]) == .string_literal and
        mem.eql(u8, ast.tokenSlice(ast.nodeMainToken(node)), "@import");
}

fn isRegistrationImport(ast: *const Ast, expression: Node.Index) bool {
    var node = expression;
    while (ast.nodeTag(node) == .field_access) {
        node = ast.nodeData(node).node_and_token[0];
    }
    return isImport(ast, node);
}

fn onlyTestsAndImports(ast: *const Ast, decls: []const Node.Index) bool {
    for (decls) |decl| {
        if (ast.nodeTag(decl) == .test_decl) continue;
        const variable = ast.fullVarDecl(decl) orelse return false;
        if (variable.visib_token != null) return false;
        const init = variable.ast.init_node.unwrap() orelse return false;
        if (!isImport(ast, init)) return false;
    }
    return true;
}

pub fn rule(self: *TestFileNaming) Rule {
    return Rule.init(self);
}

const support = @import("tests/test_file_naming_support.zig");

test TestFileNaming {
    const allocator = std.testing.allocator;
    var impl = TestFileNaming{};
    const r = impl.rule();
    const tests = "test \"works\" {}\n";
    const fixtures = "pub fn fixture() void {}\n";
    const public_tests = "pub fn helper() void {}\ntest \"works\" {}\n";
    try support.expectPassPath(allocator, r, "src/new_test.zig", tests);
    try support.expectPassPath(allocator, r, "src/item_fixtures_test.zig", fixtures);
    try support.expectPassPath(allocator, r, "src/types_fixtures_test.zig", "pub const Helper = struct {};\n");
    try support.expectPassPath(allocator, r, "src/fixture.zig", fixtures);
    try support.expectPassPath(allocator, r, "src/private.zig", "fn value() u8 { return 1; }\ntest \"value\" { _ = value(); }\n");
    try support.expectPassPath(allocator, r, "src/public.zig", public_tests);
    try support.expectPassPath(allocator, r, "src/root_test_root.zig", "test { _ = @import(\"item_test.zig\"); }\n");
    try support.expectPassPath(allocator, r, "src/comptime_test_root.zig", "comptime { _ = @import(\"item.zig\").nested; }\n");
    try support.expectPassPath(allocator, r, "build/library_test_steps.zig", "pub fn add() void {}\n");
    try support.expectPassPath(allocator, r, "src/entry.zig", "export fn entry() void {}\ntest \"works\" {}\n");
    try support.expectPassPath(allocator, r, "src/module_entry.zig", "fn entry() void {}\ncomptime { @export(&entry, .{ .name = \"entry\" }); }\ntest \"works\" {}\n");
    try support.expectFailCountPath(allocator, r, "src/new_tests.zig", tests, 1);
    try support.expectFailCountPath(allocator, r, "build/library_tests.zig", fixtures, 1);
    try support.expectFailCountPath(allocator, r, "src/test_support.zig", tests, 1);
    try support.expectFailCountPath(allocator, r, "src/item_test_fixtures.zig", tests, 1);
    try support.expectFailCountPath(allocator, r, "src/test_fixtures.zig", tests, 1);
    try support.expectFailCountPath(allocator, r, "src/scale_test_fixture.zig", fixtures, 1);
    try support.expectFailCountPath(allocator, r, "src/tests.zig", tests, 1);
    try support.expectFailCountPath(allocator, r, "src/helpers.zig", tests, 1);
    try support.expectFailCountPath(allocator, r, "src/unnamed.zig", "const std = @import(\"std\");\ntest \"works\" { _ = std; }\n", 1);
    try support.expectFailCountPath(allocator, r, "src/comptime_root.zig", "comptime { _ = @import(\"item_test.zig\"); }\n", 1);
    try support.expectFailCountPath(allocator, r, "src/item_fixtures_test.zig", tests, 1);
    try support.expectFailCountPath(allocator, r, "src/api_test.zig", fixtures, 1);
    try support.expectFailCountPath(allocator, r, "src/helper_test.zig", public_tests, 1);
    try support.expectFailCountPath(allocator, r, "src/empty_fixtures_test.zig", "const std = @import(\"std\");\n", 1);
    try support.expectFailCountPath(allocator, r, "src/empty_test.zig", "", 1);
    try support.expectFailCountPath(allocator, r, "src/root_test.zig", "comptime { _ = @import(\"item_test.zig\"); }\n", 1);
    try support.expectFailCountPath(allocator, r, "src/behavior_test_root.zig", tests, 1);
    try support.expectFailCountPath(allocator, r, "src/mixed_test_root.zig", "test { _ = @import(\"item.zig\"); _ = 123; }\n", 1);
    try support.expectFailCountPath(allocator, r, "src/helper_test_root.zig", "const helper = 1;\ncomptime { _ = @import(\"item.zig\"); }\n", 1);
    try support.expectFailCountPath(allocator, r, "src/empty_test_root.zig", "", 1);
    try support.expectFailCountPath(allocator, r, "src/empty_block_test_root.zig", "test {}\n", 1);
    try support.expectFailCountPath(allocator, r, "src/call_test_root.zig", "test { _ = @import(\"item.zig\").run(); }\n", 1);
    try support.expectFailCountPath(allocator, r, "build/check_test_steps.zig", public_tests, 1);
    try support.expectFailCountPath(allocator, r, "build/no_api_test_steps.zig", "fn add() void {}\n", 1);
}
