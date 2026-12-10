//! Dependency graph hierarchy, layout, and payload generation.
//!
//! Facades follow the repository convention: `src/<module>.zig` is the public
//! facade and `src/<module>/` contains its internals. The hierarchy nests
//! submodules below their parent module. The report renders one interactive
//! graph from the payload; Graphviz supplies the initial node positions.
const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const model = @import("model.zig");
const diff = @import("diff.zig");

const Gpa = model.Gpa;
const Model = model.Model;

pub const root_group: u32 = 0;

pub const Group = struct {
    path: []const u8,
    name: []const u8,
    parent: ?u32 = null,
    files: std.ArrayList(u32) = .empty,
    children: std.ArrayList(u32) = .empty,
    file_count: u32 = 0,
    generated_count: u32 = 0,
    cycle_files: u32 = 0,
    is_facade: bool = false,
};

pub const Hierarchy = struct {
    gpa: Gpa,
    groups: std.ArrayList(Group) = .empty,
    by_path: std.StringHashMapUnmanaged(u32) = .empty,
    file_groups: []u32 = &.{},
    file_paths: []const []const u8 = &.{},
    file_visible: []bool = &.{},

    pub fn deinit(self: *Hierarchy) void {
        for (self.groups.items) |*group| {
            group.files.deinit(self.gpa);
            group.children.deinit(self.gpa);
        }
        self.groups.deinit(self.gpa);
        self.by_path.deinit(self.gpa);
        if (self.file_groups.len > 0) self.gpa.free(self.file_groups);
        if (self.file_paths.len > 0) self.gpa.free(self.file_paths);
        if (self.file_visible.len > 0) self.gpa.free(self.file_visible);
        self.* = undefined;
    }

    pub fn groupOfFile(self: *const Hierarchy, file_idx: u32) u32 {
        return self.file_groups[file_idx];
    }

    pub fn isVisible(self: *const Hierarchy, file_idx: u32) bool {
        return self.file_visible[file_idx];
    }

    /// The top-level module that owns a group. Root files stay in the root.
    pub fn topGroup(self: *const Hierarchy, group_idx: u32) u32 {
        var current = group_idx;
        while (self.groups.items[current].parent) |parent| {
            if (parent == root_group) break;
            current = parent;
        }
        return current;
    }

    pub fn topGroupOfFile(self: *const Hierarchy, file_idx: u32) u32 {
        return self.topGroup(self.groupOfFile(file_idx));
    }
};

pub fn build(model_ptr: *const Model) !Hierarchy {
    const gpa = model_ptr.gpa;
    const count = model_ptr.files.items.len;
    const labels = try gpa.alloc([]const u8, count);
    defer gpa.free(labels);
    const generated = try gpa.alloc(bool, count);
    defer gpa.free(generated);
    const cycles = try gpa.alloc(bool, count);
    defer gpa.free(cycles);
    const visible = try gpa.alloc(bool, count);
    defer gpa.free(visible);

    for (model_ptr.files.items, 0..) |file, i| {
        labels[i] = model_ptr.fileLabel(@intCast(i));
        generated[i] = file.generated;
        cycles[i] = file.in_import_cycle;
        visible[i] = !model_ptr.graphExcludes(labels[i]);
    }
    return buildPaths(gpa, labels, generated, cycles, visible);
}

pub fn buildPaths(
    gpa: Gpa,
    labels: []const []const u8,
    generated: []const bool,
    cycles: []const bool,
    visible: []const bool,
) !Hierarchy {
    std.debug.assert(labels.len == generated.len);
    std.debug.assert(labels.len == cycles.len);
    std.debug.assert(labels.len == visible.len);

    var dirs: std.StringHashMapUnmanaged(void) = .empty;
    defer dirs.deinit(gpa);
    var facade_dirs: std.StringHashMapUnmanaged(void) = .empty;
    defer facade_dirs.deinit(gpa);
    for (labels) |path| try addDirectories(gpa, &dirs, path);
    try collectFacadeDirs(gpa, labels, &dirs, &facade_dirs);

    const file_groups = try gpa.alloc(u32, labels.len);
    errdefer gpa.free(file_groups);
    const file_paths = try gpa.alloc([]const u8, labels.len);
    errdefer gpa.free(file_paths);
    @memcpy(file_paths, labels);
    const file_visible = try gpa.alloc(bool, labels.len);
    errdefer gpa.free(file_visible);
    @memcpy(file_visible, visible);

    var h = Hierarchy{
        .gpa = gpa,
        .file_groups = file_groups,
        .file_paths = file_paths,
        .file_visible = file_visible,
    };
    errdefer h.deinit();

    _ = try ensureGroup(&h, "");
    for (labels, 0..) |path, i| {
        const group_path = groupPathForFile(path, &facade_dirs);
        const group_id = try ensureGroup(&h, group_path);
        h.file_groups[i] = group_id;
        if (visible[i]) try h.groups.items[group_id].files.append(gpa, @intCast(i));
    }

    finalize(&h, generated, cycles);
    return h;
}

fn addDirectories(gpa: Gpa, dirs: *std.StringHashMapUnmanaged(void), path_raw: []const u8) !void {
    const path = stripDotSlash(path_raw);
    var dir = std.Io.Dir.path.dirname(path) orelse return;
    while (dir.len > 0 and !mem.eql(u8, dir, ".")) {
        if (dirs.contains(dir)) return;
        try dirs.put(gpa, dir, {});
        dir = std.Io.Dir.path.dirname(dir) orelse return;
    }
}

fn collectFacadeDirs(
    gpa: Gpa,
    labels: []const []const u8,
    dirs: *const std.StringHashMapUnmanaged(void),
    facade_dirs: *std.StringHashMapUnmanaged(void),
) !void {
    for (labels) |path_raw| {
        const path = stripDotSlash(path_raw);
        if (!mem.endsWith(u8, path, ".zig")) continue;
        const stem = path[0 .. path.len - 4];
        if (dirs.contains(stem)) try facade_dirs.put(gpa, stem, {});
    }
}

fn groupPathForFile(
    path_raw: []const u8,
    facade_dirs: *const std.StringHashMapUnmanaged(void),
) []const u8 {
    const path = stripDotSlash(path_raw);
    const dir = std.Io.Dir.path.dirname(path) orelse return "";
    if (mem.endsWith(u8, path, ".zig")) {
        const stem = path[0 .. path.len - 4];
        if (facade_dirs.contains(stem)) return displayPath(stem);
        if (mem.eql(u8, dir, "src")) return displayPath(stem);
    }
    const root = moduleRoot(dir);
    if (mem.eql(u8, root, dir)) return displayPath(root);
    var current = dir;
    while (!mem.eql(u8, current, root)) {
        if (facade_dirs.contains(current)) return displayPath(current);
        current = parentPath(current);
    }
    return displayPath(root);
}

