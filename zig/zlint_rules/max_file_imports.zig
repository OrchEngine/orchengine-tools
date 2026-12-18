//! ## What This Rule Does
//!
//! Reports files with more than `max_imports` local file imports. Advisory and
//! configurable; off by default.

const std = @import("std");
const mem = std.mem;
const zlint = @import("zlint");

const Rule = zlint.linter.rule.Rule;
const LinterContext = zlint.linter.lint_context;

const MaxFileImports = @This();

max_imports: u32 = 10,

pub const meta: Rule.Meta = .{
    .name = "max-file-imports",
    .category = .style,
    .default = .off,
};

pub fn runOnce(self: *const MaxFileImports, ctx: *LinterContext) void {
    var count: u32 = 0;
    var first_node: ?zlint.Semantic.Ast.Node.Index = null;
    for (ctx.semantic.modules.imports.items) |entry| {
        if (!isFileSpecifier(entry.specifier)) continue;
        count += 1;
        if (first_node == null) first_node = entry.node;
    }
    if (count <= self.max_imports) return;
    const node = first_node orelse return;
    ctx.report(ctx.diagnosticf(
        "file has {d} local imports (max {d})",
        .{ count, self.max_imports },
        .{ctx.spanN(node)},
    ));
}

/// Zig treats an `@import` operand as a file path only when it ends in `.zig`
/// or `.zon`; anything else, dotted or not, names a module.
fn isFileSpecifier(specifier: []const u8) bool {
    return mem.endsWith(u8, specifier, ".zig") or mem.endsWith(u8, specifier, ".zon");
}

pub fn rule(self: *MaxFileImports) Rule {
    return Rule.init(self);
}

const support = @import("tests/max_file_imports_support.zig");

test MaxFileImports {
    const t = std.testing;

    // "More than max_imports" fires: exactly at the threshold passes.
    {
        var rule_impl = MaxFileImports{ .max_imports = 3 };
        const at = try support.distinctFileImports(t.allocator, 3);
        defer t.allocator.free(at);
        try support.expectPass(t.allocator, rule_impl.rule(), at);

        const over = try support.distinctFileImports(t.allocator, 4);
        defer t.allocator.free(over);
        try support.expectOneMessage(t.allocator, rule_impl.rule(), over, "file has 4 local imports (max 3)");
    }

    // Defaults: 10 passes, 11 fires.
    {
        var rule_impl = MaxFileImports{};
        const at = try support.distinctFileImports(t.allocator, 10);
        defer t.allocator.free(at);
        try support.expectPass(t.allocator, rule_impl.rule(), at);
        const over = try support.distinctFileImports(t.allocator, 11);
        defer t.allocator.free(over);
        try support.expectFailCount(t.allocator, rule_impl.rule(), over, 1);
    }

    // max_imports = 0 flags any local import but not an import-free file.
    {
        var rule_impl = MaxFileImports{ .max_imports = 0 };
        try support.expectPass(t.allocator, rule_impl.rule(), "const x = 1;\n");
        try support.expectOneMessage(
            t.allocator,
            rule_impl.rule(),
            "const a = @import(\"a.zig\");\n",
            "file has 1 local imports (max 0)",
        );
    }

    // Current behaviour: the rule counts `@import` nodes, not distinct files,
    // so importing the same file twice counts twice.
    {
        const source =
            \\const a = @import("a.zig");
            \\const b = @import("a.zig");
            \\const c = @import("a.zig");
            \\
        ;
        var at = MaxFileImports{ .max_imports = 3 };
        try support.expectPass(t.allocator, at.rule(), source);
        var under = MaxFileImports{ .max_imports = 2 };
        try support.expectOneMessage(t.allocator, under.rule(), source, "file has 3 local imports (max 2)");
    }

    // Named modules (`std`, `builtin`, `root`, dependencies) are not local
    // file imports and never count, however many there are.
    {
        const source =
            \\const std = @import("std");
            \\const std_again = @import("std");
            \\const builtin = @import("builtin");
            \\const root = @import("root");
            \\const dep = @import("some_dependency");
            \\
        ;
        var rule_impl = MaxFileImports{ .max_imports = 0 };
        try support.expectPass(t.allocator, rule_impl.rule(), source);
    }

    // Module imports mixed with file imports: only the files count.
    {
        const source =
            \\const std = @import("std");
            \\const builtin = @import("builtin");
            \\const a = @import("a.zig");
            \\const b = @import("b.zig");
            \\
        ;
        var at = MaxFileImports{ .max_imports = 2 };
        try support.expectPass(t.allocator, at.rule(), source);
        var under = MaxFileImports{ .max_imports = 1 };
        try support.expectOneMessage(t.allocator, under.rule(), source, "file has 2 local imports (max 1)");
    }

    // Relative paths and `.zon` files are local imports as well.
    {
        const source =
            \\const a = @import("../a.zig");
            \\const b = @import("sub/b.zig");
            \\const c = @import("data.zon");
            \\
        ;
        var at = MaxFileImports{ .max_imports = 3 };
        try support.expectPass(t.allocator, at.rule(), source);
        var under = MaxFileImports{ .max_imports = 2 };
        try support.expectFailCount(t.allocator, under.rule(), source, 1);
    }

    // Imports anywhere in the file count, including inside structs,
    // functions, and test blocks: there is no allow_tests option.
    {
        const source =
            \\const a = @import("a.zig");
            \\const S = struct {
            \\    const b = @import("b.zig");
            \\};
            \\fn f() void {
            \\    const c = @import("c.zig");
            \\    _ = c;
            \\}
            \\test "t" {
            \\    const d = @import("d.zig");
            \\    _ = d;
            \\}
            \\
        ;
        var at = MaxFileImports{ .max_imports = 4 };
        try support.expectPass(t.allocator, at.rule(), source);
        var under = MaxFileImports{ .max_imports = 3 };
        try support.expectOneMessage(t.allocator, under.rule(), source, "file has 4 local imports (max 3)");
    }

    // One finding per file, however far over the limit it is, reported on
    // the first local import.
    {
        const source =
            \\const std = @import("std");
            \\const a = @import("a.zig");
            \\const b = @import("b.zig");
            \\const c = @import("c.zig");
            \\
        ;
        var rule_impl = MaxFileImports{ .max_imports = 0 };
        const diagnostics = (try support.run(t.allocator, rule_impl.rule(), source)).?;
        defer support.deinit(t.allocator, diagnostics);
        try t.expectEqual(@as(usize, 1), diagnostics.items.len);
        const labels = diagnostics.items[0].err.labels.items;
        try t.expect(labels.len == 1);
        const first_import = mem.find(u8, source, "@import(\"a.zig\")").?;
        try t.expectEqual(first_import, @as(usize, labels[0].span.start));
    }

    // Only `.zig` and `.zon` specifiers are files. A dotted module name, such
    // as one registered with `addImport("my.module", ...)`, is a module.
    {
        const source =
            \\const a = @import("my.module");
            \\const b = @import("vendor.dep.v2");
            \\const c = @import("a.zig");
            \\const d = @import("data.zon");
            \\
        ;
        var at = MaxFileImports{ .max_imports = 2 };
        try support.expectPass(t.allocator, at.rule(), source);
        var under = MaxFileImports{ .max_imports = 1 };
        try support.expectOneMessage(t.allocator, under.rule(), source, "file has 2 local imports (max 1)");
    }
}
