//! Benchmark worker (Pickle · Benchmark Intern): posts nightly benchmark
//! summaries to the `#benchmarks` Zulip stream.
//!
//! Replaces the "Post the summary to Zulip" step in
//! `OrchEngine/orchengine`'s benchmark workflow: this process runs on the
//! PC (systemd user timer), polls the private `orchengine-benchmarks`
//! repo's `data/history.json` via the GitHub contents API, and posts
//! a one-line update with dashboard and run links as the first message
//! of a new topic named for that run (`formatTopic`), so a reply
//! explaining one run lands under that run's topic instead of in a
//! single shared feed of unrelated runs.
//!
//! Cursor semantics (state file shape
//! `{"last_timestamp": "...", "last_missing_report_for": ...}`; the
//! second field is null until a missing-benchmark report has been
//! checkpointed, and state files written before it existed parse with a
//! null marker):
//!   * No state file (or an empty cursor): bootstrap at the latest retained
//!     history entry and post no summaries, so a fresh installation does
//!     not repost the retained history. The stale check below still
//!     applies, so bootstrapping onto an already-broken nightly does post
//!     one missing-benchmark report for that latest entry.
//!   * Rollback note: pre-change binaries reject the extra state field
//!     and fail closed with `InvalidState` on every tick until the field
//!     is stripped by hand. Forward migration (old state, new binary) is
//!     unaffected.
//!   * Otherwise replay, in history order, every retained entry after the
//!     cursor (e.g. all runs published while the PC was down), stopping at
//!     the first failure and checkpointing the cursor after each
//!     successful post before moving on to the next entry.
//!   * Corrupt or unreadable state is an error, never a silent reset to
//!     "new": a torn legacy state file must be fixed or removed by hand
//!     rather than causing a repost of the latest entry.
//!   * When nothing is pending but the latest entry is older than
//!     `missing_report_after_sec` (48h: at least one full daily cycle
//!     published nothing, so the workflow is failing, disabled, or its
//!     publish step is broken), post one missing-benchmark report to
//!     `#benchmarks` instead of staying silent, checkpointing
//!     `last_missing_report_for` so a continuing outage reports once per
//!     stale episode rather than on every daily tick. Without this, a
//!     broken nightly is indistinguishable from a quiet day, because
//!     only runs that did publish ever produce a post.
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
const dashboard_url = "https://orchengine-benchmarks.pages.dev/";
/// Honest fallback link for historical entries that carry no source-run
/// provenance: the workflow's run listing, not some specific run.
const workflow_runs_url = "https://github.com/OrchEngine/orchengine/actions/workflows/benchmark.yml";
/// A latest published entry older than this, with nothing newer, means
/// at least one full daily cycle produced no benchmark entry — the
/// workflow is failing, disabled, or its publish step never landed — so
/// the worker posts a missing-benchmark report instead of staying
/// silent. 48h tolerates GitHub schedule delays and a worker run that
/// lands before that day's publish completes; the backlog replay in
/// `run` still posts any entries that did publish in the meantime.
const missing_report_after_sec: i64 = 48 * 60 * 60;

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
    /// Run ID stamped onto entries by the workflow's publish job.
    /// `formatSummary` builds the run link from it when no explicit
    /// `workflow_run_url` was recorded.
    run_id: ?[]const u8 = null,
    benchmarks: []const Bench,
};