fn moduleRoot(dir: []const u8) []const u8 {
    if (mem.startsWith(u8, dir, "src/")) {
        const rest = dir[4..];
        const slash = mem.findScalar(u8, rest, '/') orelse return dir;
        return dir[0 .. 4 + slash];
    }
    const slash = mem.findScalar(u8, dir, '/') orelse return dir;
    return dir[0..slash];
}

fn displayPath(path: []const u8) []const u8 {
    if (mem.startsWith(u8, path, "src/")) return path[4..];
    return path;
}

fn stripDotSlash(s: []const u8) []const u8 {
    var out = s;
    while (mem.startsWith(u8, out, "./")) out = out[2..];
    return out;
}

fn ensureGroup(self: *Hierarchy, path: []const u8) !u32 {
    if (self.by_path.get(path)) |id| return id;

    const parent_path = if (path.len == 0) null else parentPath(path);
    const parent_id = if (parent_path) |parent| try ensureGroup(self, parent) else null;
    const id: u32 = @intCast(self.groups.items.len);
    const name = if (path.len == 0) "(root)" else std.Io.Dir.path.basename(path);

    try self.groups.append(self.gpa, .{
        .path = path,
        .name = name,
        .parent = parent_id,
    });
    try self.by_path.put(self.gpa, path, id);
    if (parent_id) |parent| try self.groups.items[parent].children.append(self.gpa, id);
    return id;
}

fn parentPath(path: []const u8) []const u8 {
    const dir = std.Io.Dir.path.dirname(path) orelse return "";
    if (mem.eql(u8, dir, ".")) return "";
    return dir;
}

fn finalize(self: *Hierarchy, generated: []const bool, cycles: []const bool) void {
    computeStats(self, root_group, generated, cycles);
}

fn computeStats(self: *Hierarchy, group_idx: u32, generated: []const bool, cycles: []const bool) void {
    const group = &self.groups.items[group_idx];
    group.file_count = @intCast(group.files.items.len);
    group.generated_count = 0;
    group.cycle_files = 0;
    group.is_facade = false;

    for (group.files.items) |file_idx| {
        if (generated[file_idx]) group.generated_count += 1;
        if (cycles[file_idx]) group.cycle_files += 1;
        if (isFacadeFile(self, group_idx, file_idx)) group.is_facade = true;
    }
    for (group.children.items) |child| {
        computeStats(self, child, generated, cycles);
        const child_group = self.groups.items[child];
        group.file_count += child_group.file_count;
        group.generated_count += child_group.generated_count;
        group.cycle_files += child_group.cycle_files;
    }
    if (group.file_count <= 1) group.is_facade = false;
}

fn isFacadeFile(self: *const Hierarchy, group_idx: u32, file_idx: u32) bool {
    const group = self.groups.items[group_idx];
    const base = std.Io.Dir.path.basename(self.file_paths[file_idx]);
    if (!mem.endsWith(u8, base, ".zig")) return false;
    return mem.eql(u8, base[0 .. base.len - 4], group.name);
}

const ModuleEdge = struct {
    from: u32,
    to: u32,
    file: u32,
    line: u32,
    count: u32 = 0,
};

const ModuleTarjan = struct {
    gpa: Gpa,
    adjacency: []const std.ArrayList(u32),
    index: []i32,
    low: []u32,
    on_stack: []bool,
    stack: std.ArrayList(u32) = .empty,
    next_index: u32 = 0,
    components: *std.ArrayList([]u32),
};

fn moduleStrongconnect(t: *ModuleTarjan, v: u32) !void {
    t.index[v] = @intCast(t.next_index);
    t.low[v] = t.next_index;
    t.next_index += 1;
    try t.stack.append(t.gpa, v);
    t.on_stack[v] = true;

    for (t.adjacency[v].items) |w| {
        if (t.index[w] < 0) {
            try moduleStrongconnect(t, w);
            t.low[v] = @min(t.low[v], t.low[w]);
        } else if (t.on_stack[w]) {
            t.low[v] = @min(t.low[v], @as(u32, @intCast(t.index[w])));
        }
    }

    if (t.low[v] == @as(u32, @intCast(t.index[v]))) {
        var component: std.ArrayList(u32) = .empty;
        defer component.deinit(t.gpa);
        while (true) {
            const w = t.stack.pop().?;
            t.on_stack[w] = false;
            try component.append(t.gpa, w);
            if (w == v) break;
        }
        if (component.items.len > 1) {
            try t.components.append(t.gpa, try component.toOwnedSlice(t.gpa));
        }
    }
}

/// Detect cycles between top-level facade/module groups. Root files and
/// generated files are excluded; caller-supplied graph exclusions are honored.
pub fn detectModuleCycles(gpa: Gpa, model_ptr: *const Model, h: *const Hierarchy) ![]model.ModuleCycle {
    var adjacency = try gpa.alloc(std.ArrayList(u32), h.groups.items.len);
    defer {
        for (adjacency) |*list| list.deinit(gpa);
        gpa.free(adjacency);
    }
    for (adjacency) |*list| list.* = .empty;

    var edges: std.AutoHashMapUnmanaged(u64, ModuleEdge) = .empty;
    defer edges.deinit(gpa);
    for (model_ptr.files.items, 0..) |file, file_idx| {
        if (!h.file_visible[file_idx] or file.generated) continue;
        const from = h.topGroupOfFile(@intCast(file_idx));
        if (from == root_group) continue;
        for (file.imports.items) |imp| {
            if (imp.excluded or imp.isTestOnly()) continue;
            const target = imp.resolved orelse continue;
            if (!h.file_visible[target] or model_ptr.files.items[target].generated) continue;
            const to = h.topGroupOfFile(target);
            if (to == root_group or to == from) continue;

            const key = (@as(u64, from) << 32) | @as(u64, to);
            const gop = try edges.getOrPut(gpa, key);
            if (!gop.found_existing) {
                gop.value_ptr.* = .{
                    .from = from,
                    .to = to,
                    .file = @intCast(file_idx),
                    .line = imp.line,
                };
                try adjacency[from].append(gpa, to);
            }
            gop.value_ptr.count += 1;
        }
    }

    const count = h.groups.items.len;
    const index = try gpa.alloc(i32, count);
    defer gpa.free(index);
    const low = try gpa.alloc(u32, count);
    defer gpa.free(low);
    const on_stack = try gpa.alloc(bool, count);
    defer gpa.free(on_stack);
    @memset(index, -1);
    @memset(on_stack, false);

    var components: std.ArrayList([]u32) = .empty;
    defer {
        for (components.items) |component| gpa.free(component);
        components.deinit(gpa);
    }
    var t = ModuleTarjan{
        .gpa = gpa,
        .adjacency = adjacency,
        .index = index,
        .low = low,
        .on_stack = on_stack,
        .components = &components,
    };
    defer t.stack.deinit(gpa);
    for (0..count) |v| {
        if (index[v] < 0) try moduleStrongconnect(&t, @intCast(v));
    }

    var cycles: std.ArrayList(model.ModuleCycle) = .empty;
    errdefer cycles.deinit(gpa);
    for (components.items) |component| {
        try appendModuleCycle(gpa, model_ptr, h, &edges, component, &cycles);
    }
    return cycles.toOwnedSlice(gpa);
}

