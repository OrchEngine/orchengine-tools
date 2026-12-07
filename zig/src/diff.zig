const std = @import("std");
const mem = std.mem;
const model = @import("model.zig");
const graph = @import("graph.zig");

const Model = model.Model;
const Gpa = model.Gpa;

pub const FnRef = struct {
    file: []const u8,
    name: []const u8,
    line: u32,
};

pub const CallEdgeDiff = struct {
    caller_file: []const u8,
    caller_name: []const u8,
    callee_file: []const u8,
    callee_name: []const u8,
    line: u32,
};

pub const StackNode = struct {
    file: []const u8,
    name: []const u8,
    line: u32,
    is_added_fn: bool,
    is_added_edge: bool,
};

pub const CallStackDiff = struct {
    root_file: []const u8,
    root_name: []const u8,
    nodes: []StackNode,
    added_fn_count: u32,
    added_edge_count: u32,
    is_new_root: bool,
};

pub const FileEdgeDiff = struct {
    from: []const u8,
    to: []const u8,
    from_mod: ?[]const u8 = null,
    to_mod: ?[]const u8 = null,
};

pub const ModuleEdgeDiff = struct {
    from: []const u8,
    to: []const u8,
};

pub const FileDiffStatus = enum {
    unchanged,
    added,
    modified,
};

pub const DiffReport = struct {
    base_label: []const u8,
    added_fns: std.ArrayList(FnRef) = .empty,
    removed_fns: std.ArrayList(FnRef) = .empty,
    added_calls: std.ArrayList(CallEdgeDiff) = .empty,
    removed_calls: std.ArrayList(CallEdgeDiff) = .empty,
    added_stacks: std.ArrayList(CallStackDiff) = .empty,
    removed_stacks: std.ArrayList(CallStackDiff) = .empty,
    added_files: std.ArrayList([]const u8) = .empty,
    removed_files: std.ArrayList([]const u8) = .empty,
    modified_files: std.ArrayList([]const u8) = .empty,
    added_file_edges: std.ArrayList(FileEdgeDiff) = .empty,
    removed_file_edges: std.ArrayList(FileEdgeDiff) = .empty,
    added_module_edges: std.ArrayList(ModuleEdgeDiff) = .empty,
    removed_module_edges: std.ArrayList(ModuleEdgeDiff) = .empty,
    file_status: std.StringHashMapUnmanaged(FileDiffStatus) = .empty,
    added_edge_keys: std.StringHashMapUnmanaged(void) = .empty,

    focus_depth: u32 = 2,
    full_report: bool = false,
    focus: std.StringHashMapUnmanaged(void) = .empty,

    pub fn fileStatus(self: *const DiffReport, file_path: []const u8) FileDiffStatus {
        return self.file_status.get(file_path) orelse .unchanged;
    }

    pub fn inFocus(self: *const DiffReport, file_path: []const u8) bool {
        return self.focus.contains(file_path);
    }

    pub fn hasAddedEdge(self: *const DiffReport, gpa: Gpa, from_path: []const u8, to_path: []const u8) bool {
        const key = gpa.print("{s}->{s}", .{ from_path, to_path }) catch return false;
        defer gpa.free(key);
        return self.added_edge_keys.contains(key);
    }
};

fn fnKey(gpa: Gpa, file_label: []const u8, fn_name: []const u8) ![]const u8 {
    return gpa.print("{s}::{s}", .{ file_label, fn_name });
}

fn edgeKey(gpa: Gpa, from: []const u8, to: []const u8) ![]const u8 {
    return gpa.print("{s}->{s}", .{ from, to });
}

fn callKey(gpa: Gpa, caller_file: []const u8, caller_name: []const u8, callee_file: []const u8, callee_name: []const u8) ![]const u8 {
    return gpa.print("{s}::{s}->{s}::{s}", .{ caller_file, caller_name, callee_file, callee_name });
}

