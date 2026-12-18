//! ## What This Rule Does
//!
//! Reports mutual cycles between local types through declared field types.
//! Self-recursion (`next: ?*Node`) is ignored. Off by default.

const std = @import("std");
const mem = std.mem;
const zlint = @import("zlint");

const Allocator = mem.Allocator;
const Rule = zlint.linter.rule.Rule;
const LinterContext = zlint.linter.lint_context;
const Ast = zlint.Semantic.Ast;

const MutualTypeCycles = @This();

pub const meta: Rule.Meta = .{
    .name = "mutual-type-cycles",
    .category = .suspicious,
    .default = .off,
};

const Type = struct {
    name: []const u8,
    token: Ast.TokenIndex,
    /// Node index of the container expression.
    node: u32,
    /// Smallest enclosing scope, named or anonymous: the lexical scope
    /// this type is declared in. Null for a root-level type.
    parent: ?u32 = null,
    /// A scope that is not a type: a container with no `const Name =`
    /// declaration (`opts: struct {...}`, `return struct {...}`), or a function
    /// or test body. It is a scope for lookup, so the types nested in it do
    /// not leak into the enclosing named type, but it is never reported and
    /// never has edges.
    anonymous: bool = false,
    edges: std.ArrayList(u32) = .empty,
};

// Duplicated in test_alias_placement.zig: each rule file is compiled
// standalone, so there is no shared module to import it from.
fn isContainer(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .container_decl,
        .container_decl_trailing,
        .container_decl_two,
        .container_decl_two_trailing,
        .container_decl_arg,
        .container_decl_arg_trailing,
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

/// Containers are types or scopes; function and test bodies are scopes, so a
/// type declared in a body is not visible to the container around the body.
fn isScope(tag: Ast.Node.Tag) bool {
    return isContainer(tag) or tag == .fn_decl or tag == .test_decl;
}

/// The type named `name` declared directly in `scope` (null is the file root).
/// Only container declarations are types: a non-type declaration of the same
/// name (`const B = u8;`) does not shadow an outer type in this lookup.
fn findChild(types: []const Type, scope: ?u32, name: []const u8) ?u32 {
    for (types, 0..) |t, i| {
        if (t.anonymous or t.parent != scope) continue;
        if (mem.eql(u8, t.name, name)) return @intCast(i);
    }
    return null;
}

/// Lexical lookup of a bare identifier: the scope itself, then each enclosing
/// scope outward to the file root.
fn resolveName(types: []const Type, scope: ?u32, name: []const u8) ?u32 {
    var current = scope;
    while (true) {
        if (findChild(types, current, name)) |found| return found;
        const s = current orelse return null;
        current = types[s].parent;
    }
}

/// `Name.Inner.Deeper`: after the first identifier resolved to a local type,
/// follow `.member` tokens into that type's nested types. Returns the deepest
/// local type reached.
fn resolveAt(ast: *const Ast, types: []const Type, scope: ?u32, first: Ast.TokenIndex, last: Ast.TokenIndex) ?u32 {
    var found = resolveName(types, scope, ast.tokenSlice(first)) orelse return null;
    var tok = first;
    while (tok + 2 <= last and ast.tokenTag(tok + 1) == .period and ast.tokenTag(tok + 2) == .identifier) : (tok += 2) {
        found = findChild(types, found, ast.tokenSlice(tok + 2)) orelse break;
    }
    return found;
}

/// Smallest scope, named or anonymous, whose span contains `[start, end]`.
fn enclosingType(types: []const Type, ctx: *LinterContext, self_node: ?u32, start: usize, end: usize) ?u32 {
    var owner: ?u32 = null;
    var best: usize = std.math.maxInt(usize);
    for (types, 0..) |t, i| {
        if (t.node == self_node) continue;
        const node: Ast.Node.Index = @fromBackingInt(t.node);
        const span = ctx.semantic.nodeSpan(node);
        if (start < span.start or end > span.end) continue;
        const width = span.end - span.start;
        if (width < best) {
            best = width;
            owner = @intCast(i);
        }
    }
    return owner;
}

pub fn runOnce(_: *const MutualTypeCycles, ctx: *LinterContext) void {
    const ast = ctx.ast();
    var types: std.ArrayList(Type) = .empty;
    defer {
        for (types.items) |*t| t.edges.deinit(ctx.gpa);
        types.deinit(ctx.gpa);
    }

    // Name the containers that a `const Name =` declares.
    var container_names: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    defer container_names.deinit(ctx.gpa);
    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        switch (tag) {
            .simple_var_decl, .global_var_decl, .local_var_decl, .aligned_var_decl => {},
            else => continue,
        }
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        const vd = ast.fullVarDecl(node) orelse continue;
        const init = vd.ast.init_node.unwrap() orelse continue;
        if (!isContainer(ast.nodeTag(init))) continue;
        const name_tok = vd.ast.mut_token + 1;
        container_names.put(ctx.gpa, @backingInt(init), ast.tokenSlice(name_tok)) catch return;
    }

    // Every container and body is a scope; the named containers are the types.
    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        if (!isScope(tag)) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        const name = container_names.get(@backingInt(node));
        types.append(ctx.gpa, .{
            .name = name orelse "<anonymous>",
            .token = ast.nodeMainToken(node),
            .node = @intCast(raw),
            .anonymous = name == null,
        }) catch return;
    }

    // Key each type by its lexical scope so equal names in different scopes
    // stay different types.
    for (types.items) |*t| {
        const span = ctx.semantic.nodeSpan(@fromBackingInt(t.node));
        t.parent = enclosingType(types.items, ctx, t.node, span.start, span.end);
    }

    // Build field edges between local types.
    for (ast.nodes.items(.tag), 0..) |tag, raw| {
        switch (tag) {
            .container_field_init, .container_field_align, .container_field => {},
            else => continue,
        }
        const node: Ast.Node.Index = @fromBackingInt(@intCast(raw));
        const field = ast.fullContainerField(node) orelse continue;
        const type_expr = field.ast.type_expr.unwrap() orelse continue;

        // The field belongs to its smallest enclosing container; an
        // anonymous one is not a type, so its fields add no edges.
        const fspan = ctx.semantic.nodeSpan(node);
        const from = enclosingType(types.items, ctx, null, fspan.start, fspan.end) orelse continue;
        if (types.items[from].anonymous) continue;

        // Resolve each bare identifier of the field type from the owner's
        // scope outward. A token after `.` is a member (`other.B`), not a
        // name in scope, so it never ties to a local type of the same name.
        const last = ast.lastToken(type_expr);
        var tok = ast.firstToken(type_expr);
        while (tok <= last) : (tok += 1) {
            if (ast.tokenTag(tok) != .identifier) continue;
            if (tok > 0 and ast.tokenTag(tok - 1) == .period) continue;
            const target = resolveAt(ast, types.items, from, tok, last) orelse continue;
            if (target == from) continue;
            if (mem.findScalar(u32, types.items[from].edges.items, target) != null) continue;
            types.items[from].edges.append(ctx.gpa, target) catch return;
        }
    }

    // Report strongly connected components with at least two types.
    const n = types.items.len;
    const index = ctx.gpa.alloc(i32, n) catch return;
    defer ctx.gpa.free(index);
    const low = ctx.gpa.alloc(u32, n) catch return;
    defer ctx.gpa.free(low);
    const on_stack = ctx.gpa.alloc(bool, n) catch return;
    defer ctx.gpa.free(on_stack);
    var stack: std.ArrayList(u32) = .empty;
    defer stack.deinit(ctx.gpa);
    @memset(index, -1);
    @memset(on_stack, false);

    var next_index: u32 = 0;
    for (0..n) |i| {
        if (index[i] >= 0) continue;
        var frame = StrongConnect{
            .ctx = ctx,
            .types = types.items,
            .index = index,
            .low = low,
            .on_stack = on_stack,
            .stack = &stack,
            .next_index = &next_index,
        };
        frame.visit(@intCast(i)) catch return;
    }
}