fn appendModuleCycle(
    gpa: Gpa,
    model_ptr: *const Model,
    h: *const Hierarchy,
    edges: *const std.AutoHashMapUnmanaged(u64, ModuleEdge),
    component: []const u32,
    cycles: *std.ArrayList(model.ModuleCycle),
) !void {
    var members: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer members.deinit(gpa);
    for (component) |group_idx| try members.put(gpa, group_idx, {});

    var best: ?ModuleEdge = null;
    var it = edges.valueIterator();
    while (it.next()) |edge| {
        if (!members.contains(edge.from) or !members.contains(edge.to)) continue;
        if (best == null or edge.from < best.?.from or
            (edge.from == best.?.from and edge.to < best.?.to))
        {
            best = edge.*;
        }
    }
    const representative = best orelse return;

    const modules = try gpa.alloc([]const u8, component.len);
    errdefer gpa.free(modules);
    for (component, 0..) |group_idx, i| {
        modules[i] = h.groups.items[group_idx].path;
    }
    mem.sort([]const u8, modules, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return mem.lessThan(u8, a, b);
        }
    }.less);

    try cycles.append(gpa, .{
        .modules = modules,
        .path = model_ptr.fileLabel(representative.file),
        .line = representative.line,
    });
}

const GroupScopeStats = struct {
    file_count: u32 = 0,
    generated_count: u32 = 0,
    cycle_files: u32 = 0,
};

fn fileInScope(model_ptr: *const Model, h: *const Hierarchy, file_idx: usize, diff_opt: ?*const diff.DiffReport) bool {
    if (!h.file_visible[file_idx]) return false;
    const d = diff_opt orelse return true;
    return d.inFocus(model_ptr.fileLabel(@intCast(file_idx)));
}

fn computeScopeStats(model_ptr: *const Model, h: *const Hierarchy, diff_opt: ?*const diff.DiffReport) ![]GroupScopeStats {
    const stats = try h.gpa.alloc(GroupScopeStats, h.groups.items.len);
    @memset(stats, .{});
    if (h.groups.items.len > 0) {
        accumulateScopeStats(model_ptr, h, diff_opt, root_group, stats);
    }
    return stats;
}

fn accumulateScopeStats(
    model_ptr: *const Model,
    h: *const Hierarchy,
    diff_opt: ?*const diff.DiffReport,
    group_idx: u32,
    stats: []GroupScopeStats,
) void {
    const group = &h.groups.items[group_idx];
    var st = GroupScopeStats{};
    for (group.files.items) |file_idx| {
        if (!fileInScope(model_ptr, h, file_idx, diff_opt)) continue;
        st.file_count += 1;
        if (model_ptr.files.items[file_idx].generated) st.generated_count += 1;
        if (model_ptr.files.items[file_idx].in_import_cycle) st.cycle_files += 1;
    }
    for (group.children.items) |child| {
        accumulateScopeStats(model_ptr, h, diff_opt, child, stats);
        st.file_count += stats[child].file_count;
        st.generated_count += stats[child].generated_count;
        st.cycle_files += stats[child].cycle_files;
    }
    stats[group_idx] = st;
}

pub fn writeDetailed(w: *std.Io.Writer, model_ptr: *const Model, h: *const Hierarchy, diff_opt: ?*const diff.DiffReport) !void {
    var externals = try Externals.collect(h.gpa, model_ptr, h, diff_opt);
    defer externals.deinit();
    const scope_stats = try computeScopeStats(model_ptr, h, diff_opt);
    defer h.gpa.free(scope_stats);

    try w.writeAll("digraph imports {\n");
    try w.writeAll("  compound=true;\n");
    try w.writeAll("  graph [rankdir=LR, bgcolor=\"white\", fontname=\"Helvetica\", fontsize=10, nodesep=0.2, ranksep=0.4, labelloc=t];\n");
    try w.writeAll("  node [fontname=\"Helvetica\", fontsize=9];\n");
    try w.writeAll("  edge [fontname=\"Helvetica\", fontsize=7, arrowsize=0.7, color=\"#5b6b7c\"];\n");

    try writeGroup(w, model_ptr, h, diff_opt, scope_stats, root_group);
    try externals.writeNodes(w);
    try writeFileEdges(w, model_ptr, h, diff_opt);
    try writeExternalEdges(w, model_ptr, h, diff_opt, &externals);
    try w.writeAll("}\n");
}

fn writeGroup(
    w: *std.Io.Writer,
    model_ptr: *const Model,
    h: *const Hierarchy,
    diff_opt: ?*const diff.DiffReport,
    scope_stats: []const GroupScopeStats,
    group_idx: u32,
) !void {
    const group = &h.groups.items[group_idx];
    const st = scope_stats[group_idx];
    if (group_idx != root_group) {
        if (st.file_count == 0) return;
        try w.print("  subgraph cluster_g{d} {{\n", .{group_idx});
        try writeClusterAttrs(w, h, group, st);
    }
    for (group.files.items) |file_idx| {
        if (!fileInScope(model_ptr, h, file_idx, diff_opt)) continue;
        try writeFileNode(w, model_ptr, file_idx);
    }
    for (group.children.items) |child| {
        if (scope_stats[child].file_count == 0) continue;
        try writeGroup(w, model_ptr, h, diff_opt, scope_stats, child);
    }
    if (group_idx != root_group) try w.writeAll("  }\n");
}

