//! Benchmark worker (Pickle · Benchmark Intern): posts nightly benchmark
//! summaries to the `#benchmarks` Zulip stream.
//!
//! Replaces the "Post the summary to Zulip" step in
//! `OrchEngine/orchengine`'s benchmark workflow: this process runs on the
//! PC (systemd user timer), polls the private `orchengine-benchmarks`
//! repo's `data/history.json` via the GitHub contents API, and posts
//! new entries through Zulip's Slack-incoming webhook endpoint, using
//! the same message text & topic ("Nightly runs") as the workflow did.
//!
//! Cursor semantics (state file keeps the existing
//! `{"last_timestamp": "..."}` shape):
//!   * No state file (or an empty cursor): bootstrap at the latest retained
//!     history entry and post nothing, so a fresh installation does not
//!     repost the retained history.
//!   * Otherwise replay, in history order, every retained entry after the
//!     cursor (e.g. all runs published while the PC was down), stopping at
//!     the first failure and checkpointing the cursor after each
//!     successful post before moving on to the next entry.
//!   * Corrupt or unreadable state is an error, never a silent reset to
//!     "new": a torn legacy state file must be fixed or removed by hand
//!     rather than causing a repost of the latest entry.
//!
//! State writes are atomic (write a sibling `.tmp` file, sync, rename over
//! the cursor), and invocations serialise on an exclusive lock on
//! `<state>.lock`: a second instance that cannot take the lock skips this
//! tick instead of racing the first instance's posts and checkpoints.
//!
//! Residual duplicate window: posting is at-least-once. If the process dies
//! after Zulip accepts a message but before the checkpoint rename lands,
//! the next run reposts that one entry. The Slack-incoming webhook returns
//! no message id, and neither it nor the regular messages API offers an
//! idempotency key this worker could rely on (`queue_id`/`local_id` are
//! local-echo fields, not server-side deduplication), so this window
//! cannot be closed with a reliable API; checkpointing immediately after
//! each post keeps it to at most one entry.
//!
//! Configuration comes from the environment:
//!   GITHUB_TOKEN, ZULIP_SERVER, ZULIP_EMAIL, ZULIP_API_KEY
//! Flags: --state FILE --check-only

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const zulip = @import("zulip.zig");

const history_url = "https://api.github.com/repos/OrchEngine/orchengine-benchmarks/contents/data/history.json";
/// Raw contents media type: returns the file bytes directly instead of the
/// base64 `content` field, which the contents API only supports up to 1 MB.
const history_accept = "application/vnd.github.raw+json";
/// Honest fallback link for historical entries that carry no source-run
/// provenance: the workflow's run listing, not some specific run.
const workflow_runs_url = "https://github.com/OrchEngine/orchengine/actions/workflows/benchmark.yml";

const Config = struct {
    zulip: zulip.Config,
    github_token: []const u8,
    state_path: []const u8,
    check_only: bool = false,
};

const Bench = struct {
    name: []const u8,
    unit: []const u8,
    value: f64,
};

const HistoryEntry = struct {
    timestamp: []const u8,
    commit: []const u8,
    runner: []const u8,
    zig_version: []const u8 = "",
    /// Source workflow-run URL recorded by the benchmark workflow when it
    /// publishes the entry. Historical entries omit it; `formatSummary`
    /// then falls back to the workflow listing instead of guessing a run.
    workflow_run_url: ?[]const u8 = null,
    benchmarks: []const Bench,
};

const State = struct {
    last_timestamp: []const u8,
};

pub fn main(init: std.process.Init) !void {
    // One-shot worker: arena over the process allocator so every allocation
    // is freed at exit and the debug allocator stays silent.
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    try run(arena.allocator(), init);
}