fn topModuleName(h: *const graph.Hierarchy, file_idx: u32) ?[]const u8 {
    if (file_idx >= h.file_groups.len) return null;
    var g_idx = h.file_groups[file_idx];
    if (g_idx == graph.root_group) return null;
    while (g_idx < h.groups.items.len) {
        const g = h.groups.items[g_idx];
        const p = g.parent orelse return null;
        if (p == graph.root_group) return g.name;
        g_idx = p;
    }
    return null;
}

pub const ComputeOptions = struct {
    focus_depth: u32 = 2,
    full_report: bool = false,
    extra_changed_files: []const []const u8 = &.{},
};

pub fn compute(
    gpa: Gpa,
    base_model: *const Model,
    base_h: *const graph.Hierarchy,
    head_model: *const Model,
    head_h: *const graph.Hierarchy,
    base_label: []const u8,
    opts: ComputeOptions,
) !DiffReport {
    var out = DiffReport{
        .base_label = base_label,
        .focus_depth = opts.focus_depth,
        .full_report = opts.full_report,
    };

    // 1. Files diff.
    var base_files: std.StringHashMapUnmanaged(u32) = .empty;
    var head_files: std.StringHashMapUnmanaged(u32) = .empty;
    for (base_model.files.items, 0..) |_, idx| {
        const label = base_model.fileLabel(@intCast(idx));
        try base_files.put(gpa, label, @intCast(idx));
    }
    for (head_model.files.items, 0..) |_, idx| {
        const label = head_model.fileLabel(@intCast(idx));
        try head_files.put(gpa, label, @intCast(idx));
        if (!base_files.contains(label)) {
            try out.added_files.append(gpa, label);
            try out.file_status.put(gpa, label, .added);
        }
    }
    for (base_model.files.items, 0..) |_, idx| {
        const label = base_model.fileLabel(@intCast(idx));
        if (!head_files.contains(label)) {
            try out.removed_files.append(gpa, label);
        }
    }

    // 2. Functions diff.
    var base_fn_set: std.StringHashMapUnmanaged(u32) = .empty;
    var head_fn_set: std.StringHashMapUnmanaged(u32) = .empty;
    for (base_model.fns.items, 0..) |f, idx| {
        const k = try fnKey(gpa, base_model.fileLabel(f.file), f.name);
        try base_fn_set.put(gpa, k, @intCast(idx));
    }
    const head_fn_is_added = try gpa.alloc(bool, head_model.fns.items.len);
    @memset(head_fn_is_added, false);

    var changed_files: std.StringHashMapUnmanaged(void) = .empty;
    for (head_model.fns.items, 0..) |f, idx| {
        const fl = head_model.fileLabel(f.file);
        const k = try fnKey(gpa, fl, f.name);
        try head_fn_set.put(gpa, k, @intCast(idx));
        if (!base_fn_set.contains(k)) {
            head_fn_is_added[idx] = true;
            try out.added_fns.append(gpa, .{ .file = fl, .name = f.name, .line = f.line });
            try changed_files.put(gpa, fl, {});
        }
    }
    for (base_model.fns.items) |f| {
        const fl = base_model.fileLabel(f.file);
        const k = try fnKey(gpa, fl, f.name);
        if (!head_fn_set.contains(k)) {
            try out.removed_fns.append(gpa, .{ .file = fl, .name = f.name, .line = f.line });
            try changed_files.put(gpa, fl, {});
        }
    }

    // 3. Call edges diff.
    var base_call_set: std.StringHashMapUnmanaged(void) = .empty;
    var head_call_set: std.StringHashMapUnmanaged(void) = .empty;
    for (base_model.calls.items) |call| {
        const caller_idx = call.caller orelse continue;
        const callee_idx = call.resolved orelse continue;
        const caller_fn = base_model.fns.items[caller_idx];
        const callee_fn = base_model.fns.items[callee_idx];
        const k = try callKey(
            gpa,
            base_model.fileLabel(caller_fn.file),
            caller_fn.name,
            base_model.fileLabel(callee_fn.file),
            callee_fn.name,
        );
        try base_call_set.put(gpa, k, {});
    }

    var added_call_set: std.StringHashMapUnmanaged(void) = .empty;
    for (head_model.calls.items) |call| {
        const caller_idx = call.caller orelse continue;
        const callee_idx = call.resolved orelse continue;
        const caller_fn = head_model.fns.items[caller_idx];
        const callee_fn = head_model.fns.items[callee_idx];
        const caller_file = head_model.fileLabel(caller_fn.file);
        const callee_file = head_model.fileLabel(callee_fn.file);
        const k = try callKey(gpa, caller_file, caller_fn.name, callee_file, callee_fn.name);
        const gop = try head_call_set.getOrPut(gpa, k);
        if (gop.found_existing) continue;
        if (!base_call_set.contains(k)) {
            try added_call_set.put(gpa, k, {});
            try out.added_calls.append(gpa, .{
                .caller_file = caller_file,
                .caller_name = caller_fn.name,
                .callee_file = callee_file,
                .callee_name = callee_fn.name,
                .line = call.line,
            });
            try changed_files.put(gpa, caller_file, {});
        }
    }

    var seen_removed_calls: std.StringHashMapUnmanaged(void) = .empty;
    for (base_model.calls.items) |call| {
        const caller_idx = call.caller orelse continue;
        const callee_idx = call.resolved orelse continue;
        const caller_fn = base_model.fns.items[caller_idx];
        const callee_fn = base_model.fns.items[callee_idx];
        const caller_file = base_model.fileLabel(caller_fn.file);
        const callee_file = base_model.fileLabel(callee_fn.file);
        const k = try callKey(gpa, caller_file, caller_fn.name, callee_file, callee_fn.name);
        if (seen_removed_calls.contains(k)) continue;
        try seen_removed_calls.put(gpa, k, {});
        if (!head_call_set.contains(k)) {
            try out.removed_calls.append(gpa, .{
                .caller_file = caller_file,
                .caller_name = caller_fn.name,
                .callee_file = callee_file,
                .callee_name = callee_fn.name,
                .line = call.line,
            });
            try changed_files.put(gpa, caller_file, {});
        }
    }

    // 4. File and module import graph diff.
    var base_file_edges: std.StringHashMapUnmanaged(FileEdgeDiff) = .empty;
    var head_file_edges: std.StringHashMapUnmanaged(FileEdgeDiff) = .empty;
    var base_mod_edges: std.StringHashMapUnmanaged(ModuleEdgeDiff) = .empty;
    var head_mod_edges: std.StringHashMapUnmanaged(ModuleEdgeDiff) = .empty;

    try collectImportEdges(gpa, base_model, base_h, &base_file_edges, &base_mod_edges);
    try collectImportEdges(gpa, head_model, head_h, &head_file_edges, &head_mod_edges);

    var it_hfe = head_file_edges.iterator();
    while (it_hfe.next()) |entry| {
        if (!base_file_edges.contains(entry.key_ptr.*)) {
            try out.added_file_edges.append(gpa, entry.value_ptr.*);
            try out.added_edge_keys.put(gpa, entry.key_ptr.*, {});
            try changed_files.put(gpa, entry.value_ptr.from, {});
        }
    }
    var it_bfe = base_file_edges.iterator();
    while (it_bfe.next()) |entry| {
        if (!head_file_edges.contains(entry.key_ptr.*)) {
            try out.removed_file_edges.append(gpa, entry.value_ptr.*);
            try changed_files.put(gpa, entry.value_ptr.from, {});
        }
    }

    var it_hme = head_mod_edges.iterator();
    while (it_hme.next()) |entry| {
        if (!base_mod_edges.contains(entry.key_ptr.*)) {
            try out.added_module_edges.append(gpa, entry.value_ptr.*);
        }
    }
    var it_bme = base_mod_edges.iterator();
    while (it_bme.next()) |entry| {
        if (!head_mod_edges.contains(entry.key_ptr.*)) {
            try out.removed_module_edges.append(gpa, entry.value_ptr.*);
        }
    }

    for (opts.extra_changed_files) |fl| {
        try changed_files.put(gpa, fl, {});
    }

    var it_cf = changed_files.keyIterator();
    while (it_cf.next()) |file_ptr| {
        const fl = file_ptr.*;
        if (head_files.contains(fl) and !out.file_status.contains(fl)) {
            try out.file_status.put(gpa, fl, .modified);
            try out.modified_files.append(gpa, fl);
        }
    }

    // 4b. Focus set: seed with added/modified head files, BFS forward over resolved imports up to focus_depth.
    const FocusItem = struct { idx: u32, depth: u32 };
    var focus_queue: std.ArrayList(FocusItem) = .empty;
    for (out.added_files.items) |fl| {
        if (head_files.get(fl)) |idx| {
            if (head_h.file_visible[idx] and !(try out.focus.getOrPut(gpa, fl)).found_existing) {
                try focus_queue.append(gpa, .{ .idx = idx, .depth = 0 });
            }
        }
    }
    for (out.modified_files.items) |fl| {
        if (head_files.get(fl)) |idx| {
            if (head_h.file_visible[idx] and !(try out.focus.getOrPut(gpa, fl)).found_existing) {
                try focus_queue.append(gpa, .{ .idx = idx, .depth = 0 });
            }
        }
    }
    var q_head: usize = 0;
    while (q_head < focus_queue.items.len) : (q_head += 1) {
        const cur = focus_queue.items[q_head];
        if (cur.depth >= opts.focus_depth) continue;
        for (head_model.files.items[cur.idx].imports.items) |imp| {
            if (imp.excluded) continue;
            const target = imp.resolved orelse continue;
            if (!head_h.file_visible[target]) continue;
            const target_label = head_model.fileLabel(target);
            if ((try out.focus.getOrPut(gpa, target_label)).found_existing) continue;
            try focus_queue.append(gpa, .{ .idx = target, .depth = cur.depth + 1 });
        }
    }

    // 5. Added call stacks & removed call stacks.
    try computeAddedCallStacks(gpa, head_model, &base_fn_set, head_fn_is_added, &added_call_set, &out.added_stacks);
    try computeRemovedCallStacks(gpa, base_model, head_model, &head_fn_set, &head_call_set, &out.removed_stacks);

    sortFnRefs(out.added_fns.items);
    sortFnRefs(out.removed_fns.items);
    sortFileEdges(out.added_file_edges.items);
    sortFileEdges(out.removed_file_edges.items);
    sortModEdges(out.added_module_edges.items);
    sortModEdges(out.removed_module_edges.items);
    mem.sort([]const u8, out.added_files.items, {}, lessStr);
    mem.sort([]const u8, out.removed_files.items, {}, lessStr);
    mem.sort([]const u8, out.modified_files.items, {}, lessStr);

    return out;
}

