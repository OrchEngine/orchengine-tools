//! ## What This Rule Does
//!
//! Implements the assertion-density rule from `docs/code-style-guide.md` §11:
//!
//! > Every non-trivial function should average at least two assertions, and a
//! > non-trivial function with none is under-specified.
//!
//! The rule adapts JPL Rule 16: a non-trivial function needs one check. Set
//! `min_density` to 2 to enforce the Power of Ten two-per-function average.
//!
//! A function is non-trivial when it has at least `min_complexity` cyclomatic
//! complexity. Line count does not make a function non-trivial, so a long
//! straight-line function stays trivial.
//!
//! A check is either a `std.debug.assert` call (including the common
//! `const assert = std.debug.assert;` alias) or any explicit error: `error.X`,
//! a named `Error.X` set value, or a propagated error such as `return err` from
//! a `catch |err|` or `else |err|` capture. Every form is a recovery path.
//!
//! Failure channels that are not Zig errors also count: `@compileError` and an
//! explicit failure status assigned to `.status` (`.forbidden`, `.failed`, ...).
//! These are the equivalents of an error return in compile-time and HTTP code.
//!
//! JPL Rule 16 defines an assertion as a checked condition with recovery, so an
//! error return is the recovery half of the same pattern. Assertions document
//! programmer invariants; error returns cover recoverable input.
//!
//! The rule reports:
//!
//! - a non-trivial function with no checks (the hard finding);
//! - a file whose check density is below `min_density` (advisory; only checked
//!   when `min_density` is greater than 1).
//!
//! ## Baseline
//!
//! `baseline` grandfathers existing zero-check functions:
//!
//! ```json
//! "assert-density": ["error", {
//!   "baseline": [
//!     { "file": "src/foo.zig", "function": "parse", "hash": "0x1a2b3c4d5e6f7890" }
//!   ]
//! }]
//! ```
//!
//! A baselined function is reported as a warning instead of the configured
//! severity. The hash covers the function's token stream, so editing the
//! function invalidates the entry and the finding becomes an error again. The
//! diagnostic message carries the fingerprint for the baseline generator.
//!
//! `file` is repo-relative and matches the linted path on whole components, so
//! `src/foo.zig` also matches `./src/foo.zig` and `/abs/repo/src/foo.zig`. That
//! keeps the baseline valid from a subdirectory or with absolute paths.
//!
//! ## Suppression
//!
//! Use zlint's disable directives for one-off exceptions, with a reason:
//!
//! ```zig
//! // zlint-disable-next-line assert-density -- CLI dispatch, no invariants
//! fn dispatch(...) void { ... }
//! ```
//!
//! `// zlint-disable assert-density -- <reason>` disables the rule for the file.
//!
//! This rule is off by default and enabled by the project's `zlint.json`.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const zlint = @import("zlint");

const Ast = zlint.Semantic.Ast;
const Rule = zlint.linter.rule.Rule;
const LinterContext = zlint.linter.lint_context;
const Severity = zlint.linter.Error.Severity;
const ast_utils = zlint.linter.ast_utils;

const AssertDensity = @This();

/// Total checks must be at least `min_density * non-trivial functions`.
/// Defaults to 1, JPL Rule 16's per-function floor. Set to 2 for the Power of
/// Ten average. Values at or below 1 disable the advisory warning.
min_density: u32 = 1,
/// Functions at or above this complexity are non-trivial.
min_complexity: u32 = 5,
allow_tests: bool = true,
/// Grandfathered zero-check functions. See the module docs.
baseline: []const BaselineEntry = &.{},

pub const BaselineEntry = struct {
    file: []const u8,
    function: []const u8,
    hash: []const u8,
};

pub const meta: Rule.Meta = .{
    .name = "assert-density",
    .category = .style,
    .default = .off,
};