const State = struct {
    last_timestamp: []const u8,
    /// Timestamp of the latest history entry a missing-benchmark report
    /// was already posted for, so a continuing outage reports once per
    /// stale episode instead of on every daily tick. State files written
    /// before this field existed parse as null.
    last_missing_report_for: ?[]const u8 = null,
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
    const reported_missing_for: ?[]const u8 = if (state) |loaded| loaded.last_missing_report_for else null;
    var needs_bootstrap = true;
    var cursor: []const u8 = latest.timestamp;
    if (state) |loaded| {
        if (loaded.last_timestamp.len != 0) {
            needs_bootstrap = false;
            cursor = loaded.last_timestamp;
        }
    }

    if (needs_bootstrap) {
        std.log.info("no state cursor; bootstrapping at latest entry {s} without posting the retained backlog", .{latest.timestamp});
        if (!config.check_only) {
            try saveState(allocator, io, config.state_path, .{ .last_timestamp = latest.timestamp, .last_missing_report_for = reported_missing_for });
        }
    }

    const pending = pendingEntries(entries, cursor);
    if (pending.len == 0) {
        std.log.info("no new benchmark entry (last={s})", .{cursor});
        try reportMissingBenchmark(allocator, io, zclient, config, latest, cursor, reported_missing_for);
        return;
    }

    if (config.check_only) {
        for (pending) |entry| {
            const topic = try formatTopic(allocator, entry);
            const text = try formatSummary(allocator, entry);
            std.debug.print("topic: {s}\n{s}\n\n", .{ topic, text });
        }
        try reportMissingBenchmark(allocator, io, zclient, config, latest, latest.timestamp, reported_missing_for);
        return;
    }

    // Replay in history order. Each entry is checkpointed immediately
    // after its post succeeds, and any failure stops the loop (the error
    // propagates via `try`), so the next run resumes after the last
    // checkpointed entry. See the residual duplicate window above.
    for (pending) |entry| {
        const topic = try formatTopic(allocator, entry);
        const text = try formatSummary(allocator, entry);
        try zclient.slackIncoming("benchmarks", topic, text);
        std.log.info("posted benchmark summary for {s} to topic {s}", .{ entry.timestamp, topic });
        try saveState(allocator, io, config.state_path, .{ .last_timestamp = entry.timestamp, .last_missing_report_for = reported_missing_for });
    }

    // Replaying a backlog can itself end at a stale latest entry (the
    // PC was down, then the benchmark broke): report that in the same
    // run instead of waiting for the next daily tick to notice.
    try reportMissingBenchmark(allocator, io, zclient, config, latest, latest.timestamp, reported_missing_for);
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
    // Tolerate fields added by newer writers so a downgraded binary
    // still reads the cursor instead of failing closed on the whole file.
    return std.json.parseFromSlice(State, allocator, bytes, .{ .ignore_unknown_fields = true }) catch return error.InvalidState;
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
    // Tolerate fields added by newer publishers (e.g. run_id) instead of
    // failing closed on the whole history.
    const entries = std.json.parseFromSlice([]HistoryEntry, allocator, body, .{ .ignore_unknown_fields = true }) catch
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

/// Topic for one history entry's post: one topic per nightly run, named
/// `Nightly benchmark · <date> · <commit> · <runner>`, so each run's
/// summary is the first message of its own topic and follow-up replies
/// (e.g. an explanation of a regression in that run) land under that
/// topic. The runner keeps same-day runs on different runners in
/// distinct topics; a same-day, same-commit, same-runner re-run (even a
/// distinct `workflow_dispatch` with its own run id) shares the topic,
/// grouping the summaries under the date/commit they have in common.
/// Topics are plain text (no markdown backticks). The runner segment
/// is omitted for entries that carry none. The result is capped at
/// Zulip's 60-codepoint topic maximum, truncating the runner tail
/// first (date and commit always fit), so an over-long future runner
/// label cannot wedge posting on a rejected topic.
fn formatTopic(allocator: Allocator, entry: HistoryEntry) ![]const u8 {
    const date = if (entry.timestamp.len >= 10) entry.timestamp[0..10] else entry.timestamp;
    const full: []u8 = if (entry.runner.len == 0)
        try allocator.print("Nightly benchmark · {s} · {s}", .{ date, entry.commit })
    else
        try allocator.print("Nightly benchmark · {s} · {s} · {s}", .{ date, entry.commit, entry.runner });
    // Count codepoints (a leading byte is not a UTF-8 continuation
    // byte) and slice at the start of the 61st one, if any.
    var codepoints: usize = 0;
    for (full, 0..) |byte, index| {
        if (byte & 0xc0 == 0x80) continue;
        codepoints += 1;
        if (codepoints > 60) {
            defer allocator.free(full);
            return allocator.dupe(u8, full[0..index]);
        }
    }
    return full;
}

fn formatSummary(allocator: Allocator, entry: HistoryEntry) ![]const u8 {
    const date = if (entry.timestamp.len >= 10) entry.timestamp[0..10] else entry.timestamp;
    var owned_url: ?[]u8 = null;
    defer if (owned_url) |url| allocator.free(url);
    const run_url = provenanceUrl(entry) orelse blk: {
        const rid = entry.run_id orelse break :blk null;
        if (rid.len == 0) break :blk null;
        if (allocator.print("https://github.com/OrchEngine/orchengine/actions/runs/{s}", .{rid})) |url| {
            owned_url = url;
            break :blk url;
        } else |_| {
            break :blk null;
        }
    };
    const label: []const u8 = if (run_url != null) "run" else "runs";
    const day_url = try allocator.print("{s}{s}", .{ dashboard_url, date });
    defer allocator.free(day_url);
    return allocator.print("**Nightly benchmark** · {s} · `{s}` · [dashboard]({s}) · [{s}]({s})", .{
        date, entry.commit, day_url, label, run_url orelse workflow_runs_url,
    });
}

/// Posts the missing-benchmark report when the latest published entry
/// is stale (see `missingReportDue`) and no report has been posted for
/// that latest entry yet, then checkpoints `last_missing_report_for`.
/// This is the only signal a broken nightly produces in Zulip: without
/// it, a failing or disabled benchmark workflow is indistinguishable
/// from a quiet day, because the pending-entry path only ever posts runs
/// that did publish. `--check-only` prints the would-be post and
/// writes nothing, matching the pending-entry path.
fn reportMissingBenchmark(allocator: Allocator, io: std.Io, zclient: zulip.Client, config: Config, latest: HistoryEntry, cursor: []const u8, reported_for: ?[]const u8) !void {
    const now_sec: i64 = @divTrunc(std.Io.Clock.real.now(io).toMicroseconds(), 1_000_000);
    if (!missingReportDue(latest.timestamp, reported_for, now_sec)) return;
    const topic = try formatMissingTopic(allocator, latest);
    const text = try formatMissingSummary(allocator, latest, now_sec);
    if (config.check_only) {
        std.debug.print("topic: {s}\n{s}\n\n", .{ topic, text });
        return;
    }
    try zclient.slackIncoming("benchmarks", topic, text);
    std.log.warn("posted missing-benchmark report for stale latest entry {s} to topic {s}", .{ latest.timestamp, topic });
    try saveState(allocator, io, config.state_path, .{ .last_timestamp = cursor, .last_missing_report_for = latest.timestamp });
}

/// Whether a missing-benchmark report is due: the latest entry is older
/// than `missing_report_after_sec` and no report was posted for that
/// exact latest entry yet. An unparseable timestamp, or one in the
/// future, is never due; the string-ordered cursor logic still governs
/// posting summaries for such entries.
fn missingReportDue(latest_timestamp: []const u8, reported_for: ?[]const u8, now_sec: i64) bool {
    if (reported_for) |reported| {
        if (mem.eql(u8, reported, latest_timestamp)) return false;
    }
    const latest_sec = parseTimestampSec(latest_timestamp) orelse return false;
    return now_sec - latest_sec > missing_report_after_sec;
}

/// Topic for the missing-benchmark report, named for the last entry that
/// did publish (`Nightly benchmark missing · <date>`), so the report
/// sits apart from that run's own per-run topic and the next successful
/// run starts a fresh topic again.
fn formatMissingTopic(allocator: Allocator, entry: HistoryEntry) ![]const u8 {
    const date = if (entry.timestamp.len >= 10) entry.timestamp[0..10] else entry.timestamp;
    return allocator.print("Nightly benchmark missing · {s}", .{date});
}

/// One-line missing-benchmark report, mirroring `formatSummary`'s
/// shape: when publishing stopped, the last good commit, and links to
/// the dashboard day page and the workflow run listing where the
/// failure itself can be inspected.
fn formatMissingSummary(allocator: Allocator, entry: HistoryEntry, now_sec: i64) ![]const u8 {
    const date = if (entry.timestamp.len >= 10) entry.timestamp[0..10] else entry.timestamp;
    const age_days: i64 = blk: {
        const latest_sec = parseTimestampSec(entry.timestamp) orelse break :blk 0;
        break :blk @max(@divTrunc(now_sec - latest_sec, 86_400), 0);
    };
    return allocator.print("**Nightly benchmark missing** · no new run published since {s} · latest entry `{s}` ({d} days ago) · [dashboard]({s}{s}) · [workflow runs]({s})", .{ date, entry.commit, age_days, dashboard_url, date, workflow_runs_url });
}

/// Seconds since the Unix epoch for an ISO-8601 UTC timestamp
/// (`2026-12-09T01:10:08.070Z`): only the `YYYY-MM-DDTHH:MM:SS` prefix
/// is parsed; fractional seconds and anything after them are ignored.
/// Returns null for a malformed prefix or an out-of-range field.
fn parseTimestampSec(timestamp: []const u8) ?i64 {
    if (timestamp.len < 19) return null;
    if (timestamp[4] != '-' or timestamp[7] != '-' or timestamp[10] != 'T' or timestamp[13] != ':' or timestamp[16] != ':') return null;
    const year = parseFixedDigits(timestamp[0..4]) orelse return null;
    const month = parseFixedDigits(timestamp[5..7]) orelse return null;
    const day = parseFixedDigits(timestamp[8..10]) orelse return null;
    const hour = parseFixedDigits(timestamp[11..13]) orelse return null;
    const minute = parseFixedDigits(timestamp[14..16]) orelse return null;
    const second = parseFixedDigits(timestamp[17..19]) orelse return null;
    if (month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 59) return null;
    return daysFromCivil(year, month, day) * 86_400 + hour * 3_600 + minute * 60 + second;
}

fn parseFixedDigits(text: []const u8) ?i64 {
    var value: i64 = 0;
    for (text) |char| {
        if (char < '0' or char > '9') return null;
        value = value * 10 + @as(i64, char - '0');
    }
    return value;
}

/// Days from 1970-01-01 to `year`-`month`-`day` in the proleptic
/// Gregorian calendar (Howard Hinnant's `days_from_civil`).
fn daysFromCivil(year_in: i64, month: i64, day: i64) i64 {
    const year = if (month <= 2) year_in - 1 else year_in;
    const era = @divFloor(year, 400);
    const year_of_era = year - era * 400; // [0, 399]
    const month_prime = @rem(month + 9, 12); // March = 0, February = 11
    const day_of_year = @divFloor(month_prime * 153 + 2, 5) + day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100) + day_of_year;
    return era * 146_097 + day_of_era - 719_468;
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
        \\[{"timestamp":"2026-12-06T05:00:00.000Z","commit":"aaaa1111","runner":"linux-x64","run_id":"48200000001","future_field":true,"benchmarks":[]},
        \\ {"timestamp":"2026-12-07T05:00:00.000Z","commit":"bbbb2222","runner":"linux-x64","workflow_run_url":"https://example.invalid/runs/7","benchmarks":[]}]
    );
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("48200000001", entries[0].run_id.?);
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