fn collectImportEdges(
    gpa: Gpa,
    m: *const Model,
    h: *const graph.Hierarchy,
    file_edges: *std.StringHashMapUnmanaged(FileEdgeDiff),
    mod_edges: *std.StringHashMapUnmanaged(ModuleEdgeDiff),
) !void {
    for (m.files.items, 0..) |file, file_idx| {
        if (!h.file_visible[file_idx]) continue;
        const from_label = m.fileLabel(@intCast(file_idx));
        const from_mod = topModuleName(h, @intCast(file_idx));
        for (file.imports.items) |imp| {
            if (imp.excluded) continue;
            const target = imp.resolved orelse continue;
            if (!h.file_visible[target]) continue;
            const to_label = m.fileLabel(target);
            const to_mod = topModuleName(h, target);
            const fk = try edgeKey(gpa, from_label, to_label);
            try file_edges.put(gpa, fk, .{
                .from = from_label,
                .to = to_label,
                .from_mod = from_mod,
                .to_mod = to_mod,
            });

            if (from_mod) |fm| {
                if (to_mod) |tm| {
                    if (!mem.eql(u8, fm, tm)) {
                        const mk = try edgeKey(gpa, fm, tm);
                        try mod_edges.put(gpa, mk, .{ .from = fm, .to = tm });
                    }
                }
            }
        }
    }
}