fn run(allocator: Allocator, init: std.process.Init) !void {
    const io = init.io;
    const config = try parseConfig(allocator, init);

    // Serialise real runs: holding the lock across the whole
    // fetch -> post -> checkpoint cycle prevents a timer tick that overlaps
    // a still-running worker from double-posting the same entries. The
    // lock is non-blocking; a skipped tick is picked up by the next one.
    // `--check-only` posts and writes nothing, so it needs no lock.
    var lock_file: ?std.Io.File = null;
    if (!config.check_only) {
        lock_file = try tryAcquireStateLock(allocator, io, config.state_path);
        if (lock_file == null) {
            std.log.warn("another benchmark-worker instance holds the state lock for {s}; skipping this run", .{config.state_path});
            return;
        }
    }
    defer if (lock_file) |*file| {
        file.unlock(io);
        file.close(io);
    };

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    const zclient: zulip.Client = .{ .allocator = allocator, .http = &client, .config = config.zulip };

    const entries = try fetchHistory(allocator, &client, config.github_token);
    const latest = entries[entries.len - 1];
    std.log.info("latest entry: {s} commit={s} runner={s} benchmarks={d}", .{ latest.timestamp, latest.commit, latest.runner, latest.benchmarks.len });

    // A corrupt state file is a hard error here, before anything is
    // posted, so the cursor is never silently reset and overwritten.
    const state = try loadState(allocator, io, config.state_path);
    const cursor: ?[]const u8 = blk: {
        const loaded = state orelse break :blk null;
        if (loaded.last_timestamp.len == 0) break :blk null;
        break :blk loaded.last_timestamp;
    };

    if (cursor == null) {
        std.log.info("no state cursor; bootstrapping at latest entry {s} without posting the retained backlog", .{latest.timestamp});
        if (!config.check_only) {
            try saveState(allocator, io, config.state_path, .{ .last_timestamp = latest.timestamp });
        }
        return;
    }

    const pending = pendingEntries(entries, cursor.?);
    if (pending.len == 0) {
        std.log.info("no new benchmark entry (last={s})", .{cursor.?});
        return;
    }

    if (config.check_only) {
        for (pending) |entry| {
            const text = try formatSummary(allocator, entry);
            std.debug.print("{s}\n\n", .{text});
        }
        return;
    }

    // Replay in history order. Each entry is checkpointed immediately
    // after its post succeeds, and any failure stops the loop (the error
    // propagates via `try`), so the next run resumes after the last
    // checkpointed entry. See the residual duplicate window above.
    for (pending) |entry| {
        const text = try formatSummary(allocator, entry);
        try zclient.slackIncoming("benchmarks", "Nightly runs", text);
        std.log.info("posted benchmark summary for {s}", .{entry.timestamp});
        try saveState(allocator, io, config.state_path, .{ .last_timestamp = entry.timestamp });
    }
}

fn parseConfig(allocator: Allocator, init: std.process.Init) !Config {
    const env = init.environ_map;
    const home = env.get("HOME") orelse return error.MissingHome;
    var config = Config{
        .zulip = try zulip.Config.fromEnv(env),
        .github_token = env.get("GITHUB_TOKEN") orelse return error.MissingGithubToken,
        .state_path = try allocator.print("{s}/.local/state/benchmark-worker/state.json", .{home}),
    };
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer args.deinit();
    _ = args.next();
    while (args.next()) |arg| {
        if (mem.eql(u8, arg, "--check-only")) {
            config.check_only = true;
        } else if (mem.eql(u8, arg, "--state")) {
            config.state_path = args.next() orelse return error.MissingFlagValue;
        } else {
            return error.UnknownArgument;
        }
    }
    return config;
}