fn writeClusterAttrs(w: *std.Io.Writer, h: *const Hierarchy, group: *const Group, st: GroupScopeStats) !void {
    try w.writeAll("    labeljust=\"l\";\n    fontname=\"Helvetica\";\n    fontsize=11;\n    margin=12;\n    style=\"rounded,filled\";\n");
    if (st.cycle_files > 0) {
        try w.writeAll("    fillcolor=\"#fffafa\";\n    color=\"#d93025\";\n    fontcolor=\"#a52714\";\n    penwidth=1.6;\n");
    } else if (st.file_count > 0 and st.generated_count == st.file_count) {
        try w.writeAll("    fillcolor=\"#f6f8fa\";\n    color=\"#8c959f\";\n    style=\"rounded,filled,dashed\";\n    fontcolor=\"#57606a\";\n");
    } else {
        try w.writeAll("    fillcolor=\"#fcfaff\";\n    color=\"#d8c2f5\";\n    fontcolor=\"#5b3a8f\";\n");
    }
    const kind = groupKind(group);
    var suffix: []const u8 = "";
    if (st.cycle_files > 0) suffix = " · cycle";
    if (st.file_count > 0 and st.generated_count == st.file_count) suffix = " · generated";
    const label = try h.gpa.print("{s}\n{s} · {d} {s}{s}", .{
        group.name,
        kind,
        st.file_count,
        plural(st.file_count, "file", "files"),
        suffix,
    });
    try w.writeAll("    label=");
    try dotStr(w, label);
    try w.writeAll(";\n");
}

fn writeFileNode(w: *std.Io.Writer, model_ptr: *const Model, file_idx: u32) !void {
    const gpa = model_ptr.gpa;
    const file = model_ptr.files.items[file_idx];
    try w.print("  f{d} [shape=box, ", .{file_idx});
    if (file.generated) {
        try w.writeAll("style=\"rounded,filled,dashed\", fillcolor=\"#f6f8fa\", color=\"#8c959f\"");
    } else if (file.in_import_cycle) {
        try w.writeAll("style=\"rounded,filled\", fillcolor=\"#fbe9e7\", color=\"#d93025\", penwidth=1.6");
    } else {
        try w.writeAll("style=\"rounded,filled\", fillcolor=\"#f3e8fd\", color=\"#8250df\"");
    }
    var label = std.Io.Dir.path.basename(file.path);
    if (file.generated) label = try gpa.print("{s} (generated)", .{label});
    try w.writeAll(", label=");
    try dotStr(w, label);
    try w.writeAll(", tooltip=");
    const tip = try gpa.print("{s}\n{d} functions · {d} min debt", .{
        model_ptr.fileLabel(file_idx),
        file.fns.items.len,
        file.debt_min,
    });
    try dotStr(w, tip);
    try w.writeAll("];\n");
}

fn writeFileEdges(w: *std.Io.Writer, model_ptr: *const Model, h: *const Hierarchy, diff_opt: ?*const diff.DiffReport) !void {
    const gpa = model_ptr.gpa;
    for (model_ptr.files.items, 0..) |file, file_idx| {
        if (!fileInScope(model_ptr, h, file_idx, diff_opt)) continue;
        for (file.imports.items) |imp| {
            if (imp.excluded) continue;
            const target = imp.resolved orelse continue;
            if (!fileInScope(model_ptr, h, target, diff_opt)) continue;
            const target_file = model_ptr.files.items[target];
            try w.print("  f{d} -> f{d} [", .{ file_idx, target });
            if (target_file.generated) {
                try w.writeAll("style=dashed, color=\"#8c959f\"");
            } else if (file.cycle_id != null and file.cycle_id == target_file.cycle_id) {
                try w.writeAll("color=\"#d93025\", penwidth=1.6");
            }
            if (target_file.generated or (file.cycle_id != null and file.cycle_id == target_file.cycle_id)) {
                try w.writeAll(", ");
            }
            try w.writeAll("tooltip=");
            const tip = try gpa.print("{s} → {s}", .{
                model_ptr.fileLabel(@intCast(file_idx)),
                model_ptr.fileLabel(target),
            });
            try dotStr(w, tip);
            try w.writeAll("];\n");
        }
    }
}

fn writeExternalEdges(w: *std.Io.Writer, model_ptr: *const Model, h: *const Hierarchy, diff_opt: ?*const diff.DiffReport, externals: *const Externals) !void {
    const gpa = model_ptr.gpa;
    for (model_ptr.files.items, 0..) |file, file_idx| {
        if (!fileInScope(model_ptr, h, file_idx, diff_opt)) continue;
        for (file.imports.items) |imp| {
            if (imp.excluded or imp.resolved != null) continue;
            if (Model.isExternalImport(imp.raw)) continue;
            const ext_id = externals.id(imp.raw) orelse continue;
            try w.print("  f{d} -> ext{d} [style=dashed, color=\"#e37400\", tooltip=", .{ file_idx, ext_id });
            const tip = try gpa.print("{s} → {s}", .{
                model_ptr.fileLabel(@intCast(file_idx)),
                imp.raw,
            });
            try dotStr(w, tip);
            try w.writeAll("];\n");
        }
    }
}

pub const Box = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
};

pub const Layout = struct {
    gpa: Gpa,
    boxes: std.AutoHashMapUnmanaged(u64, Box) = .empty,
    width: f64 = 0,
    height: f64 = 0,

    pub fn empty(gpa: Gpa) Layout {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Layout) void {
        self.boxes.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn load(gpa: Gpa, io: Io, dot_path: []const u8) !Layout {
        const argv = [_][]const u8{ "dot", "-Tplain", dot_path };
        const result = try std.process.run(gpa, io, .{ .argv = &argv });
        defer gpa.free(result.stderr);
        defer gpa.free(result.stdout);
        if (!result.term.success()) return error.GraphvizFailed;
        return parsePlain(gpa, result.stdout);
    }

    pub fn fileBox(self: *const Layout, file_idx: u32) ?Box {
        return self.boxes.get(@as(u64, file_idx));
    }

    pub fn externalBox(self: *const Layout, ext_idx: u32) ?Box {
        return self.boxes.get(externalKey(ext_idx));
    }
};

fn externalKey(ext_idx: u32) u64 {
    return (@as(u64, 1) << 32) | @as(u64, ext_idx);
}

fn parsePlain(gpa: Gpa, source: []const u8) !Layout {
    var layout = Layout.empty(gpa);
    errdefer layout.deinit();

    var graph_height: f64 = 0;
    var lines = mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        var tokens = mem.tokenizeAny(u8, line, " \t\r");
        const tag = tokens.next() orelse continue;
        if (mem.eql(u8, tag, "graph")) {
            _ = tokens.next() orelse continue;
            const width = parseFloatToken(&tokens) catch continue;
            const height = parseFloatToken(&tokens) catch continue;
            layout.width = width * 72.0;
            layout.height = height * 72.0;
            graph_height = height;
        } else if (mem.eql(u8, tag, "node")) {
            const name = tokens.next() orelse continue;
            const x = parseFloatToken(&tokens) catch continue;
            const y = parseFloatToken(&tokens) catch continue;
            const w = parseFloatToken(&tokens) catch continue;
            const h = parseFloatToken(&tokens) catch continue;
            const key = nodeKey(name) orelse continue;
            try layout.boxes.put(gpa, key, .{
                .x = (x - w * 0.5) * 72.0,
                .y = (graph_height - (y + h * 0.5)) * 72.0,
                .w = w * 72.0,
                .h = h * 72.0,
            });
        }
    }
    return layout;
}