fn computeAddedCallStacks(
    gpa: Gpa,
    head_model: *const Model,
    base_fn_set: *const std.StringHashMapUnmanaged(u32),
    head_fn_is_added: []const bool,
    added_call_set: *const std.StringHashMapUnmanaged(void),
    out_stacks: *std.ArrayList(CallStackDiff),
) !void {
    const nfns = head_model.fns.items.len;
    if (nfns == 0) return;

    // Reverse-reachability: which functions can reach an added function or an added call edge?
    const reaches_added = try gpa.alloc(bool, nfns);
    @memset(reaches_added, false);

    var queue: std.ArrayList(u32) = .empty;
    defer queue.deinit(gpa);

    for (head_fn_is_added, 0..) |is_added, idx| {
        if (is_added) {
            reaches_added[idx] = true;
            try queue.append(gpa, @intCast(idx));
        }
    }
    for (head_model.calls.items) |call| {
        const caller_idx = call.caller orelse continue;
        const callee_idx = call.resolved orelse continue;
        const caller_fn = head_model.fns.items[caller_idx];
        const callee_fn = head_model.fns.items[callee_idx];
        const k = try callKey(
            gpa,
            head_model.fileLabel(caller_fn.file),
            caller_fn.name,
            head_model.fileLabel(callee_fn.file),
            callee_fn.name,
        );
        if (added_call_set.contains(k) and !reaches_added[caller_idx]) {
            reaches_added[caller_idx] = true;
            try queue.append(gpa, caller_idx);
        }
    }

    var q_head: usize = 0;
    while (q_head < queue.items.len) : (q_head += 1) {
        const cur = queue.items[q_head];
        for (head_model.fns.items[cur].callers.items) |caller_idx| {
            if (!reaches_added[caller_idx]) {
                reaches_added[caller_idx] = true;
                try queue.append(gpa, caller_idx);
            }
        }
    }

    // Collect entry points that can reach added nodes/edges.
    var roots: std.ArrayList(u32) = .empty;
    defer roots.deinit(gpa);
    const is_root = try gpa.alloc(bool, nfns);
    @memset(is_root, false);

    for (head_model.fns.items, 0..) |f, idx| {
        if (!reaches_added[idx]) continue;
        if (mem.eql(u8, f.name, "main") or (f.is_pub and f.callers.items.len == 0)) {
            is_root[idx] = true;
            try roots.append(gpa, @intCast(idx));
        }
    }
    // Fallback: if some added functions/calls are not reachable from main/0-caller pub fns,
    // include roots with 0 callers (e.g. tests or private entry points) that reach added code.
    for (head_model.fns.items, 0..) |f, idx| {
        if (!reaches_added[idx] or is_root[idx]) continue;
        if (f.callers.items.len == 0) {
            is_root[idx] = true;
            try roots.append(gpa, @intCast(idx));
        }
    }

    const max_stacks: usize = 120;
    const max_depth: usize = 20;
    const max_per_root: usize = 20;

    var seen_sigs: std.StringHashMapUnmanaged(void) = .empty;
    const on_path = try gpa.alloc(bool, nfns);
    @memset(on_path, false);

    var path_fns: std.ArrayList(u32) = .empty;
    defer path_fns.deinit(gpa);
    var path_edges: std.ArrayList(bool) = .empty;
    defer path_edges.deinit(gpa);

    for (roots.items) |root_idx| {
        if (out_stacks.items.len >= max_stacks) break;
        var root_count: usize = 0;
        const root_fn = head_model.fns.items[root_idx];
        const root_k = try fnKey(gpa, head_model.fileLabel(root_fn.file), root_fn.name);
        const is_new_root = !base_fn_set.contains(root_k);

        try dfsAddedStacks(
            gpa,
            head_model,
            root_idx,
            root_idx,
            is_new_root,
            reaches_added,
            head_fn_is_added,
            added_call_set,
            on_path,
            &path_fns,
            &path_edges,
            &seen_sigs,
            out_stacks,
            &root_count,
            max_per_root,
            max_depth,
            max_stacks,
        );
    }

    mem.sort(CallStackDiff, out_stacks.items, {}, struct {
        fn less(_: void, a: CallStackDiff, b: CallStackDiff) bool {
            const sa = a.added_edge_count + a.added_fn_count;
            const sb = b.added_edge_count + b.added_fn_count;
            if (sa != sb) return sa > sb;
            return a.nodes.len > b.nodes.len;
        }
    }.less);
}