test "formatSummary is a single line linking the dashboard and the run or listing" {
    const with_run = HistoryEntry{
        .timestamp = "2026-12-08T05:00:00.000Z",
        .commit = "078255d5",
        .runner = "linux-x64",
        .workflow_run_url = "https://github.com/OrchEngine/orchengine/actions/runs/123",
        .benchmarks = &.{.{ .name = "frontend_build_ms", .unit = "ms", .value = 3436 }},
    };
    const text = try formatSummary(std.testing.allocator, with_run);
    defer std.testing.allocator.free(text);
    const expected = "**Nightly benchmark** · 2026-12-08 · `078255d5` · [dashboard](https://orchengine-benchmarks.pages.dev/2026-12-08)";
    try std.testing.expectEqualStrings(expected ++ " · [run](https://github.com/OrchEngine/orchengine/actions/runs/123)", text);

    var historical = with_run;
    historical.workflow_run_url = null;
    const fallback = try formatSummary(std.testing.allocator, historical);
    defer std.testing.allocator.free(fallback);
    try std.testing.expectEqualStrings(expected ++ " · [runs](https://github.com/OrchEngine/orchengine/actions/workflows/benchmark.yml)", fallback);

    var by_run_id = with_run;
    by_run_id.workflow_run_url = null;
    by_run_id.run_id = "48201276296";
    const linked = try formatSummary(std.testing.allocator, by_run_id);
    defer std.testing.allocator.free(linked);
    try std.testing.expectEqualStrings(expected ++ " · [run](https://github.com/OrchEngine/orchengine/actions/runs/48201276296)", linked);
}