/// Takes the exclusive lock on `<state_path>.lock` without blocking.
/// Returns null when another instance already holds it. The caller keeps
/// the returned file open (and locked) for the whole run; closing it
/// releases the lock.
fn tryAcquireStateLock(allocator: Allocator, io: std.Io, state_path: []const u8) !?std.Io.File {
    if (std.Io.Dir.path.dirname(state_path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    const lock_path = try mem.concat(allocator, u8, &.{ state_path, ".lock" });
    var file = try std.Io.Dir.cwd().createFile(io, lock_path, .{ .truncate = false });
    errdefer file.close(io);
    if (!try file.tryLock(io, .exclusive)) {
        file.close(io);
        return null;
    }
    return file;
}

fn parseState(allocator: Allocator, bytes: []const u8) !std.json.Parsed(State) {
    return std.json.parseFromSlice(State, allocator, bytes, .{}) catch return error.InvalidState;
}

/// Returns null only when no state file exists yet (bootstrap). Any other
/// read error, and any parse failure, is propagated: treating a corrupt
/// file as "no state" would silently reset the cursor and repost.
fn loadState(allocator: Allocator, io: std.Io, path: []const u8) !?State {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const parsed = try parseState(allocator, bytes);
    return parsed.value;
}

fn saveState(allocator: Allocator, io: std.Io, path: []const u8, state: State) !void {
    if (std.Io.Dir.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.json.Stringify.value(state, .{}, &out.writer);
    // Write to a sibling temp file and rename it over the cursor, so a
    // crash mid-write can never leave a truncated state file behind: the
    // previous cursor stays intact until the new one is complete on disk.
    const tmp_path = try mem.concat(allocator, u8, &.{ path, ".tmp" });
    errdefer std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
    {
        var file = try std.Io.Dir.cwd().createFile(io, tmp_path, .{ .truncate = true });
        defer file.close(io);
        try file.writeStreamingAll(io, out.written());
        try file.sync(io);
    }
    try std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), path, io);
}

fn githubGet(allocator: Allocator, client: *std.http.Client, token: []const u8, url: []const u8, accept: []const u8) ![]const u8 {
    if (token.len == 0) return error.MissingGithubToken;
    const authorization = try mem.concat(allocator, u8, &.{ "Bearer ", token });
    var out: std.Io.Writer.Allocating = .init(allocator);
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        // Authenticated request: never follow a redirect, so the client
        // cannot replay Authorization to a redirect target. The raw
        // contents endpoint answers 200 inline, so a redirect is an
        // error here, not a path to follow. Authorization must go in
        // extra_headers: the pinned Zig 0.17.1 HTTP client serializes
        // only extra_headers when sending, while privileged_headers are
        // merely tracked for redirect stripping and never emitted --
        // placing the header there would silently send the request
        // unauthenticated.
        .redirect_behavior = .not_allowed,
        .extra_headers = &.{
            .{ .name = "Authorization", .value = authorization },
            .{ .name = "Accept", .value = accept },
            .{ .name = "X-GitHub-Api-Version", .value = "2026-03-10" },
            .{ .name = "User-Agent", .value = "benchmark-worker" },
        },
        .response_writer = &out.writer,
    });
    const status = @backingInt(result.status);
    if (status < 200 or status >= 300) {
        // Numeric status only: never log headers or the token.
        std.log.warn("GitHub GET failed with HTTP status {d}", .{status});
        return error.GithubHttpStatus;
    }
    return out.written();
}

fn fetchHistory(allocator: Allocator, client: *std.http.Client, token: []const u8) ![]HistoryEntry {
    const body = try githubGet(allocator, client, token, history_url, history_accept);
    return parseHistory(allocator, body);
}

fn parseHistory(allocator: Allocator, body: []const u8) ![]HistoryEntry {
    const entries = std.json.parseFromSlice([]HistoryEntry, allocator, body, .{}) catch
        return error.GithubInvalidJson;
    if (entries.value.len == 0) return error.EmptyHistory;
    return entries.value;
}

/// Entries still to post for `cursor`, in history order. History is
/// appended chronologically (the publish step appends one entry per run),
/// so the pending set is the suffix after the last entry at or before the
/// cursor. A cursor that no longer appears in the retained history (e.g.
/// its entry aged out) still selects every retained entry after it by
/// timestamp; a cursor newer than every entry selects nothing.
fn pendingEntries(entries: []const HistoryEntry, cursor: []const u8) []const HistoryEntry {
    var start: usize = 0;
    for (entries, 0..) |entry, index| {
        if (mem.order(u8, entry.timestamp, cursor) != .gt) start = index + 1;
    }
    return entries[start..];
}

fn provenanceUrl(entry: HistoryEntry) ?[]const u8 {
    const url = entry.workflow_run_url orelse return null;
    if (url.len == 0) return null;
    return url;
}

fn formatSummary(allocator: Allocator, entry: HistoryEntry) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const date = if (entry.timestamp.len >= 10) entry.timestamp[0..10] else entry.timestamp;
    const header = try allocator.print("**Nightly benchmark** · {s} · `{s}` · {s}\n\n| metric | value |\n|---|---|\n", .{ date, entry.commit, entry.runner });
    try out.appendSlice(allocator, header);
    allocator.free(header);
    for (entry.benchmarks) |bench| {
        const value = try formatValue(allocator, bench.value);
        const row = try allocator.print("| {s} | {s} {s} |\n", .{ bench.name, value, bench.unit });
        try out.appendSlice(allocator, row);
        allocator.free(row);
        allocator.free(value);
    }
    // Link the entry's own recorded run when the workflow published one.
    // Historical entries have none: link the workflow run listing and
    // label it plural ("runs") instead of presenting an unrelated newest
    // run as if it were this entry's run.
    const link_url = provenanceUrl(entry) orelse workflow_runs_url;
    const link_label: []const u8 = if (provenanceUrl(entry) != null) "Workflow run" else "Workflow runs";
    const footer = try allocator.print("\n[{s}]({s}) · full report in the run artifact", .{ link_label, link_url });
    try out.appendSlice(allocator, footer);
    allocator.free(footer);
    return out.toOwnedSlice(allocator);
}