fn dfsAddedStacks(
    gpa: Gpa,
    m: *const Model,
    root_idx: u32,
    fn_idx: u32,
    is_new_root: bool,
    reaches_added: []const bool,
    head_fn_is_added: []const bool,
    added_call_set: *const std.StringHashMapUnmanaged(void),
    on_path: []bool,
    path_fns: *std.ArrayList(u32),
    path_edges: *std.ArrayList(bool),
    seen_sigs: *std.StringHashMapUnmanaged(void),
    out_stacks: *std.ArrayList(CallStackDiff),
    root_count: *usize,
    max_per_root: usize,
    max_depth: usize,
    max_stacks: usize,
) !void {
    if (out_stacks.items.len >= max_stacks or root_count.* >= max_per_root) return;
    if (path_fns.items.len >= max_depth) return;

    on_path[fn_idx] = true;
    try path_fns.append(gpa, fn_idx);
    defer {
        _ = path_fns.pop();
        on_path[fn_idx] = false;
    }

    var extended = false;
    const caller_fn = m.fns.items[fn_idx];
    const caller_file = m.fileLabel(caller_fn.file);

    for (caller_fn.call_sites.items) |call_idx| {
        if (out_stacks.items.len >= max_stacks or root_count.* >= max_per_root) break;
        const callee_idx = m.calls.items[call_idx].resolved orelse continue;
        if (on_path[callee_idx]) continue;
        if (!reaches_added[callee_idx]) continue;

        const callee_fn = m.fns.items[callee_idx];
        const callee_file = m.fileLabel(callee_fn.file);
        const ck = try callKey(gpa, caller_file, caller_fn.name, callee_file, callee_fn.name);
        const is_added_edge = added_call_set.contains(ck);

        extended = true;
        try path_edges.append(gpa, is_added_edge);
        try dfsAddedStacks(
            gpa,
            m,
            root_idx,
            callee_idx,
            is_new_root,
            reaches_added,
            head_fn_is_added,
            added_call_set,
            on_path,
            path_fns,
            path_edges,
            seen_sigs,
            out_stacks,
            root_count,
            max_per_root,
            max_depth,
            max_stacks,
        );
        _ = path_edges.pop();
    }

    if (!extended) {
        var added_fn_count: u32 = 0;
        var added_edge_count: u32 = 0;
        for (path_fns.items, 0..) |idx, i| {
            if (head_fn_is_added[idx]) added_fn_count += 1;
            if (i > 0 and path_edges.items[i - 1]) added_edge_count += 1;
        }
        if (added_fn_count == 0 and added_edge_count == 0) return;

        var sig_buf: std.ArrayList(u8) = .empty;
        for (path_fns.items, 0..) |idx, i| {
            if (i != 0) try sig_buf.appendSlice(gpa, "->");
            const f = m.fns.items[idx];
            try sig_buf.appendSlice(gpa, m.fileLabel(f.file));
            try sig_buf.appendSlice(gpa, "::");
            try sig_buf.appendSlice(gpa, f.name);
        }
        const sig = try sig_buf.toOwnedSlice(gpa);
        if (seen_sigs.contains(sig)) return;
        try seen_sigs.put(gpa, sig, {});

        const nodes = try gpa.alloc(StackNode, path_fns.items.len);
        for (path_fns.items, 0..) |idx, i| {
            const f = m.fns.items[idx];
            nodes[i] = .{
                .file = m.fileLabel(f.file),
                .name = f.name,
                .line = f.line,
                .is_added_fn = head_fn_is_added[idx],
                .is_added_edge = if (i > 0) path_edges.items[i - 1] else false,
            };
        }

        const root_fn = m.fns.items[root_idx];
        try out_stacks.append(gpa, .{
            .root_file = m.fileLabel(root_fn.file),
            .root_name = root_fn.name,
            .nodes = nodes,
            .added_fn_count = added_fn_count,
            .added_edge_count = added_edge_count,
            .is_new_root = is_new_root,
        });
        root_count.* += 1;
    }
}