pub fn runOnce(self: *const AssertDensity, ctx: *LinterContext) void {
    const ast = ctx.ast();
    const nodes = ctx.semantic.nodes();
    const path = ctx.source.pathname orelse "";

    var non_trivial: u32 = 0;
    var total_checks: u32 = 0;
    var first_function: ?Ast.Node.Index = null;
    var nested: std.ArrayList(TokenRange) = .empty;
    defer nested.deinit(ctx.gpa);

    for (0..nodes.len) |i| {
        const idx: Ast.Node.Index = @fromBackingInt(@intCast(i));
        const node = nodes.get(i);
        if (node.tag != .fn_decl) continue;
        if (self.allow_tests and ast_utils.isInTest(ctx, idx)) continue;

        var proto_buf: [1]Ast.Node.Index = undefined;
        const proto = ast.fullFnProto(&proto_buf, idx) orelse continue;
        const name_token = proto.name_token orelse continue;

        const first = ast.firstToken(idx);
        const last = ast.lastToken(idx);
        // A function's checks and branches exclude the functions nested in it.
        nested.clearRetainingCapacity();
        collectNestedFns(ctx, idx, &nested) catch nested.clearRetainingCapacity();
        const check_count = countChecks(ast, first, last, nested.items);
        const complexity = complexityOf(ast, first, last, nested.items);
        const lines = linesOf(ctx, first, last);

        if (complexity < self.min_complexity) continue;

        non_trivial += 1;
        total_checks += check_count;
        if (first_function == null) first_function = idx;
        if (check_count != 0) continue;

        const name = ast.tokenSlice(name_token);
        const fingerprint = fingerprintOf(ast, first, last);
        var fingerprint_buf: [18]u8 = undefined;
        const fingerprint_text = mem.print(&fingerprint_buf, "0x{x}", .{fingerprint}) catch unreachable;
        const diag = ctx.diagnosticf(
            "function `{s}` has no assertions or error returns ({d} lines, complexity {d}, fingerprint {s})",
            .{ name, lines, complexity, fingerprint_text },
            .{ctx.spanN(idx)},
        );

        if (isBaselined(ctx, self.baseline, path, name, fingerprint_text)) {
            reportAt(ctx, diag, .warning);
        } else {
            ctx.report(diag);
        }
    }

    if (non_trivial == 0) return;
    if (self.min_density <= 1) return;
    if (total_checks >= self.min_density * non_trivial) return;

    const diag = ctx.diagnosticf(
        "assertion density is below the minimum ({d} checks across {d} non-trivial functions, minimum {d} per function)",
        .{ total_checks, non_trivial, self.min_density },
        .{ctx.spanN(first_function.?)},
    );
    // Density is a ratchet, not the hard gate; the zero-check floor above is.
    reportAt(ctx, diag, .warning);
}

fn isBaselined(
    ctx: *LinterContext,
    entries: []const BaselineEntry,
    path: []const u8,
    function: []const u8,
    hash: []const u8,
) bool {
    var real: ?[:0]u8 = null;
    defer if (real) |resolved| ctx.gpa.free(resolved);
    var resolved_once = false;

    for (entries) |entry| {
        if (!mem.eql(u8, entry.hash, hash)) continue;
        if (!mem.eql(u8, entry.function, function)) continue;
        if (pathMatches(path, entry.file)) return true;
        // Resolve lazily, only for an entry whose function and hash already match.
        if (!resolved_once) {
            resolved_once = true;
            real = realSourcePath(ctx);
        }
        if (real) |resolved| {
            if (pathMatches(resolved, entry.file)) return true;
        }
    }
    return false;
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

const capture_max = 16;

const TokenRange = struct { first: Ast.TokenIndex, last: Ast.TokenIndex };

/// Token ranges of the functions declared inside `outer`, such as methods of a
/// struct returned from a generic function. Their checks and branches belong
/// to those functions, not to `outer`.
fn collectNestedFns(
    ctx: *LinterContext,
    outer: Ast.Node.Index,
    ranges: *std.ArrayList(TokenRange),
) mem.Allocator.Error!void {
    const ast = ctx.ast();
    const outer_first = ast.firstToken(outer);
    const outer_last = ast.lastToken(outer);
    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        if (tag != .fn_decl) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        if (node == outer) continue;
        const first = ast.firstToken(node);
        const last = ast.lastToken(node);
        if (first < outer_first or last > outer_last) continue;
        try ranges.append(ctx.gpa, .{ .first = first, .last = last });
    }
}