fn formatValue(allocator: Allocator, value: f64) ![]const u8 {
    if (value == @floor(value) and @abs(value) < 9.0e15) {
        return allocator.print("{d}", .{@as(i64, @intFromFloat(value))});
    }
    return allocator.print("{d}", .{value});
}

test "formatValue prints integers without decimals" {
    const a = try formatValue(std.testing.allocator, 3436);
    defer std.testing.allocator.free(a);
    try std.testing.expectEqualStrings("3436", a);
    const b = try formatValue(std.testing.allocator, 1.5);
    defer std.testing.allocator.free(b);
    try std.testing.expectEqualStrings("1.5", b);
}

test "history entry parses" {
    const entries = std.json.parseFromSlice([]HistoryEntry, std.testing.allocator, "[{\"timestamp\":\"2026-12-08T16:41:27.664Z\",\"commit\":\"078255d5\",\"runner\":\"linux-x64\",\"zig_version\":\"0.17.1\",\"benchmarks\":[{\"name\":\"frontend_build_ms\",\"unit\":\"ms\",\"value\":3436}]}]", .{}) catch unreachable;
    defer entries.deinit();
    try std.testing.expectEqualStrings("078255d5", entries.value[0].commit);
    try std.testing.expectEqual(@as(f64, 3436), entries.value[0].benchmarks[0].value);
    // Historical entries omit source-run provenance.
    try std.testing.expect(entries.value[0].workflow_run_url == null);
}

test "parseHistory keeps every entry and its provenance" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const entries = try parseHistory(arena.allocator(),
        \\[{"timestamp":"2026-12-06T05:00:00.000Z","commit":"aaaa1111","runner":"linux-x64","benchmarks":[]},
        \\ {"timestamp":"2026-12-07T05:00:00.000Z","commit":"bbbb2222","runner":"linux-x64","workflow_run_url":"https://example.invalid/runs/7","benchmarks":[]}]
    );
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("https://example.invalid/runs/7", entries[1].workflow_run_url.?);
}

test "parseHistory rejects empty history and the base64 envelope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.EmptyHistory, parseHistory(arena.allocator(), "[]"));
    // The default contents-API object (base64 `content`) is not a history;
    // the raw media type must be used instead of decoding it.
    try std.testing.expectError(error.GithubInvalidJson, parseHistory(arena.allocator(), "{\"content\":\"W10=\"}"));
}

test "pendingEntries replays retained entries after the cursor in order" {
    const entries = [_]HistoryEntry{
        .{ .timestamp = "2026-12-05T05:00:00.000Z", .commit = "a", .runner = "linux-x64", .benchmarks = &.{} },
        .{ .timestamp = "2026-12-06T05:00:00.000Z", .commit = "b", .runner = "linux-x64", .benchmarks = &.{} },
        .{ .timestamp = "2026-12-07T05:00:00.000Z", .commit = "c", .runner = "linux-x64", .benchmarks = &.{} },
        .{ .timestamp = "2026-12-08T05:00:00.000Z", .commit = "d", .runner = "linux-x64", .benchmarks = &.{} },
    };
    const after_b = pendingEntries(&entries, "2026-12-06T05:00:00.000Z");
    try std.testing.expectEqual(@as(usize, 2), after_b.len);
    try std.testing.expectEqualStrings("c", after_b[0].commit);
    try std.testing.expectEqualStrings("d", after_b[1].commit);
    // Cursor at the latest entry: nothing pending.
    try std.testing.expectEqual(@as(usize, 0), pendingEntries(&entries, "2026-12-08T05:00:00.000Z").len);
    // Cursor aged out of the retained history: replay what is retained
    // after it (everything here), without needing an exact match.
    try std.testing.expectEqual(@as(usize, 4), pendingEntries(&entries, "2026-12-01T05:00:00.000Z").len);
    // Cursor newer than every entry: nothing pending, never go backwards.
    try std.testing.expectEqual(@as(usize, 0), pendingEntries(&entries, "2027-01-01T05:00:00.000Z").len);
}