fn computeRemovedCallStacks(
    gpa: Gpa,
    base_model: *const Model,
    head_model: *const Model,
    head_fn_set: *const std.StringHashMapUnmanaged(u32),
    head_call_set: *const std.StringHashMapUnmanaged(void),
    out_stacks: *std.ArrayList(CallStackDiff),
) !void {
    _ = head_model;
    for (base_model.chains.items) |chain| {
        if (chain.nodes.len < 2) continue;
        var has_missing = false;
        const nodes = try gpa.alloc(StackNode, chain.nodes.len);
        for (chain.nodes, 0..) |fn_idx, i| {
            const f = base_model.fns.items[fn_idx];
            const fl = base_model.fileLabel(f.file);
            const fk = try fnKey(gpa, fl, f.name);
            const missing_fn = !head_fn_set.contains(fk);
            var missing_edge = false;
            if (i > 0) {
                const prev = base_model.fns.items[chain.nodes[i - 1]];
                const ck = try callKey(gpa, base_model.fileLabel(prev.file), prev.name, fl, f.name);
                missing_edge = !head_call_set.contains(ck);
            }
            if (missing_fn or missing_edge) has_missing = true;
            nodes[i] = .{
                .file = fl,
                .name = f.name,
                .line = f.line,
                .is_added_fn = missing_fn,
                .is_added_edge = missing_edge,
            };
        }
        if (!has_missing) continue;
        const root_fn = base_model.fns.items[chain.root];
        try out_stacks.append(gpa, .{
            .root_file = base_model.fileLabel(root_fn.file),
            .root_name = root_fn.name,
            .nodes = nodes,
            .added_fn_count = 0,
            .added_edge_count = 0,
            .is_new_root = false,
        });
    }
}