/// The last token of the nested function containing `tok`, if any.
fn nestedEnd(ranges: []const TokenRange, tok: Ast.TokenIndex) ?Ast.TokenIndex {
    for (ranges) |range| {
        if (tok >= range.first and tok <= range.last) return range.last;
    }
    return null;
}

fn countChecks(
    ast: *const Ast,
    first: Ast.TokenIndex,
    last: Ast.TokenIndex,
    nested: []const TokenRange,
) u32 {
    var captures: [capture_max][]const u8 = undefined;
    var capture_count: usize = 0;
    var tok = first;
    while (tok <= last) : (tok += 1) {
        if (nestedEnd(nested, tok)) |end| {
            tok = end;
            continue;
        }
        if (!isErrorCaptureDecl(ast, tok, last) or capture_count == capture_max) continue;
        captures[capture_count] = ast.tokenSlice(tok + 2);
        capture_count += 1;
    }

    var count: u32 = 0;
    tok = first;
    while (tok <= last) : (tok += 1) {
        if (nestedEnd(nested, tok)) |end| {
            tok = end;
            continue;
        }
        if (isAssertCall(ast, tok, last) or
            isErrorValue(ast, tok, last) or
            isErrorSetValue(ast, tok, last) or
            isPropagatedError(ast, tok, last, captures[0..capture_count]) or
            isCompileError(ast, tok, last) or
            isFailureStatus(ast, tok, last))
        {
            count += 1;
        }
    }
    return count;
}

/// `catch |err|` and `else |err|`: a binding for an error payload.
fn isErrorCaptureDecl(ast: *const Ast, tok: Ast.TokenIndex, last: Ast.TokenIndex) bool {
    if (tok + 3 > last) return false;
    const tag = ast.tokenTag(tok);
    if (tag != .keyword_catch and tag != .keyword_else) return false;
    if (ast.tokenTag(tok + 1) != .pipe) return false;
    if (ast.tokenTag(tok + 2) != .identifier) return false;
    return ast.tokenTag(tok + 3) == .pipe;
}

/// A named error-set value, the project's `Error.X` convention, as in
/// `return self.fail(Error.InvalidWorkflow, ...)`.
fn isErrorSetValue(ast: *const Ast, tok: Ast.TokenIndex, last: Ast.TokenIndex) bool {
    if (tok + 2 > last) return false;
    if (ast.tokenTag(tok) != .identifier) return false;
    if (!mem.eql(u8, ast.tokenSlice(tok), "Error")) return false;
    if (ast.tokenTag(tok + 1) != .period) return false;
    return ast.tokenTag(tok + 2) == .identifier;
}

/// `return err` where `err` is a captured error, or the conventional `err`
/// binding, so a propagated error counts as the recovery.
fn isPropagatedError(
    ast: *const Ast,
    tok: Ast.TokenIndex,
    last: Ast.TokenIndex,
    captures: []const []const u8,
) bool {
    if (tok + 1 > last) return false;
    if (ast.tokenTag(tok) != .keyword_return) return false;
    if (ast.tokenTag(tok + 1) != .identifier) return false;
    const name = ast.tokenSlice(tok + 1);
    if (mem.eql(u8, name, "err")) return true;
    for (captures) |capture| {
        if (mem.eql(u8, capture, name)) return true;
    }
    return false;
}

/// Counts any error value, `error.X`, wherever it appears: `return error.X`,
/// `orelse error.X`, `else error.X`, or a comparison. This is the recovery half
/// of JPL Rule 16's `if (!c_assert(condition)) return ERROR;` pattern. Error
/// set declarations (`error{...}`) have no period and do not match.
fn isErrorValue(ast: *const Ast, tok: Ast.TokenIndex, last: Ast.TokenIndex) bool {
    if (tok + 2 > last) return false;
    if (ast.tokenTag(tok) != .keyword_error) return false;
    if (ast.tokenTag(tok + 1) != .period) return false;
    return ast.tokenTag(tok + 2) == .identifier;
}