test "formatSummary links the recorded run, else the workflow listing" {
    const with_run = HistoryEntry{
        .timestamp = "2026-12-08T05:00:00.000Z",
        .commit = "078255d5",
        .runner = "linux-x64",
        .workflow_run_url = "https://github.com/OrchEngine/orchengine/actions/runs/123",
        .benchmarks = &.{.{ .name = "frontend_build_ms", .unit = "ms", .value = 3436 }},
    };
    const text = try formatSummary(std.testing.allocator, with_run);
    defer std.testing.allocator.free(text);
    try std.testing.expect(mem.find(u8, text, "[Workflow run](https://github.com/OrchEngine/orchengine/actions/runs/123)") != null);

    var historical = with_run;
    historical.workflow_run_url = null;
    const fallback = try formatSummary(std.testing.allocator, historical);
    defer std.testing.allocator.free(fallback);
    try std.testing.expect(mem.find(u8, fallback, "[Workflow runs](https://github.com/OrchEngine/orchengine/actions/workflows/benchmark.yml)") != null);
    try std.testing.expect(mem.find(u8, fallback, "actions/runs/123") == null);
}

test "parseState accepts the existing cursor shape and rejects corrupt state" {
    const parsed = try parseState(std.testing.allocator, "{\"last_timestamp\":\"2026-12-08T05:00:00.000Z\"}");
    defer parsed.deinit();
    try std.testing.expectEqualStrings("2026-12-08T05:00:00.000Z", parsed.value.last_timestamp);

    try std.testing.expectError(error.InvalidState, parseState(std.testing.allocator, "{"));
    try std.testing.expectError(error.InvalidState, parseState(std.testing.allocator, "{}"));
    try std.testing.expectError(error.InvalidState, parseState(std.testing.allocator, ""));
    try std.testing.expectError(error.InvalidState, parseState(std.testing.allocator, "{\"last_timestamp\":123}"));
}

test "state is missing-null, atomically saved, and corrupt state fails closed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try alloc.print(".zig-cache/tmp/{s}/state.json", .{&tmp.sub_path});

    // No state file yet: bootstrap signal, distinct from corrupt state.
    try std.testing.expect((try loadState(alloc, io, path)) == null);

    try saveState(alloc, io, path, .{ .last_timestamp = "2026-12-08T05:00:00.000Z" });
    const loaded = (try loadState(alloc, io, path)).?;
    try std.testing.expectEqualStrings("2026-12-08T05:00:00.000Z", loaded.last_timestamp);

    // The on-disk shape is unchanged.
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(64 * 1024));
    try std.testing.expectEqualStrings("{\"last_timestamp\":\"2026-12-08T05:00:00.000Z\"}", raw);

    // The temp file was renamed into place, not left behind.
    const tmp_path = try alloc.print("{s}.tmp", .{path});
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, tmp_path, .{}));

    // A second save replaces the cursor in place.
    try saveState(alloc, io, path, .{ .last_timestamp = "2026-12-09T05:00:00.000Z" });
    try std.testing.expectEqualStrings("2026-12-09T05:00:00.000Z", (try loadState(alloc, io, path)).?.last_timestamp);

    // Corrupt state is an error, never a silent reset to "new".
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "{\"last_timestamp\":" });
    try std.testing.expectError(error.InvalidState, loadState(alloc, io, path));
}

test "state lock refuses a second concurrent holder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try alloc.print(".zig-cache/tmp/{s}/state.json", .{&tmp.sub_path});

    var held = (try tryAcquireStateLock(alloc, io, path)).?;
    const second = try tryAcquireStateLock(alloc, io, path);
    try std.testing.expect(second == null);

    held.unlock(io);
    held.close(io);
    var again = (try tryAcquireStateLock(alloc, io, path)).?;
    again.unlock(io);
    again.close(io);
}

// ---------------------------------------------------------------------------
// Loopback mock for githubGet: proves the Authorization header is actually
// serialized onto the wire (in extra_headers, not the never-emitted
// privileged_headers), that redirects are not followed, and that non-2xx
// statuses surface as GithubHttpStatus. The server thread owns its own Io
// instance and records the raw request bytes in fixed buffers; the test
// thread joins it before inspecting them, so no allocation crosses threads.

const MockGithubServer = struct {
    server: std.Io.net.Server,
    response: []const u8,
    request_buf: [8192]u8 = undefined,
    request_len: usize = 0,
    second_buf: [8192]u8 = undefined,
    second_len: usize = 0,
    count: usize = 0,
};