fn lessStr(_: void, a: []const u8, b: []const u8) bool {
    return mem.order(u8, a, b) == .lt;
}

fn sortFnRefs(items: []FnRef) void {
    mem.sort(FnRef, items, {}, struct {
        fn less(_: void, a: FnRef, b: FnRef) bool {
            const c = mem.order(u8, a.file, b.file);
            if (c != .eq) return c == .lt;
            return mem.order(u8, a.name, b.name) == .lt;
        }
    }.less);
}

fn sortFileEdges(items: []FileEdgeDiff) void {
    mem.sort(FileEdgeDiff, items, {}, struct {
        fn less(_: void, a: FileEdgeDiff, b: FileEdgeDiff) bool {
            const c = mem.order(u8, a.from, b.from);
            if (c != .eq) return c == .lt;
            return mem.order(u8, a.to, b.to) == .lt;
        }
    }.less);
}

fn sortModEdges(items: []ModuleEdgeDiff) void {
    mem.sort(ModuleEdgeDiff, items, {}, struct {
        fn less(_: void, a: ModuleEdgeDiff, b: ModuleEdgeDiff) bool {
            const c = mem.order(u8, a.from, b.from);
            if (c != .eq) return c == .lt;
            return mem.order(u8, a.to, b.to) == .lt;
        }
    }.less);
}