fn parseFloatToken(tokens: anytype) !f64 {
    const text = tokens.next() orelse return error.InvalidPlain;
    return std.fmt.parseFloat(f64, text);
}

fn nodeKey(name: []const u8) ?u64 {
    if (mem.startsWith(u8, name, "ext")) {
        const id = std.fmt.parseUnsigned(u32, name[3..], 10) catch return null;
        return externalKey(id);
    }
    if (mem.startsWith(u8, name, "f")) {
        const id = std.fmt.parseUnsigned(u32, name[1..], 10) catch return null;
        return @as(u64, id);
    }
    return null;
}

pub fn writePayload(
    w: *std.Io.Writer,
    model_ptr: *const Model,
    h: *const Hierarchy,
    layout: *const Layout,
    diff_opt: ?*const diff.DiffReport,
) !void {
    var externals = try Externals.collect(h.gpa, model_ptr, h, diff_opt);
    defer externals.deinit();
    const scope_stats = try computeScopeStats(model_ptr, h, diff_opt);
    defer h.gpa.free(scope_stats);

    var s: std.json.Stringify = .{ .writer = w };
    try s.beginObject();
    try s.objectField("groups");
    try writeGroups(&s, h, scope_stats);
    try s.objectField("nodes");
    try writeNodes(&s, model_ptr, h, layout, diff_opt);
    try s.objectField("externals");
    try writeExternals(&s, layout, &externals);
    try s.objectField("edges");
    try writePayloadEdges(&s, model_ptr, h, diff_opt);
    try s.objectField("externalEdges");
    try writePayloadExternalEdges(&s, model_ptr, h, diff_opt, &externals);
    if (diff_opt) |d| {
        try s.objectField("diff");
        try writeDiffPayload(&s, d);
    }
    try s.endObject();
}

fn writeGroups(s: *std.json.Stringify, h: *const Hierarchy, scope_stats: []const GroupScopeStats) !void {
    try s.beginArray();
    for (h.groups.items, 0..) |group, group_idx| {
        const st = scope_stats[group_idx];
        if (group_idx != root_group and st.file_count == 0) continue;
        try s.beginObject();
        try s.objectField("id");
        try s.write(@as(u32, @intCast(group_idx)));
        try s.objectField("parent");
        try s.write(group.parent);
        try s.objectField("name");
        try s.write(group.name);
        try s.objectField("path");
        try s.write(group.path);
        try s.objectField("kind");
        try s.write(groupKind(&group));
        try s.objectField("fileCount");
        try s.write(st.file_count);
        try s.objectField("generated");
        try s.write(st.file_count > 0 and st.generated_count == st.file_count);
        try s.objectField("cycle");
        try s.write(st.cycle_files > 0);
        try s.objectField("facade");
        try s.write(group.is_facade);
        try s.endObject();
    }
    try s.endArray();
}

fn groupKind(group: *const Group) []const u8 {
    if (group.parent == null) return "root";
    if (group.is_facade) return "facade";
    if (group.parent.? != root_group) return "submodule";
    return "module";
}

fn writeNodes(
    s: *std.json.Stringify,
    model_ptr: *const Model,
    h: *const Hierarchy,
    layout: *const Layout,
    diff_opt: ?*const diff.DiffReport,
) !void {
    try s.beginArray();
    for (model_ptr.files.items, 0..) |file, file_idx| {
        if (!fileInScope(model_ptr, h, file_idx, diff_opt)) continue;
        const box = layout.fileBox(@intCast(file_idx)) orelse Box{
            .x = @as(f64, @floatFromInt(file_idx % 10)) * 190.0,
            .y = @as(f64, @floatFromInt(file_idx / 10)) * 90.0,
            .w = 160.0,
            .h = 34.0,
        };
        const file_label = model_ptr.fileLabel(@intCast(file_idx));
        const diff_status: []const u8 = if (diff_opt) |d| switch (d.fileStatus(file_label)) {
            .added => "added",
            .modified => "modified",
            .unchanged => "unchanged",
        } else "unchanged";

        try s.beginObject();
        try s.objectField("id");
        try s.write(@as(u32, @intCast(file_idx)));
        try s.objectField("group");
        try s.write(h.file_groups[file_idx]);
        try s.objectField("label");
        try s.write(std.Io.Dir.path.basename(file.path));
        try s.objectField("path");
        try s.write(file_label);
        try s.objectField("x");
        try s.write(box.x);
        try s.objectField("y");
        try s.write(box.y);
        try s.objectField("w");
        try s.write(box.w);
        try s.objectField("h");
        try s.write(box.h);
        try s.objectField("generated");
        try s.write(file.generated);
        try s.objectField("cycle");
        try s.write(file.in_import_cycle);
        try s.objectField("functions");
        try s.write(@as(u32, @intCast(file.fns.items.len)));
        try s.objectField("debt");
        try s.write(file.debt_min);
        try s.objectField("diff");
        try s.write(diff_status);
        try s.objectField("structs");
        try writeFileStructs(s, model_ptr, @intCast(file_idx), diff_opt);
        try s.endObject();
    }
    try s.endArray();
}