/// `Outer.Inner` path of a type; the caller frees it. Unnamed scopes
/// (anonymous containers, function and test bodies) have no name to show,
/// so they are left out of the path.
fn qualifiedName(gpa: Allocator, types: []const Type, idx: u32) ![]u8 {
    var name: std.ArrayList(u8) = .empty;
    errdefer name.deinit(gpa);
    try name.appendSlice(gpa, types[idx].name);
    var current = types[idx].parent;
    while (current) |p| : (current = types[p].parent) {
        if (types[p].anonymous) continue;
        try name.insertSlice(gpa, 0, ".");
        try name.insertSlice(gpa, 0, types[p].name);
    }
    return name.toOwnedSlice(gpa);
}

const StrongConnect = struct {
    ctx: *LinterContext,
    types: []Type,
    index: []i32,
    low: []u32,
    on_stack: []bool,
    stack: *std.ArrayList(u32),
    next_index: *u32,

    fn visit(self: *StrongConnect, v: u32) !void {
        self.index[v] = @intCast(self.next_index.*);
        self.low[v] = self.next_index.*;
        self.next_index.* += 1;
        try self.stack.append(self.ctx.gpa, v);
        self.on_stack[v] = true;

        for (self.types[v].edges.items) |w| {
            if (self.index[w] < 0) {
                try self.visit(w);
                self.low[v] = @min(self.low[v], self.low[w]);
            } else if (self.on_stack[w]) {
                self.low[v] = @min(self.low[v], @as(u32, @intCast(self.index[w])));
            }
        }

        if (self.low[v] == @as(u32, @intCast(self.index[v]))) {
            var component: std.ArrayList(u32) = .empty;
            defer component.deinit(self.ctx.gpa);
            while (true) {
                const w = self.stack.pop().?;
                self.on_stack[w] = false;
                try component.append(self.ctx.gpa, w);
                if (w == v) break;
            }
            if (component.items.len > 1) {
                for (component.items) |idx| {
                    if (self.types[idx].anonymous) continue;
                    const name = try qualifiedName(self.ctx.gpa, self.types, idx);
                    defer self.ctx.gpa.free(name);
                    self.ctx.report(self.ctx.diagnosticf(
                        "type `{s}` is part of a mutual field-type cycle",
                        .{name},
                        .{self.ctx.spanT(self.types[idx].token)},
                    ));
                }
            }
        }
    }
};