test "diff detects added function, call edge, call stack, and file import" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var base = Model{ .gpa = alloc, .root = ".", .title = "base", .settings = .{} };
    try base.files.append(alloc, .{ .path = "src/main.zig", .dir = "src", .source = "" });
    try base.fns.append(alloc, .{
        .name = "main",
        .file = 0,
        .line = 1,
        .end_line = 5,
        .start = 0,
        .end = 10,
        .params = 0,
        .complexity = 1,
        .nesting = 0,
        .loc = 5,
        .is_pub = true,
        .has_doc = false,
    });
    const base_h = try graph.build(&base);

    var head = Model{ .gpa = alloc, .root = ".", .title = "head", .settings = .{} };
    try head.files.append(alloc, .{ .path = "src/main.zig", .dir = "src", .source = "" });
    try head.files.append(alloc, .{ .path = "src/mod/helper.zig", .dir = "src/mod", .source = "" });
    try head.files.items[0].imports.append(alloc, .{
        .raw = "mod/helper.zig",
        .resolved = 1,
        .line = 1,
    });
    try head.fns.append(alloc, .{
        .name = "main",
        .file = 0,
        .line = 1,
        .end_line = 6,
        .start = 0,
        .end = 10,
        .params = 0,
        .complexity = 1,
        .nesting = 0,
        .loc = 6,
        .is_pub = true,
        .has_doc = false,
    });
    try head.fns.append(alloc, .{
        .name = "runHelper",
        .file = 1,
        .line = 10,
        .end_line = 20,
        .start = 0,
        .end = 10,
        .params = 0,
        .complexity = 1,
        .nesting = 0,
        .loc = 10,
        .is_pub = true,
        .has_doc = false,
    });
    try head.calls.append(alloc, .{ .name = "runHelper", .receiver = null, .caller = 0, .resolved = 1, .line = 3 });
    try head.fns.items[0].call_sites.append(alloc, 0);
    try head.fns.items[1].callers.append(alloc, 0);
    const head_h = try graph.build(&head);

    const d = try compute(alloc, &base, &base_h, &head, &head_h, "main", .{});
    try std.testing.expectEqual(@as(usize, 1), d.added_files.items.len);
    try std.testing.expectEqual(@as(usize, 1), d.added_fns.items.len);
    try std.testing.expectEqualStrings("runHelper", d.added_fns.items[0].name);
    try std.testing.expectEqual(@as(usize, 1), d.added_calls.items.len);
    try std.testing.expectEqual(@as(usize, 1), d.added_file_edges.items.len);
    try std.testing.expectEqual(@as(usize, 1), d.added_stacks.items.len);
    try std.testing.expectEqual(@as(usize, 2), d.added_stacks.items[0].nodes.len);
    try std.testing.expect(d.added_stacks.items[0].nodes[1].is_added_fn);
    try std.testing.expect(d.added_stacks.items[0].nodes[1].is_added_edge);
}

test "diff focus BFS keeps 2-hop forward imports and hides deeper or unrelated files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const files = [_][]const u8{ "src/a.zig", "src/b.zig", "src/c.zig", "src/d.zig", "src/e.zig" };
    var base = Model{ .gpa = alloc, .root = ".", .title = "base", .settings = .{} };
    var head = Model{ .gpa = alloc, .root = ".", .title = "head", .settings = .{} };
    for (files) |p| {
        try base.files.append(alloc, .{ .path = p, .dir = "src", .source = "" });
        try head.files.append(alloc, .{ .path = p, .dir = "src", .source = "" });
    }
    // Chain a -> b -> c -> d in both base and head; e is unrelated.
    try base.files.items[0].imports.append(alloc, .{ .raw = "b.zig", .resolved = 1, .line = 1 });
    try base.files.items[1].imports.append(alloc, .{ .raw = "c.zig", .resolved = 2, .line = 1 });
    try base.files.items[2].imports.append(alloc, .{ .raw = "d.zig", .resolved = 3, .line = 1 });
    try head.files.items[0].imports.append(alloc, .{ .raw = "b.zig", .resolved = 1, .line = 1 });
    try head.files.items[1].imports.append(alloc, .{ .raw = "c.zig", .resolved = 2, .line = 1 });
    try head.files.items[2].imports.append(alloc, .{ .raw = "d.zig", .resolved = 3, .line = 1 });

    // Change a.zig by adding a function in head.
    try head.fns.append(alloc, .{
        .name = "changedFn",
        .file = 0,
        .line = 1,
        .end_line = 3,
        .start = 0,
        .end = 10,
        .params = 0,
        .complexity = 1,
        .nesting = 0,
        .loc = 3,
        .is_pub = true,
        .has_doc = false,
    });

    const base_h = try graph.build(&base);
    const head_h = try graph.build(&head);
    const d = try compute(alloc, &base, &base_h, &head, &head_h, "main", .{ .focus_depth = 2 });

    try std.testing.expect(d.inFocus("src/a.zig"));
    try std.testing.expect(d.inFocus("src/b.zig"));
    try std.testing.expect(d.inFocus("src/c.zig"));
    try std.testing.expect(!d.inFocus("src/d.zig"));
    try std.testing.expect(!d.inFocus("src/e.zig"));
}