fn writeFileStructs(s: *std.json.Stringify, model_ptr: *const Model, file_idx: u32, diff_opt: ?*const diff.DiffReport) !void {
    try s.beginArray();
    for (model_ptr.types.items, 0..) |t, type_idx| {
        if (t.file != file_idx) continue;
        if (t.isTestOnly()) continue;
        try s.beginObject();
        try s.objectField("id");
        try s.write(@as(u32, @intCast(type_idx)));
        try s.objectField("name");
        try s.write(t.name);
        try s.objectField("hasInit");
        try s.write(t.has_init);
        try s.objectField("hasDeinit");
        try s.write(t.has_deinit);
        if (diff_opt) |d| {
            if (d.structChangeForType(@intCast(type_idx))) |sc| try writeStructContract(s, sc);
        }
        try s.objectField("fields");
        try s.beginArray();
        for (t.fields.items) |field_id| {
            const f = model_ptr.fields.items[field_id];
            try s.beginObject();
            try s.objectField("name");
            try s.write(f.name);
            try s.objectField("type");
            try s.write(f.type_text);
            try s.objectField("reads");
            try s.write(f.reads);
            try s.objectField("writes");
            try s.write(f.writes);
            try s.objectField("isPointer");
            try s.write(f.is_pointer);
            try s.objectField("isSlice");
            try s.write(f.is_slice);
            try s.objectField("isAllocator");
            try s.write(f.is_allocator);
            try s.objectField("isIo");
            try s.write(f.is_io);
            try s.endObject();
        }
        try s.endArray();
        try s.endObject();
    }
    try s.endArray();
}

fn writeMemberChanges(s: *std.json.Stringify, change: []const u8, items: []const diff.MemberChange) !void {
    for (items) |m| {
        try s.beginObject();
        try s.objectField("change");
        try s.write(change);
        try s.objectField("member");
        try s.write(m.member);
        try s.objectField("before");
        try s.write(m.before orelse "");
        try s.objectField("after");
        try s.write(m.after orelse "");
        try s.endObject();
    }
}

fn writeStructContract(s: *std.json.Stringify, sc: *const diff.StructChange) !void {
    try s.objectField("contract");
    try s.beginObject();
    try s.objectField("kind");
    try s.write(@tagName(sc.kind));
    try s.objectField("fields");
    try s.beginArray();
    try writeMemberChanges(s, "added", sc.added_fields);
    try writeMemberChanges(s, "removed", sc.removed_fields);
    try writeMemberChanges(s, "retyped", sc.retyped_fields);
    try writeMemberChanges(s, "default", sc.default_changes);
    try s.endArray();
    try s.objectField("methods");
    try s.beginArray();
    try writeMemberChanges(s, "added", sc.methods_added);
    try writeMemberChanges(s, "removed", sc.methods_removed);
    try writeMemberChanges(s, "changed", sc.methods_changed);
    try s.endArray();
    try s.objectField("init");
    try s.write(if (sc.init_added) "added" else if (sc.init_removed) "removed" else "unchanged");
    try s.objectField("deinit");
    try s.write(if (sc.deinit_added) "added" else if (sc.deinit_removed) "removed" else "unchanged");
    try s.endObject();
}

fn writeExternals(s: *std.json.Stringify, layout: *const Layout, externals: *const Externals) !void {
    try s.beginArray();
    for (externals.names.items, 0..) |name, ext_idx| {
        const box = layout.externalBox(@intCast(ext_idx)) orelse Box{
            .x = @as(f64, @floatFromInt(ext_idx % 5)) * 150.0,
            .y = -120.0,
            .w = 130.0,
            .h = 30.0,
        };
        try s.beginObject();
        try s.objectField("id");
        try s.write(@as(u32, @intCast(ext_idx)));
        try s.objectField("label");
        try s.write(name);
        try s.objectField("x");
        try s.write(box.x);
        try s.objectField("y");
        try s.write(box.y);
        try s.objectField("w");
        try s.write(box.w);
        try s.objectField("h");
        try s.write(box.h);
        try s.endObject();
    }
    try s.endArray();
}

fn writePayloadEdges(
    s: *std.json.Stringify,
    model_ptr: *const Model,
    h: *const Hierarchy,
    diff_opt: ?*const diff.DiffReport,
) !void {
    try s.beginArray();
    for (model_ptr.files.items, 0..) |file, file_idx| {
        if (!fileInScope(model_ptr, h, file_idx, diff_opt)) continue;
        const from_label = model_ptr.fileLabel(@intCast(file_idx));
        for (file.imports.items) |imp| {
            if (imp.excluded) continue;
            const target = imp.resolved orelse continue;
            if (!fileInScope(model_ptr, h, target, diff_opt)) continue;
            const to_label = model_ptr.fileLabel(target);
            const is_added = if (diff_opt) |d| d.hasAddedEdge(h.gpa, from_label, to_label) else false;
            try writePayloadEdge(
                s,
                @intCast(file_idx),
                target,
                file.cycle_id != null and file.cycle_id == model_ptr.files.items[target].cycle_id,
                model_ptr.files.items[target].generated,
                is_added,
            );
        }
    }
    try s.endArray();
}

fn writePayloadEdge(s: *std.json.Stringify, from: u32, to: u32, cycle: bool, generated: bool, is_added: bool) !void {
    try s.beginObject();
    try s.objectField("from");
    try s.write(from);
    try s.objectField("to");
    try s.write(to);
    try s.objectField("cycle");
    try s.write(cycle);
    try s.objectField("generated");
    try s.write(generated);
    try s.objectField("diff");
    try s.write(if (is_added) "added" else "unchanged");
    try s.endObject();
}

fn writeDiffPayload(s: *std.json.Stringify, d: *const diff.DiffReport) !void {
    try s.beginObject();
    try s.objectField("enabled");
    try s.write(true);
    try s.objectField("base");
    try s.write(d.base_label);
    try s.objectField("removedFiles");
    try s.beginArray();
    for (d.removed_files.items) |f| try s.write(f);
    try s.endArray();
    try s.objectField("removedFileEdges");
    try s.beginArray();
    for (d.removed_file_edges.items) |e| {
        try s.beginObject();
        try s.objectField("from");
        try s.write(e.from);
        try s.objectField("to");
        try s.write(e.to);
        try s.endObject();
    }
    try s.endArray();
    try s.endObject();
}

fn writePayloadExternalEdges(s: *std.json.Stringify, model_ptr: *const Model, h: *const Hierarchy, diff_opt: ?*const diff.DiffReport, externals: *const Externals) !void {
    try s.beginArray();
    for (model_ptr.files.items, 0..) |file, file_idx| {
        if (!fileInScope(model_ptr, h, file_idx, diff_opt)) continue;
        for (file.imports.items) |imp| {
            if (imp.excluded or imp.resolved != null) continue;
            if (Model.isExternalImport(imp.raw)) continue;
            const ext_id = externals.id(imp.raw) orelse continue;
            try s.beginObject();
            try s.objectField("from");
            try s.write(@as(u32, @intCast(file_idx)));
            try s.objectField("to");
            try s.write(ext_id);
            try s.endObject();
        }
    }
    try s.endArray();
}

