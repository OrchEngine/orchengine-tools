//! ## What This Rule Does
//!
//! Flags raw pointer casts. The project should route type-erased vtable
//! contexts through one audited `fromOpaque` helper. Off by default; enabled by
//! `zlint.json`.

const std = @import("std");
const mem = std.mem;
const zlint = @import("zlint");

const Rule = zlint.linter.rule.Rule;
const NodeWrapper = zlint.linter.rule.NodeWrapper;
const LinterContext = zlint.linter.lint_context;

const ForbidCasts = @This();

allow_tests: bool = true,
allow_paths: []const []const u8 = &[_][]const u8{},

pub const meta: Rule.Meta = .{
    .name = "forbid-casts",
    .category = .restriction,
    .default = .off,
};

fn isBuiltinCall(tag: zlint.Semantic.Ast.Node.Tag) bool {
    return switch (tag) {
        .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => true,
        else => false,
    };
}

fn banned(name: []const u8) bool {
    return mem.eql(u8, name, "@ptrCast") or
        mem.eql(u8, name, "@alignCast") or
        mem.eql(u8, name, "@constCast") or
        mem.eql(u8, name, "@intFromPtr") or
        mem.eql(u8, name, "@ptrFromInt");
}

/// True when `pathname` names the file `allowed`: both are equal, or `allowed`
/// is a trailing run of whole path components. A leading `./` is ignored on
/// both sides, so `ok.zig` matches `src/ok.zig` but not `src/notok.zig`.
fn pathMatches(pathname: []const u8, allowed: []const u8) bool {
    const path = trimDotSlash(pathname);
    const want = trimDotSlash(allowed);
    if (want.len == 0) return false;
    if (mem.eql(u8, path, want)) return true;
    if (path.len <= want.len) return false;
    if (!mem.endsWith(u8, path, want)) return false;
    return path[path.len - want.len - 1] == '/';
}

fn trimDotSlash(path: []const u8) []const u8 {
    var rest = path;
    while (mem.startsWith(u8, rest, "./")) rest = rest["./".len..];
    return rest;
}

/// Absolute real path of the linted file, or null when it cannot be resolved
/// (an in-memory source, or a file that no longer exists). This is what makes a
/// repo-relative entry match when zlint runs from a subdirectory. The caller
/// frees the result with `ctx.gpa`.
fn realSourcePath(ctx: *LinterContext) ?[:0]u8 {
    const pathname = ctx.source.pathname orelse return null;
    if (pathname.len == 0) return null;
    return std.Io.Dir.cwd().realPathFileAlloc(ctx.io, pathname, ctx.gpa) catch null;
}

/// True when the linted file is named by `allow_paths`, either as given on the
/// command line or by its real path (so the answer does not depend on the cwd).
fn pathAllowed(self: *const ForbidCasts, ctx: *LinterContext) bool {
    if (self.allow_paths.len == 0) return false;
    const pathname = ctx.source.pathname orelse "";
    for (self.allow_paths) |allowed| {
        if (pathMatches(pathname, allowed)) return true;
    }
    const real = realSourcePath(ctx) orelse return false;
    defer ctx.gpa.free(real);
    for (self.allow_paths) |allowed| {
        if (pathMatches(real, allowed)) return true;
    }
    return false;
}

pub fn runOnNode(self: *const ForbidCasts, wrapper: NodeWrapper, ctx: *LinterContext) void {
    if (!isBuiltinCall(wrapper.node.tag)) return;
    if (self.allow_tests and zlint.linter.ast_utils.isInTest(ctx, wrapper.idx)) return;

    const ast = ctx.ast();
    const name = ast.tokenSlice(wrapper.node.main_token);
    if (!banned(name)) return;
    if (self.pathAllowed(ctx)) return;

    ctx.report(ctx.diagnosticf(
        "raw `{s}` is not allowed outside the audited opaque-cast helper",
        .{name},
        .{ctx.spanT(wrapper.node.main_token)},
    ));
}

pub fn rule(self: *ForbidCasts) Rule {
    return Rule.init(self);
}

const support = @import("tests/forbid_casts_support.zig");

test ForbidCasts {
    const t = std.testing;
    const source =
        \\const Ctx = struct {};
        \\fn from(ptr: *anyopaque) *Ctx {
        \\    return @ptrCast(@alignCast(ptr));
        \\}
        \\
    ;
    const findings = 2;

    var plain = ForbidCasts{};
    try support.expectFailCount(t.allocator, plain.rule(), source, findings);

    const allow = [_][]const u8{"ok.zig"};
    var allowing = ForbidCasts{ .allow_paths = &allow };
    const allowed = [_][]const u8{ "ok.zig", "./ok.zig", "src/ok.zig", "./src/ok.zig", "/abs/repo/src/ok.zig" };
    for (allowed) |path| {
        try support.expectPassAt(t.allocator, allowing.rule(), source, path);
    }

    // A plain suffix match used to exempt `notok.zig` too.
    const denied = [_][]const u8{ "notok.zig", "src/notok.zig", "src/ok.zig.bak", "" };
    for (denied) |path| {
        try support.expectFailCountAt(t.allocator, allowing.rule(), source, findings, path);
    }

    // Multi-component entries keep matching exactly the file they name.
    const nested = [_][]const u8{"src/runner/backend.zig"};
    var nested_rule = ForbidCasts{ .allow_paths = &nested };
    try support.expectPassAt(t.allocator, nested_rule.rule(), source, "src/runner/backend.zig");
    try support.expectPassAt(t.allocator, nested_rule.rule(), source, "/abs/repo/src/runner/backend.zig");
    try support.expectFailCountAt(t.allocator, nested_rule.rule(), source, findings, "src/runner/xbackend.zig");
    try support.expectFailCountAt(t.allocator, nested_rule.rule(), source, findings, "src/other/backend.zig");

    // Run from a subdirectory, the given path lacks the repo prefix; the real
    // path of a file that exists restores it. `build.zig` is in the test cwd.
    const cwd = try std.process.currentPathAlloc(std.testing.io, t.allocator);
    defer t.allocator.free(cwd);
    const base = std.Io.Dir.path.basename(cwd);
    const via_cwd = try t.allocator.print("{s}/build.zig", .{base});
    defer t.allocator.free(via_cwd);
    const cwd_allow = [_][]const u8{via_cwd};
    var cwd_rule = ForbidCasts{ .allow_paths = &cwd_allow };
    try support.expectPassAt(t.allocator, cwd_rule.rule(), source, "build.zig");
    try support.expectFailCountAt(t.allocator, cwd_rule.rule(), source, findings, "missing.zig");
}
