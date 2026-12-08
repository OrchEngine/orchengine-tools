//! Benchmark worker (Pickle · Benchmark Intern): posts nightly benchmark
//! summaries to the `#benchmarks` Zulip stream.
//!
//! Replaces the "Post the summary to Zulip" step in
//! `OrchEngine/orchengine`'s benchmark workflow: this process runs on the
//! PC (systemd user timer), polls the private `orchengine-benchmarks`
//! repo's `data/history.json` via the GitHub contents API, and posts each
//! new entry once through Zulip's Slack-incoming webhook endpoint, using
//! the same message text & topic ("Nightly runs") as the workflow did.
//!
//! Configuration comes from the environment:
//!   GITHUB_TOKEN, ZULIP_SERVER, ZULIP_EMAIL, ZULIP_API_KEY
//! Flags: --state FILE --check-only

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const zulip = @import("zulip.zig");

const history_url = "https://api.github.com/repos/OrchEngine/orchengine-benchmarks/contents/data/history.json";
const runs_url = "https://api.github.com/repos/OrchEngine/orchengine/actions/workflows/benchmark.yml/runs?per_page=1";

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
    benchmarks: []const Bench,
};

const State = struct {
    last_timestamp: []const u8 = "",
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

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    const zclient: zulip.Client = .{ .allocator = allocator, .http = &client, .config = config.zulip };

    const entry = try fetchLatestEntry(allocator, &client, config.github_token);
    std.log.info("latest entry: {s} commit={s} runner={s} benchmarks={d}", .{ entry.timestamp, entry.commit, entry.runner, entry.benchmarks.len });

    const state = loadState(allocator, io, config.state_path);
    if (mem.eql(u8, state.last_timestamp, entry.timestamp)) {
        std.log.info("no new benchmark entry (last={s})", .{state.last_timestamp});
        return;
    }

    const run_url = latestRunUrl(allocator, &client, config.github_token) orelse
        "https://github.com/OrchEngine/orchengine/actions/workflows/benchmark.yml";
    const text = try formatSummary(allocator, entry, run_url);

    if (config.check_only) {
        std.debug.print("{s}\n", .{text});
        return;
    }

    try zclient.slackIncoming("benchmarks", "Nightly runs", text);
    std.log.info("posted benchmark summary for {s}", .{entry.timestamp});
    try saveState(allocator, io, config.state_path, .{ .last_timestamp = entry.timestamp });
}

fn parseConfig(allocator: Allocator, init: std.process.Init) !Config {
    const env = init.environ_map;
    const home = env.get("HOME") orelse return error.MissingHome;
    var config = Config{
        .zulip = try zulip.Config.fromEnv(env),
        .github_token = env.get("GITHUB_TOKEN") orelse return error.MissingGithubToken,
        .state_path = try std.fmt.allocPrint(allocator, "{s}/.local/state/benchmark-worker/state.json", .{home}),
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

fn loadState(allocator: Allocator, io: std.Io, path: []const u8) State {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024)) catch return .{};
    const parsed = std.json.parseFromSlice(State, allocator, bytes, .{}) catch return .{};
    return parsed.value;
}

fn saveState(allocator: Allocator, io: std.Io, path: []const u8, state: State) !void {
    if (std.Io.Dir.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.json.Stringify.value(state, .{}, &out.writer);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.written() });
}

fn githubGet(allocator: Allocator, client: *std.http.Client, token: []const u8, url: []const u8) ![]const u8 {
    if (token.len == 0) return error.MissingGithubToken;
    const authorization = try mem.concat(allocator, u8, &.{ "Bearer ", token });
    var out: std.Io.Writer.Allocating = .init(allocator);
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        .extra_headers = &.{
            .{ .name = "Authorization", .value = authorization },
            .{ .name = "Accept", .value = "application/vnd.github+json" },
            .{ .name = "X-GitHub-Api-Version", .value = "2026-03-10" },
            .{ .name = "User-Agent", .value = "patch-worker" },
        },
        .response_writer = &out.writer,
    });
    if (@backingInt(result.status) < 200 or @backingInt(result.status) >= 300) return error.GithubHttpStatus;
    return out.written();
}

fn fetchLatestEntry(allocator: Allocator, client: *std.http.Client, token: []const u8) !HistoryEntry {
    const body = try githubGet(allocator, client, token, history_url);
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch
        return error.GithubInvalidJson;
    defer parsed.deinit();
    const content_b64 = parsed.value.object.get("content") orelse return error.GithubInvalidJson;
    if (content_b64 != .string) return error.GithubInvalidJson;
    var compact: std.ArrayList(u8) = .empty;
    defer compact.deinit(allocator);
    for (content_b64.string) |byte| {
        if (byte != '\n' and byte != '\r' and byte != ' ') try compact.append(allocator, byte);
    }
    const decoded_size = std.base64.standard.Decoder.calcSizeForSlice(compact.items) catch
        return error.GithubInvalidJson;
    const decoded = try allocator.alloc(u8, decoded_size);
    std.base64.standard.Decoder.decode(decoded, compact.items) catch return error.GithubInvalidJson;
    const entries = std.json.parseFromSlice([]HistoryEntry, allocator, decoded, .{}) catch
        return error.GithubInvalidJson;
    if (entries.value.len == 0) return error.EmptyHistory;
    return entries.value[entries.value.len - 1];
}

fn latestRunUrl(allocator: Allocator, client: *std.http.Client, token: []const u8) ?[]const u8 {
    const body = githubGet(allocator, client, token, runs_url) catch return null;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return null;
    const runs = parsed.value.object.get("workflow_runs") orelse return null;
    if (runs != .array or runs.array.items.len == 0) return null;
    const url = runs.array.items[0].object.get("html_url") orelse return null;
    if (url != .string) return null;
    return url.string;
}

fn formatSummary(allocator: Allocator, entry: HistoryEntry, run_url: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const date = if (entry.timestamp.len >= 10) entry.timestamp[0..10] else entry.timestamp;
    try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "**Nightly benchmark** · {s} · `{s}` · {s}\n\n| metric | value |\n|---|---|\n", .{ date, entry.commit, entry.runner }));
    for (entry.benchmarks) |bench| {
        const value = try formatValue(allocator, bench.value);
        try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "| {s} | {s} {s} |\n", .{ bench.name, value, bench.unit }));
    }
    try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "\n[Workflow run]({s}) · full report in the run artifact", .{run_url}));
    return out.toOwnedSlice(allocator);
}

fn formatValue(allocator: Allocator, value: f64) ![]const u8 {
    if (value == @floor(value) and @abs(value) < 9.0e15) {
        return std.fmt.allocPrint(allocator, "{d}", .{@as(i64, @intFromFloat(value))});
    }
    return std.fmt.allocPrint(allocator, "{d}", .{value});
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
    const entries = std.json.parseFromSlice([]HistoryEntry, std.testing.allocator,
        "[{\"timestamp\":\"2026-12-08T16:41:27.664Z\",\"commit\":\"078255d5\",\"runner\":\"linux-x64\",\"zig_version\":\"0.17.1\",\"benchmarks\":[{\"name\":\"frontend_build_ms\",\"unit\":\"ms\",\"value\":3436}]}]",
        .{}) catch unreachable;
    defer entries.deinit();
    try std.testing.expectEqualStrings("078255d5", entries.value[0].commit);
    try std.testing.expectEqual(@as(f64, 3436), entries.value[0].benchmarks[0].value);
}