const Externals = struct {
    gpa: Gpa,
    names: std.ArrayList([]const u8) = .empty,
    by_name: std.StringHashMapUnmanaged(u32) = .empty,

    fn collect(gpa: Gpa, model_ptr: *const Model, h: *const Hierarchy, diff_opt: ?*const diff.DiffReport) !Externals {
        var externals = Externals{ .gpa = gpa };
        errdefer externals.deinit();
        for (model_ptr.files.items, 0..) |file, file_idx| {
            if (!fileInScope(model_ptr, h, file_idx, diff_opt)) continue;
            for (file.imports.items) |imp| {
                if (imp.excluded or imp.resolved != null) continue;
                if (Model.isExternalImport(imp.raw)) continue;
                if (externals.by_name.contains(imp.raw)) continue;
                const ext_id: u32 = @intCast(externals.names.items.len);
                try externals.names.append(gpa, imp.raw);
                try externals.by_name.put(gpa, imp.raw, ext_id);
            }
        }
        return externals;
    }

    fn deinit(self: *Externals) void {
        self.names.deinit(self.gpa);
        self.by_name.deinit(self.gpa);
        self.* = undefined;
    }

    fn id(self: *const Externals, name: []const u8) ?u32 {
        return self.by_name.get(name);
    }

    fn writeNodes(self: *const Externals, w: *std.Io.Writer) !void {
        for (self.names.items, 0..) |name, i| {
            try w.print("  ext{d} [shape=note, style=\"dashed,filled\", fillcolor=\"#fff3cd\", color=\"#e37400\", label=", .{i});
            try dotStr(w, name);
            try w.writeAll(", tooltip=\"unresolved module import\"];\n");
        }
    }
};

fn dotStr(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => {},
            else => try w.writeByte(c),
        }
    }
    try w.writeByte('"');
}

fn plural(n: u32, one: []const u8, many: []const u8) []const u8 {
    return if (n == 1) one else many;
}

test "facade grouping follows module and submodule directories" {
    const paths = [_][]const u8{
        "build.zig",
        "src/codegen.zig",
        "src/codegen/emit.zig",
        "src/editor.zig",
        "src/editor/api.zig",
        "src/editor/graph.zig",
        "src/editor/graph/edge.zig",
        "src/main.zig",
        "customworkflows/run.zig",
        "src/cli/support/io.zig",
        "src/proto_gen/orchengine/events/v1.pb.zig",
    };
    const generated: [paths.len]bool = @splat(false);
    const cycles: [paths.len]bool = @splat(false);
    const visible: [paths.len]bool = @splat(true);

    var h = try buildPaths(std.testing.allocator, &paths, &generated, &cycles, &visible);
    defer h.deinit();

    const codegen = h.groupOfFile(1);
    try std.testing.expectEqualStrings("codegen", h.groups.items[codegen].path);
    try std.testing.expectEqual(codegen, h.groupOfFile(2));
    try std.testing.expect(h.groups.items[codegen].is_facade);

    const editor = h.groupOfFile(3);
    try std.testing.expectEqualStrings("editor", h.groups.items[editor].path);
    try std.testing.expectEqual(editor, h.groupOfFile(4));
    try std.testing.expectEqual(editor, h.groups.items[h.groupOfFile(5)].parent.?);
    try std.testing.expectEqualStrings("editor/graph", h.groups.items[h.groupOfFile(6)].path);
    try std.testing.expectEqual(h.groupOfFile(5), h.groupOfFile(6));

    try std.testing.expectEqualStrings("main", h.groups.items[h.groupOfFile(7)].path);
    try std.testing.expectEqual(root_group, h.groupOfFile(0));
    try std.testing.expectEqualStrings("customworkflows", h.groups.items[h.groupOfFile(8)].path);
    try std.testing.expectEqualStrings("cli", h.groups.items[h.groupOfFile(9)].path);
    try std.testing.expectEqualStrings("proto_gen", h.groups.items[h.groupOfFile(10)].path);
}

test "graph exclusions keep analysis but hide files from the graph" {
    const paths = [_][]const u8{
        "src/main.zig",
        "src/unit_tests.zig",
        "src/codegen.zig",
        "src/codegen/emit.zig",
    };
    const generated: [paths.len]bool = @splat(false);
    const cycles: [paths.len]bool = @splat(false);
    const visible = [_]bool{ true, false, true, true };

    var h = try buildPaths(std.testing.allocator, &paths, &generated, &cycles, &visible);
    defer h.deinit();

    try std.testing.expect(!h.isVisible(1));
    try std.testing.expect(h.isVisible(0));
    try std.testing.expectEqual(@as(u32, 1), h.groups.items[h.groupOfFile(0)].file_count);
    try std.testing.expectEqual(@as(u32, 2), h.groups.items[h.groupOfFile(2)].file_count);
}

test "detailed graph nests submodules inside facades" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var m = Model{
        .gpa = alloc,
        .root = "",
        .title = "test",
        .settings = .{},
    };
    _ = try m.addFile("src/editor.zig", "");
    _ = try m.addFile("src/editor/api.zig", "");
    _ = try m.addFile("src/editor/graph.zig", "");
    _ = try m.addFile("src/editor/graph/edge.zig", "");

    var h = try build(&m);
    defer h.deinit();

    var aw = std.Io.Writer.Allocating.init(alloc);
    defer aw.deinit();
    try writeDetailed(&aw.writer, &m, &h, null);
    const dot = aw.written();

    try std.testing.expect(mem.find(u8, dot, "digraph imports") != null);
    try std.testing.expect(mem.find(u8, dot, "compound=true") != null);
    try std.testing.expect(mem.find(u8, dot, "label=\"editor\\nfacade · 4 files\"") != null);
    try std.testing.expect(mem.find(u8, dot, "label=\"graph\\nfacade · 2 files\"") != null);
    try std.testing.expect(mem.find(u8, dot, "label=\"graph.zig\"") != null);
}

test "parse graphviz plain layout" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const plain =
        \\graph 1 10 5
        \\node f0 2 4 1 0.5 "a.zig" rounded,filled box #8250df #f3e8fd
        \\node ext0 8 2 0.5 0.5 "mod" dashed filled note #e37400 #fff3cd
        \\stop
    ;
    var layout = try parsePlain(alloc, plain);
    defer layout.deinit();

    const file = layout.fileBox(0).?;
    try std.testing.expectApproxEqAbs(@as(f64, 108), file.x, 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 54), file.y, 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 72), file.w, 0.01);

    const ext = layout.externalBox(0).?;
    try std.testing.expectApproxEqAbs(@as(f64, 558), ext.x, 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 198), ext.y, 0.01);
}