fn mockGithubServe(mock: *MockGithubServer) void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    defer threaded.deinit();
    const io = threaded.io();
    var stream = mock.server.accept(io) catch return;
    defer stream.close(io);
    mock.count = 1;
    var total: usize = 0;
    while (total < mock.request_buf.len) {
        var data = [_][]u8{mock.request_buf[total..]};
        const n = stream.read(io, data[0..]) catch break;
        if (n == 0) break;
        total += n;
        if (mem.find(u8, mock.request_buf[0..total], "\r\n\r\n") != null) break;
    }
    mock.request_len = total;
    var writer = stream.writer(io, &.{});
    writer.interface.writeAll(mock.response) catch return;
    writer.interface.flush() catch return;
    stream.shutdown(io, .send) catch {};
    // Brief window for a buggy redirect-following client to reconnect:
    // a second request here means the redirect was followed.
    var fds = [_]std.posix.pollfd{.{ .fd = mock.server.socket.handle, .events = 1, .revents = 0 }}; // 1 = POLLIN
    const ready = std.posix.poll(&fds, 250) catch 0;
    if (ready == 0 or fds[0].revents & 1 == 0) return;
    var stream2 = mock.server.accept(io) catch return;
    defer stream2.close(io);
    mock.count = 2;
    var total2: usize = 0;
    while (total2 < mock.second_buf.len) {
        var data = [_][]u8{mock.second_buf[total2..]};
        const n = stream2.read(io, data[0..]) catch break;
        if (n == 0) break;
        total2 += n;
        if (mem.find(u8, mock.second_buf[0..total2], "\r\n\r\n") != null) break;
    }
    mock.second_len = total2;
    var writer2 = stream2.writer(io, &.{});
    writer2.interface.writeAll(mock.response) catch return;
    writer2.interface.flush() catch return;
}

const MockGithubOutcome = struct {
    body: ?[]const u8 = null,
    err: ?anyerror = null,
    request: []const u8 = "",
    second_request_len: usize = 0,
    count: usize = 0,
};

fn runGithubGetAgainstMock(allocator: Allocator, response_template: []const u8) !MockGithubOutcome {
    const io = std.testing.io;
    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try addr.listen(io, .{});
    const port = server.socket.address.getPort();
    const port_text = try allocator.print("{d}", .{port});
    const response = try mem.replaceOwned(u8, allocator, response_template, "{port}", port_text);

    var mock: MockGithubServer = .{ .server = server, .response = response };
    defer mock.server.deinit(io);

    var thread = try std.Thread.spawn(.{}, mockGithubServe, .{&mock});
    var joined = false;
    defer if (!joined) thread.join();

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    const url = try allocator.print("http://127.0.0.1:{d}/history.json", .{port});

    var outcome: MockGithubOutcome = .{};
    outcome.body = githubGet(allocator, &client, "mock-token-123", url, history_accept) catch |err| blk: {
        outcome.err = err;
        break :blk null;
    };

    thread.join();
    joined = true;

    outcome.request = try allocator.dupe(u8, mock.request_buf[0..mock.request_len]);
    outcome.second_request_len = mock.second_len;
    outcome.count = mock.count;
    return outcome;
}

test "githubGet sends Authorization on the wire and returns the raw body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const outcome = try runGithubGetAgainstMock(arena.allocator(), "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n[]");
    try std.testing.expect(outcome.err == null);
    try std.testing.expectEqualStrings("[]", outcome.body.?);
    try std.testing.expectEqual(@as(usize, 1), outcome.count);
    // Regression guard: Authorization in privileged_headers is never
    // serialized by the pinned client, so the header must be on the wire.
    try std.testing.expect(mem.find(u8, outcome.request, "Authorization: Bearer mock-token-123") != null);
    try std.testing.expect(mem.find(u8, outcome.request, "Accept: application/vnd.github.raw+json") != null);
}

test "githubGet maps a non-2xx status to GithubHttpStatus" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const outcome = try runGithubGetAgainstMock(arena.allocator(), "HTTP/1.1 401 Unauthorized\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}");
    try std.testing.expect(outcome.err.? == error.GithubHttpStatus);
    try std.testing.expectEqual(@as(usize, 1), outcome.count);
    try std.testing.expect(mem.find(u8, outcome.request, "Authorization: Bearer mock-token-123") != null);
}

test "githubGet does not follow redirects" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const outcome = try runGithubGetAgainstMock(arena.allocator(), "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:{port}/other\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    // .not_allowed turns the redirect into an error before any replay;
    // the mock must have seen exactly one request (no second fetch
    // carrying the Authorization header to the redirect target).
    try std.testing.expect(outcome.err != null);
    try std.testing.expectEqual(@as(usize, 1), outcome.count);
    try std.testing.expectEqual(@as(usize, 0), outcome.second_request_len);
}