/// Counts `std.debug.assert(...)` and the common `assert(...)` alias, which is
/// how most codebases import it.
fn isAssertCall(ast: *const Ast, tok: Ast.TokenIndex, last: Ast.TokenIndex) bool {
    if (tok + 1 > last) return false;
    if (ast.tokenTag(tok) != .identifier) return false;
    if (!mem.eql(u8, ast.tokenSlice(tok), "assert")) return false;
    return ast.tokenTag(tok + 1) == .l_paren;
}

/// A compile-time assertion: failing the build is the strongest recovery.
fn isCompileError(ast: *const Ast, tok: Ast.TokenIndex, last: Ast.TokenIndex) bool {
    _ = last;
    if (ast.tokenTag(tok) != .builtin) return false;
    return mem.eql(u8, ast.tokenSlice(tok), "@compileError");
}

/// Unambiguous failure statuses assigned to a response or result status field.
/// Success states (`ok`, `created`, `found`, ...) are deliberately excluded.
const failure_statuses = [_][]const u8{
    "bad_request",
    "forbidden",
    "unauthorized",
    "not_found",
    "conflict",
    "unsupported_media_type",
    "unprocessable_entity",
    "too_many_requests",
    "internal_server_error",
    "service_unavailable",
    "failed",
};

/// `.status = .forbidden` and friends: an HTTP or result failure response.
fn isFailureStatus(ast: *const Ast, tok: Ast.TokenIndex, last: Ast.TokenIndex) bool {
    if (tok + 3 > last) return false;
    if (ast.tokenTag(tok) != .identifier) return false;
    if (!mem.eql(u8, ast.tokenSlice(tok), "status")) return false;
    if (ast.tokenTag(tok + 1) != .equal) return false;
    if (ast.tokenTag(tok + 2) != .period) return false;
    if (ast.tokenTag(tok + 3) != .identifier) return false;
    const value = ast.tokenSlice(tok + 3);
    for (failure_statuses) |name| {
        if (mem.eql(u8, value, name)) return true;
    }
    return false;
}

fn complexityOf(
    ast: *const Ast,
    first: Ast.TokenIndex,
    last: Ast.TokenIndex,
    nested: []const TokenRange,
) u32 {
    var complexity: u32 = 1;
    var tok = first;
    while (tok <= last) : (tok += 1) {
        if (nestedEnd(nested, tok)) |end| {
            tok = end;
            continue;
        }
        switch (ast.tokenTag(tok)) {
            .keyword_if,
            .keyword_while,
            .keyword_for,
            .keyword_switch,
            .keyword_catch,
            .keyword_orelse,
            .keyword_and,
            .keyword_or,
            => complexity += 1,
            else => {},
        }
    }
    return complexity;
}

fn linesOf(ctx: *const LinterContext, first: Ast.TokenIndex, last: Ast.TokenIndex) u32 {
    const ast = ctx.ast();
    const start = ast.tokenToSpan(first).start;
    const end = ast.tokenToSpan(last).end;
    const text = ctx.source.text()[start..end];

    var lines: u32 = 1;
    for (text) |byte| {
        if (byte == '\n') lines += 1;
    }
    return lines;
}

/// Stable across formatting and comments; changes when the token stream changes.
pub fn fingerprintOf(ast: *const Ast, first: Ast.TokenIndex, last: Ast.TokenIndex) u64 {
    var hasher = std.hash.Wyhash.init(0);
    var tok = first;
    while (tok <= last) : (tok += 1) {
        hasher.update(ast.tokenSlice(tok));
        hasher.update(&[_]u8{0});
    }
    return hasher.final();
}

/// `zlint` applies the rule's configured severity in `_report`. Override the
/// diagnostic that was just appended so baselined findings stay visible as
/// warnings without changing the rule's severity for new findings.
fn reportAt(ctx: *LinterContext, diag: zlint.linter.Error, severity: Severity) void {
    const before = ctx.diagnostics.items.len;
    ctx.report(diag);
    if (ctx.diagnostics.items.len > before) {
        ctx.diagnostics.items[before].err.severity = severity;
    }
}