test "payload embeds hierarchy and visible edges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var m = Model{
        .gpa = alloc,
        .root = "",
        .title = "test",
        .settings = .{},
    };
    _ = try m.addFile("src/a.zig", "");
    _ = try m.addFile("src/a/one.zig", "");
    _ = try m.addFile("src/unit_tests.zig", "");
    try m.config.graph_exclude.append(alloc, "src/unit_tests.zig");
    try m.files.items[0].imports.append(alloc, .{ .raw = "a/one.zig", .line = 2, .resolved = 1 });

    var h = try build(&m);
    defer h.deinit();
    var layout = Layout.empty(alloc);
    defer layout.deinit();

    var aw = std.Io.Writer.Allocating.init(alloc);
    defer aw.deinit();
    try writePayload(&aw.writer, &m, &h, &layout, null);
    const json = aw.written();

    try std.testing.expect(mem.find(u8, json, "\"groups\"") != null);
    try std.testing.expect(mem.find(u8, json, "\"nodes\"") != null);
    try std.testing.expect(mem.find(u8, json, "src/unit_tests.zig") == null);
    try std.testing.expect(mem.find(u8, json, "\"from\":0") != null);
}

test "payload excludes test-only types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var m = Model{
        .gpa = alloc,
        .root = "",
        .title = "test",
        .settings = .{},
    };
    _ = try m.addFile("src/a.zig", "");
    try m.types.append(alloc, .{ .name = "FakeTransport", .file = 0, .line = 1, .test_refs = 1 });
    try m.types.append(alloc, .{ .name = "Widget", .file = 0, .line = 5 });

    var h = try build(&m);
    defer h.deinit();
    var layout = Layout.empty(alloc);
    defer layout.deinit();

    var aw = std.Io.Writer.Allocating.init(alloc);
    defer aw.deinit();
    try writePayload(&aw.writer, &m, &h, &layout, null);
    const json = aw.written();

    try std.testing.expect(mem.find(u8, json, "FakeTransport") == null);
    try std.testing.expect(mem.find(u8, json, "Widget") != null);
}

test "module cycles detect facade cycles without file cycles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var m = Model{
        .gpa = alloc,
        .root = "",
        .title = "test",
        .settings = .{},
    };
    const a = try m.addFile("src/a.zig", "");
    _ = try m.addFile("src/a/one.zig", "");
    const b = try m.addFile("src/b.zig", "");
    _ = try m.addFile("src/b/one.zig", "");
    try m.files.items[a].imports.append(alloc, .{ .raw = "b/one.zig", .line = 3, .resolved = 3 });
    try m.files.items[b].imports.append(alloc, .{ .raw = "a/one.zig", .line = 4, .resolved = 1 });

    var hierarchy = try build(&m);
    defer hierarchy.deinit();

    const cycles = try detectModuleCycles(alloc, &m, &hierarchy);
    try std.testing.expectEqual(@as(usize, 1), cycles.len);
    try std.testing.expectEqual(@as(usize, 2), cycles[0].modules.len);
    try std.testing.expectEqualStrings("a", cycles[0].modules[0]);
    try std.testing.expectEqualStrings("b", cycles[0].modules[1]);
    try std.testing.expect(cycles[0].line > 0);
}

test "module cycles ignore test-only imports" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var m = Model{
        .gpa = alloc,
        .root = "",
        .title = "test",
        .settings = .{},
    };
    const a = try m.addFile("src/a.zig", "");
    _ = try m.addFile("src/a/one.zig", "");
    const b = try m.addFile("src/b.zig", "");
    _ = try m.addFile("src/b/one.zig", "");
    try m.files.items[a].imports.append(alloc, .{ .raw = "b/one.zig", .line = 3, .resolved = 3 });
    try m.files.items[b].imports.append(alloc, .{
        .raw = "a/one.zig",
        .alias = "a_one",
        .line = 4,
        .test_refs = 1,
        .in_test = true,
        .resolved = 1,
    });

    var hierarchy = try build(&m);
    defer hierarchy.deinit();

    try std.testing.expectEqual(@as(usize, 0), (try detectModuleCycles(alloc, &m, &hierarchy)).len);

    // A file-scope import used only by tests does not create production edges.
    m.files.items[b].imports.items[0].in_test = false;
    try std.testing.expectEqual(@as(usize, 0), (try detectModuleCycles(alloc, &m, &hierarchy)).len);

    // The same import becomes a production edge once a non-test reference exists.
    m.files.items[b].imports.items[0].prod_refs = 1;
    try std.testing.expectEqual(@as(usize, 1), (try detectModuleCycles(alloc, &m, &hierarchy)).len);
}

test "writeDetailed and writePayload prune files outside diff focus" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var m = Model{ .gpa = alloc, .root = "", .title = "test", .settings = .{} };
    const a = try m.addFile("src/mod_a/a.zig", "");
    const b = try m.addFile("src/mod_b/b.zig", "");
    const c = try m.addFile("src/mod_c/c.zig", "");
    try m.files.items[a].imports.append(alloc, .{ .raw = "../mod_b/b.zig", .line = 1, .resolved = b });
    try m.files.items[b].imports.append(alloc, .{ .raw = "../mod_c/c.zig", .line = 1, .resolved = c });

    var h = try build(&m);
    defer h.deinit();

    var d = diff.DiffReport{ .base_label = "main", .focus_depth = 1 };
    try d.focus.put(alloc, "src/mod_a/a.zig", {});
    try d.focus.put(alloc, "src/mod_b/b.zig", {});

    var dot_aw = std.Io.Writer.Allocating.init(alloc);
    defer dot_aw.deinit();
    try writeDetailed(&dot_aw.writer, &m, &h, &d);
    const dot = dot_aw.written();
    try std.testing.expect(mem.find(u8, dot, "a.zig") != null);
    try std.testing.expect(mem.find(u8, dot, "b.zig") != null);
    try std.testing.expect(mem.find(u8, dot, "c.zig") == null);
    try std.testing.expect(mem.find(u8, dot, "mod_c") == null);

    var layout = Layout.empty(alloc);
    defer layout.deinit();
    var json_aw = std.Io.Writer.Allocating.init(alloc);
    defer json_aw.deinit();
    try writePayload(&json_aw.writer, &m, &h, &layout, &d);
    const json = json_aw.written();
    try std.testing.expect(mem.find(u8, json, "src/mod_a/a.zig") != null);
    try std.testing.expect(mem.find(u8, json, "src/mod_b/b.zig") != null);
    try std.testing.expect(mem.find(u8, json, "src/mod_c/c.zig") == null);
    try std.testing.expect(mem.find(u8, json, "mod_c") == null);
}