test "formatTopic names one topic per run from date, commit and runner" {
    const entry = HistoryEntry{
        .timestamp = "2026-12-09T01:10:08.070Z",
        .commit = "96b1035e",
        .runner = "linux-x64",
        .benchmarks = &.{},
    };
    const topic = try formatTopic(std.testing.allocator, entry);
    defer std.testing.allocator.free(topic);
    try std.testing.expectEqualStrings("Nightly benchmark · 2026-12-09 · 96b1035e · linux-x64", topic);

    // A different runner on the same day and commit gets its own topic.
    var macos = entry;
    macos.runner = "macos-arm64";
    const macos_topic = try formatTopic(std.testing.allocator, macos);
    defer std.testing.allocator.free(macos_topic);
    try std.testing.expectEqualStrings("Nightly benchmark · 2026-12-09 · 96b1035e · macos-arm64", macos_topic);
    try std.testing.expect(!mem.eql(u8, topic, macos_topic));

    // Entries without a runner omit the trailing segment instead of
    // leaving a dangling separator.
    var no_runner = entry;
    no_runner.runner = "";
    const bare_topic = try formatTopic(std.testing.allocator, no_runner);
    defer std.testing.allocator.free(bare_topic);
    try std.testing.expectEqualStrings("Nightly benchmark · 2026-12-09 · 96b1035e", bare_topic);

    // A same-day, same-commit, same-runner re-run at a different time
    // (a distinct dispatch with its own run id) shares the topic: the
    // topic is per (date, commit, runner), not per entry. Pinned so
    // making it strictly per-run later is a conscious change.
    var rerun = entry;
    rerun.timestamp = "2026-12-09T15:04:05.000Z";
    rerun.run_id = "48299999999";
    const rerun_topic = try formatTopic(std.testing.allocator, rerun);
    defer std.testing.allocator.free(rerun_topic);
    try std.testing.expectEqualStrings(topic, rerun_topic);

    // Zulip caps topic names at 60 codepoints: an over-long runner
    // label is truncated at the tail, keeping date and commit intact.
    var long_runner = entry;
    long_runner.runner = "a-very-long-runner-label-x64";
    const long_topic = try formatTopic(std.testing.allocator, long_runner);
    defer std.testing.allocator.free(long_topic);
    try std.testing.expectEqualStrings("Nightly benchmark · 2026-12-09 · 96b1035e · a-very-long-runn", long_topic);
    try std.testing.expectEqual(@as(usize, 60), std.unicode.utf8CountCodepoints(long_topic) catch unreachable);
}

