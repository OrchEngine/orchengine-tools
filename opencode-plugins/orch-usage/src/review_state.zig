//! The review's own files: outcome labels (`labels.json`) and done items
//! (`done.json`). The formats are the TypeScript review's (camelCase keys,
//! `version: 1`), pretty-printed with two spaces, written atomically with mode
//! 0600 in a 0700 directory, so files written by either program load in both.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const review_types = @import("review_types.zig");

pub const Error = error{ InvalidOutcome, EmptyText } || Allocator.Error || Io.File.Atomic.ReplaceError ||
    Io.Dir.CreateFileAtomicError || Io.Dir.CreateDirPathError || Io.File.Writer.Error;

const file_mode = Io.File.Permissions.fromMode(0o600);
const dir_mode = Io.File.Permissions.fromMode(0o700);
const max_file_bytes = 8 * 1024 * 1024;

/// `<path>`'s contents, or null when it is missing or unreadable.
fn readFile(arena: Allocator, io: Io, path: []const u8) ?[]const u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file_bytes)) catch null;
}

/// Replace `path` with `bytes` (temporary file + rename), creating the
/// parent directory with mode 0700.
pub fn writeAtomic(io: Io, path: []const u8, bytes: []const u8) Error!void {
    const dir_path = Io.Dir.path.dirname(path) orelse ".";
    _ = try Io.Dir.cwd().createDirPathStatus(io, dir_path, dir_mode);
    var atomic = try Io.Dir.cwd().createFileAtomic(io, path, .{ .permissions = file_mode, .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, bytes);
    try atomic.replace(io);
}

fn pretty(arena: Allocator, value: anytype) Allocator.Error![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    std.json.Stringify.value(value, .{ .whitespace = .indent_2, .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.written();
}

// --- labels ------------------------------------------------------------------

const LabelEntry = struct {
    outcome: []const u8,
    note: ?[]const u8 = null,
    taskType: ?[]const u8 = null,
    updatedAt: i64 = 0,
};

const LabelFile = struct {
    version: u32 = 1,
    sessions: std.json.ArrayHashMap(LabelEntry) = .{},
};

pub fn parseOutcome(text: []const u8) ?review_types.LabelOutcome {
    return std.meta.stringToEnum(review_types.LabelOutcome, text);
}

fn readLabelFile(arena: Allocator, io: Io, path: []const u8) LabelFile {
    const text = readFile(arena, io, path) orelse return .{};
    const parsed = std.json.parseFromSliceLeaky(LabelFile, arena, text, .{ .ignore_unknown_fields = true }) catch return .{};
    return if (parsed.version == 1) parsed else .{};
}

/// Every stored label in file order; a missing or corrupt file is no labels.
pub fn loadLabels(arena: Allocator, io: Io, path: []const u8) Allocator.Error![]review_types.SessionLabel {
    const file = readLabelFile(arena, io, path);
    var list: std.ArrayList(review_types.SessionLabel) = .empty;
    for (file.sessions.map.keys(), file.sessions.map.values()) |id, entry| {
        const outcome = parseOutcome(entry.outcome) orelse continue;
        try list.append(arena, .{ .session_id = id, .outcome = outcome, .note = entry.note, .task_type = entry.taskType, .updated_at_ms = entry.updatedAt });
    }
    return list.toOwnedSlice(arena);
}

fn saveLabelFile(arena: Allocator, io: Io, path: []const u8, file: LabelFile) Error!void {
    try writeAtomic(io, path, try pretty(arena, file));
}

pub fn setLabel(
    arena: Allocator,
    io: Io,
    path: []const u8,
    label: review_types.SessionLabel,
) Error!void {
    var file = readLabelFile(arena, io, path);
    try file.sessions.map.put(arena, label.session_id, .{
        .outcome = @tagName(label.outcome),
        .note = label.note,
        .taskType = label.task_type,
        .updatedAt = label.updated_at_ms,
    });
    try saveLabelFile(arena, io, path, file);
}

/// True when a label existed and was removed.
pub fn removeLabel(arena: Allocator, io: Io, path: []const u8, session_id: []const u8) Error!bool {
    var file = readLabelFile(arena, io, path);
    if (!file.sessions.map.orderedRemove(session_id)) return false;
    try saveLabelFile(arena, io, path, file);
    return true;
}

// --- done items --------------------------------------------------------------

const DoneEntry = struct {
    id: []const u8,
    createdAt: i64,
    text: []const u8,
    sessionID: ?[]const u8 = null,
    tags: []const []const u8 = &.{},
};

const DoneFile = struct {
    version: u32 = 1,
    items: []const DoneEntry = &.{},
};

fn readDoneFile(arena: Allocator, io: Io, path: []const u8) DoneFile {
    const text = readFile(arena, io, path) orelse return .{};
    const parsed = std.json.parseFromSliceLeaky(DoneFile, arena, text, .{ .ignore_unknown_fields = true }) catch return .{};
    return if (parsed.version == 1) parsed else .{};
}

fn toItem(entry: DoneEntry) review_types.DoneItem {
    return .{ .id = entry.id, .created_at_ms = entry.createdAt, .text = entry.text, .session_id = entry.sessionID, .tags = entry.tags };
}

/// Done items created in `[from_ms, to_ms)`, oldest first.
pub fn listDone(arena: Allocator, io: Io, path: []const u8, from_ms: i64, to_ms: i64) Allocator.Error![]review_types.DoneItem {
    var list: std.ArrayList(review_types.DoneItem) = .empty;
    for (readDoneFile(arena, io, path).items) |entry| {
        if (entry.createdAt >= from_ms and entry.createdAt < to_ms) try list.append(arena, toItem(entry));
    }
    return list.toOwnedSlice(arena);
}

fn base36(arena: Allocator, value: u64) Allocator.Error![]const u8 {
    if (value == 0) return "0";
    var buffer: [13]u8 = undefined;
    var index: usize = buffer.len;
    var rest = value;
    while (rest > 0) : (rest /= 36) {
        index -= 1;
        buffer[index] = "0123456789abcdefghijklmnopqrstuvwxyz"[@intCast(rest % 36)];
    }
    return arena.dupe(u8, buffer[index..]);
}

/// `done_<time in base 36>_<6 random base-36 characters>`.
fn newId(arena: Allocator, io: Io, now_ms: i64) Allocator.Error![]const u8 {
    var random: [6]u8 = undefined;
    io.random(&random);
    for (&random) |*byte| byte.* = "0123456789abcdefghijklmnopqrstuvwxyz"[byte.* % 36];
    return arena.print("done_{s}_{s}", .{ try base36(arena, @intCast(now_ms)), random });
}

fn byCreated(_: void, left: DoneEntry, right: DoneEntry) bool {
    return left.createdAt < right.createdAt;
}

pub fn addDone(
    arena: Allocator,
    io: Io,
    path: []const u8,
    now_ms: i64,
    text: []const u8,
    session_id: ?[]const u8,
    tags: []const []const u8,
) Error!review_types.DoneItem {
    if (text.len == 0) return error.EmptyText;
    const entry: DoneEntry = .{ .id = try newId(arena, io, now_ms), .createdAt = now_ms, .text = text, .sessionID = session_id, .tags = tags };
    const existing = readDoneFile(arena, io, path).items;
    const items = try arena.alloc(DoneEntry, existing.len + 1);
    @memcpy(items[0..existing.len], existing);
    items[existing.len] = entry;
    mem.sort(DoneEntry, items, {}, byCreated);
    try writeAtomic(io, path, try pretty(arena, DoneFile{ .items = items }));
    return toItem(entry);
}

// --- tests -------------------------------------------------------------------

fn tempPath(arena: Allocator, io: Io, tmp: *std.testing.TmpDir, name: []const u8) ![]const u8 {
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    return arena.print("{s}/state/{s}", .{ dir, name });
}

test "labels round-trip through the state directory" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(arena, io, &tmp, "labels.json");

    try std.testing.expectEqual(@as(usize, 0), (try loadLabels(arena, io, path)).len);
    try std.testing.expect(parseOutcome("useful") != null);
    try std.testing.expect(parseOutcome("nonsense") == null);
    try setLabel(arena, io, path, .{ .session_id = "ses_test", .outcome = .rework, .note = "repeated reads", .task_type = "debug", .updated_at_ms = 42 });
    const labels = try loadLabels(arena, io, path);
    try std.testing.expectEqual(@as(usize, 1), labels.len);
    try std.testing.expectEqual(review_types.LabelOutcome.rework, labels[0].outcome);
    try std.testing.expectEqualStrings("repeated reads", labels[0].note.?);
    try std.testing.expectEqualStrings("debug", labels[0].task_type.?);
    try std.testing.expect(try removeLabel(arena, io, path, "ses_test"));
    try std.testing.expect(!try removeLabel(arena, io, path, "ses_test"));
    try std.testing.expectEqual(@as(usize, 0), (try loadLabels(arena, io, path)).len);
}

test "labels and done items read the TypeScript file format" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const labels_path = try tempPath(arena, io, &tmp, "labels.json");
    try writeAtomic(io, labels_path,
        \\{"version":1,"sessions":{"ses_a":{"outcome":"useful","note":"n","updatedAt":5},"ses_b":{"outcome":"bogus","updatedAt":6}}}
    );
    const labels = try loadLabels(arena, io, labels_path);
    try std.testing.expectEqual(@as(usize, 1), labels.len);
    try std.testing.expectEqualStrings("ses_a", labels[0].session_id);

    const done_path = try tempPath(arena, io, &tmp, "done.json");
    try writeAtomic(io, done_path,
        \\{"version":1,"items":[{"id":"done_x","createdAt":10,"text":"old","tags":["a","b"]}]}
    );
    const items = try listDone(arena, io, done_path, 0, 100);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqual(@as(usize, 2), items[0].tags.len);
    try std.testing.expect(items[0].session_id == null);
}

test "done items persist and filter by range" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tempPath(arena, io, &tmp, "done.json");

    const item = try addDone(arena, io, path, 1_000_000, "ship the outline tool", "ses_done", &.{"tooling"});
    try std.testing.expectEqualStrings("ship the outline tool", item.text);
    try std.testing.expect(mem.startsWith(u8, item.id, "done_"));
    try std.testing.expectError(error.EmptyText, addDone(arena, io, path, 5, "", null, &.{}));
    const all = try listDone(arena, io, path, 0, std.math.maxInt(i64));
    try std.testing.expectEqual(@as(usize, 1), all.len);
    try std.testing.expectEqualStrings("ses_done", all[0].session_id.?);
    try std.testing.expectEqual(@as(usize, 1), (try listDone(arena, io, path, 999_999, 1_000_001)).len);
    try std.testing.expectEqual(@as(usize, 0), (try listDone(arena, io, path, 990_000, 995_000)).len);
}

test "base 36 ids match JavaScript's toString(36)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings("3zz", try base36(arena_state.allocator(), 5183));
    try std.testing.expectEqualStrings("0", try base36(arena_state.allocator(), 0));
}