pub fn rule(self: *MutualTypeCycles) Rule {
    return Rule.init(self);
}

const support = @import("tests/mutual_type_cycles_support.zig");

test MutualTypeCycles {
    const testing = std.testing;
    var rule_impl = MutualTypeCycles{};
    const rule_value = rule_impl.rule();

    const pass = &[_][:0]const u8{
        // A tree of one-way references.
        \\const A = struct { b: *B };
        \\const B = struct { c: *C };
        \\const C = struct { x: u8 };
        \\
        ,
        // Self-recursion is ignored.
        \\const Node = struct { next: ?*Node };
        \\
        ,
        // A field of a `union(enum)` belongs to the union, not to the
        // enclosing struct, so `Root` does not reference `Leaf`.
        \\const Root = struct { const Msg = union(enum) { a: *Leaf }; x: u8 };
        \\const Leaf = struct { r: *Root };
        \\
        ,
        // Same for a union with an explicit tag type.
        \\const Root = struct { const Msg = union(enum(u8)) { a: *Leaf }; x: u8 };
        \\const Leaf = struct { r: *Root };
        \\
        ,
        // Two nested types that share a name are two types: `Node` in `List`
        // resolves to `List.Node`, `Node` in `Tree` to `Tree.Node`.
        \\const List = struct { const Node = struct { next: ?*Node }; head: ?*Node };
        \\const Tree = struct { const Node = struct { owner: *Tree }; first: *List };
        \\
        ,
        // `other.B` is a member of an import, not the local `B`.
        \\const other = @import("other.zig");
        \\const A = struct { b: *other.B };
        \\const B = struct { a: *A };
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
            // A plain mutual reference.
            .source =
            \\const A = struct { b: *B };
            \\const B = struct { a: *A };
            \\
            ,
            .count = 2,
        },
        .{
            // A cycle through a `union(enum)` field is still a cycle.
            .source =
            \\const A = union(enum) { b: *B, none: void };
            \\const B = struct { a: *A };
            \\
            ,
            .count = 2,
        },
        .{
            // A cycle through a nested union is reported on the union.
            .source =
            \\const Root = struct {
            \\    const Msg = union(enum) { a: *Root };
            \\    m: *Msg,
            \\};
            \\
            ,
            .count = 2,
        },
        .{
            // A nested type found by lexical lookup still closes a cycle.
            .source =
            \\const List = struct {
            \\    const Node = struct { list: *List };
            \\    head: ?*Node,
            \\};
            \\
            ,
            .count = 2,
        },
        .{
            // `Outer.Inner` reaches the nested type.
            .source =
            \\const A = struct { b: *B.Inner };
            \\const B = struct {
            \\    const Inner = struct { a: *A };
            \\};
            \\
            ,
            .count = 2,
        },
        .{
            // A type nested in an anonymous container is not a child of the
            // named owner, so it does not shadow the outer `A` for the
            // owner's own fields.
            .source =
            \\const A = struct { b: *B };
            \\const B = struct {
            \\    opts: struct { const A = enum { x, y }; mode: u8 },
            \\    a: *A,
            \\};
            \\
            ,
            .count = 2,
        },
        .{
            // Same through a generic function that returns an anonymous struct.
            .source =
            \\const A = struct { b: *B };
            \\const B = struct {
            \\    fn Gen() type {
            \\        return struct { const A = struct { x: u8 }; };
            \\    }
            \\    a: *A,
            \\};
            \\
            ,
            .count = 2,
        },
        .{
            // A generic argument is a reference.
            .source =
            \\const std = @import("std");
            \\const A = struct { b: std.ArrayList(B) };
            \\const B = struct { a: *A };
            \\
            ,
            .count = 2,
        },
        .{
            // `?*const B` and a slice of `A`.
            .source =
            \\const A = struct { b: ?*const B };
            \\const B = struct { a: []A };
            \\
            ,
            .count = 2,
        },
        .{
            // An array of `B`.
            .source =
            \\const N = 4;
            \\const A = struct { b: [N]B };
            \\const B = struct { a: *A };
            \\
            ,
            .count = 2,
        },
        .{
            // An error union.
            .source =
            \\const E = error{X};
            \\const A = struct { b: E!*B };
            \\const B = struct { a: *A };
            \\
            ,
            .count = 2,
        },
        .{
            // A function pointer parameter.
            .source =
            \\const A = struct { f: *const fn (*B) void };
            \\const B = struct { a: *A };
            \\
            ,
            .count = 2,
        },
        .{
            // A union with a tag type.
            .source =
            \\const Tag = enum { a, b };
            \\const A = union(Tag) { a: *B, b: void };
            \\const B = struct { a: *A };
            \\
            ,
            .count = 2,
        },
        .{
            // A cycle inside a test-local struct sits next to a real top-level
            // cycle; both are reported.
            .source =
            \\const A = struct { b: *B };
            \\test "t" {
            \\    const L = struct {
            \\        const P = struct { q: *Q };
            \\        const Q = struct { p: *P };
            \\    };
            \\    _ = L;
            \\}
            \\const B = struct { a: *A };
            \\
            ,
            .count = 4,
        },
        .{
            // Member types of a generic function's returned struct.
            .source =
            \\fn Gen(comptime T: type) type {
            \\    return struct {
            \\        const Node = struct { list: *List, v: T };
            \\        const List = struct { head: ?*Node };
            \\    };
            \\}
            \\
            ,
            .count = 2,
        },
    };

    for (fail) |case| {
        try support.expectFailCount(testing.allocator, rule_value, case.source, case.count);
    }
}

test "MutualTypeCycles: names leave out unnamed scopes" {
    const testing = std.testing;
    var rule_impl: MutualTypeCycles = .{};
    const rule_value = rule_impl.rule();

    // A type in a test body or in a generic function's anonymous struct is
    // named by its named containers only, never `<anonymous>`.
    try support.expectFailNames(testing.allocator, rule_value,
        \\test "t" {
        \\    const L = struct {
        \\        const P = struct { q: *Q };
        \\        const Q = struct { p: *P };
        \\    };
        \\    _ = L;
        \\}
        \\
    , &.{ "L.P", "L.Q" });
    try support.expectFailNames(testing.allocator, rule_value,
        \\fn Gen(comptime T: type) type {
        \\    return struct {
        \\        const Node = struct { list: *List, v: T };
        \\        const List = struct { head: ?*Node };
        \\    };
        \\}
        \\
    , &.{ "Node", "List" });
    try support.expectFailNames(testing.allocator, rule_value,
        \\const List = struct {
        \\    const Node = struct { list: *List };
        \\    head: ?*Node,
        \\};
        \\
    , &.{ "List", "List.Node" });
}