test "parseTimestampSec parses ISO-8601 UTC prefixes and rejects malformed ones" {
    try std.testing.expectEqual(@as(i64, 0), parseTimestampSec("1970-01-01T00:00:00Z").?);
    try std.testing.expectEqual(@as(i64, 1796778608), parseTimestampSec("2026-12-09T01:10:08.070Z").?);
    try std.testing.expectEqual(@as(i64, 1796951408), parseTimestampSec("2026-12-11T01:10:08Z").?);
    // Only the prefix matters: a fractional part or zone suffix beyond
    // the seconds field does not change the result.
    try std.testing.expectEqual(parseTimestampSec("2026-12-09T01:10:08Z"), parseTimestampSec("2026-12-09T01:10:08.070+00:00"));
    try std.testing.expect(parseTimestampSec("") == null);
    try std.testing.expect(parseTimestampSec("2026-12-09") == null);
    try std.testing.expect(parseTimestampSec("2026-13-09T01:10:08Z") == null);
    try std.testing.expect(parseTimestampSec("2026-12-09 01:10:08Z") == null);
    try std.testing.expect(parseTimestampSec("abcd-12-09T01:10:08Z") == null);
    try std.testing.expect(parseTimestampSec("2026-12-09T25:10:08Z") == null);
}

test "missingReportDue fires only past the threshold and once per stale latest entry" {
    const latest = "2026-12-09T01:10:08.070Z";
    const latest_sec: i64 = 1796778608;
    // Fresh: same-day publish lag and the threshold boundary itself are
    // not an outage.
    try std.testing.expect(!missingReportDue(latest, null, latest_sec + 24 * 3_600));
    try std.testing.expect(!missingReportDue(latest, null, latest_sec + missing_report_after_sec));
    // Past the threshold with no report yet for this latest entry: due.
    try std.testing.expect(missingReportDue(latest, null, latest_sec + missing_report_after_sec + 1));
    // Already reported for this latest entry: not due again tomorrow.
    try std.testing.expect(!missingReportDue(latest, latest, latest_sec + 7 * 86_400));
    // A report for an older latest entry does not suppress the next
    // stale episode.
    try std.testing.expect(missingReportDue(latest, "2026-12-08T01:10:08.070Z", latest_sec + missing_report_after_sec + 1));
    // Malformed or future timestamps never fire.
    try std.testing.expect(!missingReportDue("garbage", null, latest_sec + 7 * 86_400));
    try std.testing.expect(!missingReportDue(latest, null, latest_sec - 3_600));
}