pub fn rule(self: *AssertDensity) Rule {
    return Rule.init(self);
}

const support = @import("tests/assert_density_support.zig");

test AssertDensity {
    const t = std.testing;

    const pass = &[_][:0]const u8{
        // Trivial accessor: short and straight-line.
        \\fn get(value: u32) u32 {
        \\    return value;
        \\}
        \\
        ,
        // Non-trivial (complexity five), two assertions, density met.
        \\fn parse(a: u32, b: u32) u32 {
        \\    std.debug.assert(a > 0);
        \\    std.debug.assert(b > 0);
        \\    if (a == 1) return 1;
        \\    if (a == 2) return 2;
        \\    if (a == 3) return 3;
        \\    if (a == 4) return 4;
        \\    return b;
        \\}
        \\
        ,
        // The common `const assert = std.debug.assert;` alias counts.
        \\const assert = std.debug.assert;
        \\fn aliased(a: u32, b: u32) u32 {
        \\    assert(a > 0);
        \\    assert(b > 0);
        \\    if (a == 1) return 1;
        \\    if (a == 2) return 2;
        \\    if (a == 3) return 3;
        \\    if (a == 4) return 4;
        \\    return b;
        \\}
        \\
        ,
        // One assertion is enough at the default density.
        \\fn one(a: u32) u32 {
        \\    std.debug.assert(a > 0);
        \\    if (a == 1) return 1;
        \\    if (a == 2) return 2;
        \\    if (a == 3) return 3;
        \\    if (a == 4) return 4;
        \\    return 0;
        \\}
        \\
        ,
        // An explicit error return is a check too (JPL Rule 16 recovery).
        \\fn fallible(a: u32) !u32 {
        \\    if (a == 1) return 1;
        \\    if (a == 2) return 2;
        \\    if (a == 3) return 3;
        \\    if (a == 4) return 4;
        \\    return error.Invalid;
        \\}
        \\
        ,
        // An error value in a switch `else` is a check even without `return`.
        \\fn lookup(value: u32) !u32 {
        \\    return switch (value) {
        \\        1 => 1,
        \\        2 => 2,
        \\        3 => 3,
        \\        4 => 4,
        \\        else => error.Missing,
        \\    };
        \\}
        \\
        ,
        // A named error-set value is a check: `return Error.X` in a helper style.
        \\fn named(value: u32) !u32 {
        \\    if (value == 1) return 1;
        \\    if (value == 2) return 2;
        \\    if (value == 3) return 3;
        \\    if (value == 4) return 4;
        \\    return Error.Invalid;
        \\}
        \\
        ,
        // A propagated captured error is a check: `catch |err| return err`.
        \\fn propagate(value: u32) !u32 {
        \\    if (value == 1) return 1;
        \\    if (value == 2) return 2;
        \\    if (value == 3) return 3;
        \\    const parsed = step(value) catch |problem| return problem;
        \\    return parsed;
        \\}
        \\
        ,
        // `@compileError` is a compile-time assertion.
        \\fn validated(comptime T: type) void {
        \\    if (@typeInfo(T) != .@"struct") @compileError("not a struct");
        \\    if (!@hasDecl(T, "Input")) @compileError("no Input");
        \\    if (!@hasDecl(T, "Output")) @compileError("no Output");
        \\    if (!@hasDecl(T, "run")) @compileError("no run");
        \\}
        \\
        ,
        // An explicit failure status is a check.
        \\fn guard(value: u32, res: *Response) !void {
        \\    if (value == 1) { res.status = .bad_request; return; }
        \\    if (value == 2) { res.status = .forbidden; return; }
        \\    if (value == 3) { res.status = .not_found; return; }
        \\    if (value == 4) { res.status = .conflict; return; }
        \\    return;
        \\}
        \\
        ,
        // Trivial (complexity two) even with two assertions; the rule stays quiet.
        \\fn pick(a: u32, b: u32) u32 {
        \\    std.debug.assert(a > 0);
        \\    std.debug.assert(b > 0);
        \\    if (a > b) return a;
        \\    return b;
        \\}
        \\
        ,
        // The inline directive suppresses both findings for the next function.
        \\// zlint-disable-next-line assert-density -- intentional dispatch
        \\fn dispatch(value: u32) u32 {
        \\    if (value == 1) return 1;
        \\    if (value == 2) return 2;
        \\    if (value == 3) return 3;
        \\    if (value == 4) return 4;
        \\    return 0;
        \\}
        \\
        ,
        // A generic wrapper: the nested methods are non-trivial on their own and
        // checked, and `Wrap` itself is trivial (complexity one).
        \\fn Wrap(comptime T: type) type {
        \\    _ = T;
        \\    return struct {
        \\        pub fn a(x: u32) !u32 {
        \\            if (x == 1) return 1;
        \\            if (x == 2) return 2;
        \\            if (x == 3) return 3;
        \\            if (x == 4) return 4;
        \\            return error.Invalid;
        \\        }
        \\    };
        \\}
        \\
        ,
        // Test-local functions are skipped.
        \\test "pick" {
        \\    const S = struct {
        \\        fn pick(a: u32) u32 {
        \\            if (a > 0) return a;
        \\            return 0;
        \\        }
        \\    };
        \\    _ = S;
        \\}
        \\
        ,
    };

    for (pass) |source| {
        var rule_impl = AssertDensity{};
        const rule_value = rule_impl.rule();
        try support.expectPass(t.allocator, rule_value, source);
    }

    // Non-trivial (complexity five), no checks: the hard finding.
    const failing =
        \\fn parse(value: u32) u32 {
        \\    if (value == 1) return 1;
        \\    if (value == 2) return 2;
        \\    if (value == 3) return 3;
        \\    if (value == 4) return 4;
        \\    return 0;
        \\}
        \\
    ;

    var fail_impl = AssertDensity{};
    try support.expectFailCount(t.allocator, fail_impl.rule(), failing, 1);

    // Nested methods are counted on their own: an unchecked method is the
    // only finding, and the checks inside a checked method do not make the
    // unchecked enclosing function look checked.
    const nested_unchecked =
        \\fn Wrap(comptime T: type) type {
        \\    _ = T;
        \\    return struct {
        \\        pub fn a(x: u32) u32 {
        \\            if (x == 1) return 1;
        \\            if (x == 2) return 2;
        \\            if (x == 3) return 3;
        \\            if (x == 4) return 4;
        \\            return 0;
        \\        }
        \\    };
        \\}
        \\
    ;
    try support.expectFailCount(t.allocator, fail_impl.rule(), nested_unchecked, 1);

    // A non-trivial function with no checks of its own is still reported when
    // a nested method has checks.
    const outer_unchecked =
        \\fn outer(x: u32) u32 {
        \\    const S = struct {
        \\        fn inner(y: u32) !u32 {
        \\            if (y == 0) return error.Zero;
        \\            return y;
        \\        }
        \\    };
        \\    _ = S;
        \\    if (x == 1) return 1;
        \\    if (x == 2) return 2;
        \\    if (x == 3) return 3;
        \\    if (x == 4) return 4;
        \\    return 0;
        \\}
        \\
    ;
    try support.expectFailCount(t.allocator, fail_impl.rule(), outer_unchecked, 1);

    // The two-per-function average is opt-in.
    var density_impl = AssertDensity{ .min_density = 2 };
    try support.expectFailCount(t.allocator, density_impl.rule(), failing, 2);

    // Grandfather the function: the zero-check finding becomes a warning.
    const diagnostics = (try support.run(t.allocator, fail_impl.rule(), failing)).?;
    defer support.deinit(t.allocator, diagnostics);

    const hash = fingerprintFromDiagnostics(diagnostics);
    const entries = [_]AssertDensity.BaselineEntry{
        .{ .file = "test.zig", .function = "parse", .hash = hash },
    };

    var baselined_impl = AssertDensity{ .baseline = &entries };
    const baselined_rule = baselined_impl.rule();
    const baselined = try support.run(t.allocator, baselined_rule, failing);
    defer if (baselined) |list| support.deinit(t.allocator, list);

    try t.expect(baselined != null);
    try t.expectEqual(@as(usize, 1), baselined.?.items.len);
    for (baselined.?.items) |diagnostic| {
        try t.expectEqual(Severity.warning, diagnostic.err.severity);
    }

    // Editing the function invalidates the baseline: the finding is an error.
    const edited =
        \\fn parse(value: u32) u32 {
        \\    if (value == 1) return 1;
        \\    if (value == 2) return 2;
        \\    if (value == 3) return 3;
        \\    if (value == 4) return 4;
        \\    return 1;
        \\    // Edited.
        \\}
        \\
    ;

    const edited_diagnostics = (try support.run(t.allocator, baselined_rule, edited)).?;
    defer support.deinit(t.allocator, edited_diagnostics);

    var errors: usize = 0;
    for (edited_diagnostics.items) |diagnostic| {
        if (diagnostic.err.severity == .err) errors += 1;
    }
    try t.expect(errors >= 1);

    // The baseline is repo-relative; it must match however the file is named.
    const baseline_paths = [_][]const u8{
        "test.zig",
        "./test.zig",
        "src/test.zig",
        "./src/test.zig",
        "/abs/repo/src/test.zig",
        "sub/../test.zig",
    };
    for (baseline_paths) |path| {
        try expectSeverityAt(t.allocator, baselined_rule, failing, path, .warning);
    }

    // Matching is by whole path components, not by string suffix.
    const other_paths = [_][]const u8{ "nottest.zig", "src/nottest.zig", "test.zig.bak", "" };
    for (other_paths) |path| {
        try expectSeverityAt(t.allocator, baselined_rule, failing, path, .err);
    }

    const nested_entries = [_]AssertDensity.BaselineEntry{
        .{ .file = "src/test.zig", .function = "parse", .hash = hash },
    };
    var nested_impl = AssertDensity{ .baseline = &nested_entries };
    try expectSeverityAt(t.allocator, nested_impl.rule(), failing, "/abs/repo/src/test.zig", .warning);
    try expectSeverityAt(t.allocator, nested_impl.rule(), failing, "test.zig", .err);
    try expectSeverityAt(t.allocator, nested_impl.rule(), failing, "other/test.zig", .err);

    // From a subdirectory the given path lacks the repo prefix; the real path of
    // a file that exists restores it. `build.zig` is in the test cwd.
    const cwd = try std.process.currentPathAlloc(std.testing.io, t.allocator);
    defer t.allocator.free(cwd);
    const via_cwd = try t.allocator.print("{s}/build.zig", .{std.Io.Dir.path.basename(cwd)});
    defer t.allocator.free(via_cwd);
    const cwd_entries = [_]AssertDensity.BaselineEntry{
        .{ .file = via_cwd, .function = "parse", .hash = hash },
    };
    var cwd_impl = AssertDensity{ .baseline = &cwd_entries };
    try expectSeverityAt(t.allocator, cwd_impl.rule(), failing, "build.zig", .warning);
    try expectSeverityAt(t.allocator, cwd_impl.rule(), failing, "missing.zig", .err);
}

fn expectSeverityAt(
    allocator: Allocator,
    rule_value: zlint.lint.Rule,
    source: [:0]const u8,
    path: []const u8,
    expected: Severity,
) !void {
    const list = (try support.runAt(allocator, rule_value, source, path)) orelse return error.ExpectedFailure;
    defer support.deinit(allocator, list);
    try std.testing.expectEqual(@as(usize, 1), list.items.len);
    try std.testing.expectEqual(expected, list.items[0].err.severity);
}

fn fingerprintFromDiagnostics(diagnostics: zlint.linter.lint_context.Diagnostic.List) []const u8 {
    for (diagnostics.items) |diagnostic| {
        const message = diagnostic.err.message.borrow();
        const marker = "fingerprint ";
        const start = mem.find(u8, message, marker) orelse continue;
        const rest = message[start + marker.len ..];
        const end = mem.findAny(u8, rest, " ,)") orelse rest.len;
        return rest[0..end];
    }
    @panic("assert-density diagnostic did not include a fingerprint");
}