test "missing-benchmark report names the last good entry and links the failure" {
    const entry = HistoryEntry{
        .timestamp = "2026-12-09T01:10:08.070Z",
        .commit = "96b1035e",
        .runner = "linux-x64",
        .benchmarks = &.{},
    };
    const topic = try formatMissingTopic(std.testing.allocator, entry);
    defer std.testing.allocator.free(topic);
    try std.testing.expectEqualStrings("Nightly benchmark missing · 2026-12-09", topic);
    try std.testing.expectEqual(@as(usize, 38), std.unicode.utf8CountCodepoints(topic) catch unreachable);

    const text = try formatMissingSummary(std.testing.allocator, entry, 1796778608 + 2 * 86_400 + 3_600);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("**Nightly benchmark missing** · no new run published since 2026-12-09 · latest entry `96b1035e` (2 days ago) · [dashboard](https://orchengine-benchmarks.pages.dev/2026-12-09) · [workflow runs](https://github.com/OrchEngine/orchengine/actions/workflows/benchmark.yml)", text);
}

test "parseState accepts the existing cursor shape and rejects corrupt state" {
    const parsed = try parseState(std.testing.allocator, "{\"last_timestamp\":\"2026-12-08T05:00:00.000Z\"}");
    defer parsed.deinit();
    try std.testing.expectEqualStrings("2026-12-08T05:00:00.000Z", parsed.value.last_timestamp);
    try std.testing.expect(parsed.value.last_missing_report_for == null);

    const with_marker = try parseState(std.testing.allocator, "{\"last_timestamp\":\"2026-12-09T05:00:00.000Z\",\"last_missing_report_for\":\"2026-12-08T05:00:00.000Z\"}");
    defer with_marker.deinit();
    try std.testing.expectEqualStrings("2026-12-09T05:00:00.000Z", with_marker.value.last_timestamp);
    try std.testing.expectEqualStrings("2026-12-08T05:00:00.000Z", with_marker.value.last_missing_report_for.?);

    // Fields written by a newer worker are tolerated, not corrupt.
    const future_field = try parseState(std.testing.allocator, "{\"last_timestamp\":\"2026-12-08T05:00:00.000Z\",\"future_field\":true}");
    defer future_field.deinit();
    try std.testing.expectEqualStrings("2026-12-08T05:00:00.000Z", future_field.value.last_timestamp);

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

    // The on-disk shape is the cursor plus the missing-report marker
    // (null until a missing report has been checkpointed).
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(64 * 1024));
    try std.testing.expectEqualStrings("{\"last_timestamp\":\"2026-12-08T05:00:00.000Z\",\"last_missing_report_for\":null}", raw);

    // The temp file was renamed into place, not left behind.
    const tmp_path = try alloc.print("{s}.tmp", .{path});
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, tmp_path, .{}));

    // A second save replaces the cursor in place.
    try saveState(alloc, io, path, .{ .last_timestamp = "2026-12-09T05:00:00.000Z" });
    try std.testing.expectEqualStrings("2026-12-09T05:00:00.000Z", (try loadState(alloc, io, path)).?.last_timestamp);

    // A checkpointed missing-report marker round-trips alongside the cursor.
    try saveState(alloc, io, path, .{ .last_timestamp = "2026-12-09T05:00:00.000Z", .last_missing_report_for = "2026-12-08T05:00:00.000Z" });
    const after_marker = (try loadState(alloc, io, path)).?;
    try std.testing.expectEqualStrings("2026-12-09T05:00:00.000Z", after_marker.last_timestamp);
    try std.testing.expectEqualStrings("2026-12-08T05:00:00.000Z", after_marker.last_missing_report_for.?);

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

// ---------------------------------------------------------------------------
// Loopback mock for the Zulip Slack-incoming endpoint: exercises the
// `reportMissingBenchmark` wiring (post, checkpoint, check-only no-write,
// failure leaves the marker untouched) against the same one-request
// server pattern as the GitHub mock above, extended to read the POST
// body via Content-Length so the posted text can be asserted.

const MockSlackServer = struct {
    server: std.Io.net.Server,
    response: []const u8,
    request_buf: [8192]u8 = undefined,
    request_len: usize = 0,
    count: usize = 0,
};

fn mockSlackServe(mock: *MockSlackServer) void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    defer threaded.deinit();
    const io = threaded.io();
    var stream = mock.server.accept(io) catch return;
    defer stream.close(io);
    mock.count = 1;
    var total: usize = 0;
    var body_start: ?usize = null;
    var content_length: usize = 0;
    while (total < mock.request_buf.len) {
        var data = [_][]u8{mock.request_buf[total..]};
        const n = stream.read(io, data[0..]) catch break;
        if (n == 0) break;
        total += n;
        if (body_start == null) {
            if (mem.find(u8, mock.request_buf[0..total], "\r\n\r\n")) |idx| {
                body_start = idx + 4;
                const headers = mock.request_buf[0..idx];
                const cl_idx = mem.find(u8, headers, "Content-Length: ") orelse mem.find(u8, headers, "content-length: ");
                if (cl_idx) |cl| {
                    var i = cl + "Content-Length: ".len;
                    while (i < headers.len and headers[i] >= '0' and headers[i] <= '9') : (i += 1) {
                        content_length = content_length * 10 + (headers[i] - '0');
                    }
                }
            }
        }
        if (body_start) |bs| {
            if (total >= bs + content_length) break;
        }
    }
    mock.request_len = total;
    var writer = stream.writer(io, &.{});
    writer.interface.writeAll(mock.response) catch return;
    writer.interface.flush() catch return;
    stream.shutdown(io, .send) catch {};
}

const MockSlackOutcome = struct {
    err: ?anyerror = null,
    request: []const u8 = "",
    count: usize = 0,
};

fn runReportAgainstMock(allocator: Allocator, io: std.Io, status: []const u8, body: []const u8, state_path: []const u8, reported_for: ?[]const u8, check_only: bool) !MockSlackOutcome {
    const latest = HistoryEntry{ .timestamp = "2020-01-01T00:00:00.000Z", .commit = "abc12345", .runner = "linux-x64", .benchmarks = &.{} };
    if (check_only) {
        // Nothing may connect or be written in check-only mode.
        var client: std.http.Client = .{ .allocator = allocator, .io = io };
        defer client.deinit();
        const zclient: zulip.Client = .{ .allocator = allocator, .http = &client, .config = .{ .server = "http://127.0.0.1:1", .email = "mock@example.invalid", .api_key = "mock-key" } };
        const config = Config{ .zulip = zclient.config, .github_token = "unused", .state_path = state_path, .check_only = true };
        reportMissingBenchmark(allocator, io, zclient, config, latest, latest.timestamp, reported_for) catch |err| {
            return .{ .err = err, .request = "", .count = 0 };
        };
        return .{ .request = "", .count = 0 };
    }
    var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try addr.listen(io, .{});
    const port = server.socket.address.getPort();
    const response = try allocator.print("HTTP/1.1 {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ status, body.len, body });
    var mock: MockSlackServer = .{ .server = server, .response = response };
    defer mock.server.deinit(io);
    var thread = try std.Thread.spawn(.{}, mockSlackServe, .{&mock});
    var joined = false;
    defer if (!joined) thread.join();
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    const server_url = try allocator.print("http://127.0.0.1:{d}", .{port});
    const zclient: zulip.Client = .{ .allocator = allocator, .http = &client, .config = .{ .server = server_url, .email = "mock@example.invalid", .api_key = "mock-key" } };
    const config = Config{ .zulip = zclient.config, .github_token = "unused", .state_path = state_path, .check_only = false };
    var outcome: MockSlackOutcome = .{};
    reportMissingBenchmark(allocator, io, zclient, config, latest, latest.timestamp, reported_for) catch |err| {
        outcome.err = err;
    };
    thread.join();
    joined = true;
    outcome.request = try allocator.dupe(u8, mock.request_buf[0..mock.request_len]);
    outcome.count = mock.count;
    return outcome;
}

test "reportMissingBenchmark posts and checkpoints, respects check-only, and leaves state untouched on post failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const latest_ts = "2020-01-01T00:00:00.000Z";

    // Success: posts once to the Slack-incoming endpoint and checkpoints
    // cursor + marker together.
    const ok_path = try alloc.print(".zig-cache/tmp/{s}/ok-state.json", .{&tmp.sub_path});
    try saveState(alloc, io, ok_path, .{ .last_timestamp = latest_ts });
    const ok = try runReportAgainstMock(alloc, io, "200 OK", "{\"result\":\"success\",\"msg\":\"\",\"ok\":true}", ok_path, null, false);
    try std.testing.expect(ok.err == null);
    try std.testing.expectEqual(@as(usize, 1), ok.count);
    try std.testing.expect(mem.find(u8, ok.request, "/api/v1/external/slack_incoming") != null);
    try std.testing.expect(mem.find(u8, ok.request, "stream=benchmarks") != null);
    try std.testing.expect(mem.find(u8, ok.request, "Nightly benchmark missing") != null);
    const ok_state = (try loadState(alloc, io, ok_path)).?;
    try std.testing.expectEqualStrings(latest_ts, ok_state.last_timestamp);
    try std.testing.expectEqualStrings(latest_ts, ok_state.last_missing_report_for.?);

    // Check-only: prints instead of posting and writes no state file.
    const check_path = try alloc.print(".zig-cache/tmp/{s}/check-state.json", .{&tmp.sub_path});
    const check = try runReportAgainstMock(alloc, io, "200 OK", "{}", check_path, null, true);
    try std.testing.expect(check.err == null);
    try std.testing.expectEqual(@as(usize, 0), check.count);
    try std.testing.expect((try loadState(alloc, io, check_path)) == null);

    // Post failure: the error propagates and the marker is not checkpointed.
    const fail_path = try alloc.print(".zig-cache/tmp/{s}/fail-state.json", .{&tmp.sub_path});
    try saveState(alloc, io, fail_path, .{ .last_timestamp = latest_ts });
    const fail = try runReportAgainstMock(alloc, io, "500 Internal Server Error", "{}", fail_path, null, false);
    try std.testing.expect(fail.err != null);
    const fail_state = (try loadState(alloc, io, fail_path)).?;
    try std.testing.expect(fail_state.last_missing_report_for == null);
}
