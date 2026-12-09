//! Health worker (Pulse · Health Intern): posts service-health status to
//! the private `#infra-updates` Zulip stream.
//!
//! Runs on the PC (systemd user timer, daily) and maintains exactly one
//! message in the single `Pulse` topic: it finds Pulse's previous message
//! (state file id first, then topic discovery) and edits it in place, or
//! posts a new one when none exists. All checks (services, Zulip API,
//! credential expiry facts) live in that one bullet list.
//!
//! Checks are deterministic `systemctl --user show` queries; no LLM step.
//! Configuration comes from the environment:
//!   ZULIP_SERVER, ZULIP_EMAIL, ZULIP_API_KEY
//! Flags: --check-only (print reports, post/edit nothing)

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const zulip = @import("zulip.zig");

const stream_name = "infra-updates";

const Check = struct {
    topic: []const u8,
    unit: []const u8,
};

const checks = [_]Check{
    .{ .topic = "pr-worker", .unit = "orchengine-worker.service" },
    .{ .topic = "patch-worker", .unit = "patch-worker.timer" },
    .{ .topic = "benchmark-worker", .unit = "benchmark-worker.timer" },
};

const Result = struct {
    topic: []const u8,
    unit: []const u8,
    state: []const u8,
    restarts: []const u8,
    since: []const u8,
};

const Config = struct {
    zulip: zulip.Config,
    state_path: []const u8,
    check_only: bool = false,
};

pub fn main(init: std.process.Init) !void {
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

    const zulip_ok = blk: {
        zclient.me() catch break :blk false;
        break :blk true;
    };

    var results: std.ArrayList(Result) = .empty;
    for (checks) |check| {
        const result = checkUnit(allocator, io, check) catch Result{
            .topic = check.topic,
            .unit = check.unit,
            .state = "unknown",
            .restarts = "?",
            .since = "",
        };
        try results.append(allocator, result);
    }

    const content = try formatCombinedReport(allocator, zulip_ok, results.items);
    if (config.check_only) {
        std.debug.print("{s}\n", .{content});
        return;
    }
    var state = try loadState(allocator, io, config.state_path);
    const id = try upsertTopicMessage(allocator, zclient, "Pulse", content, &state);
    try state.put("Pulse", id);
    try saveState(allocator, io, config.state_path, &state);
}

fn parseConfig(allocator: Allocator, init: std.process.Init) !Config {
    const env = init.environ_map;
    const home = env.get("HOME") orelse return error.MissingHome;
    var config = Config{
        .zulip = try zulip.Config.fromEnv(env),
        .state_path = try allocator.print("{s}/.local/state/health-worker/state.json", .{home}),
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

/// Topic -> message id map persisted between runs. The state file is the
/// primary idempotency mechanism (edit by id); topic discovery via the
/// messages API is only a fallback for a missing/corrupt-free state.
/// Corrupt state is an error, never a silent reset (which would repost).
fn loadState(allocator: Allocator, io: std.Io, path: []const u8) !std.StringHashMap(i64) {
    var map = std.StringHashMap(i64).init(allocator);
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024)) catch |err| {
        if (err == error.FileNotFound) return map;
        return err;
    };
    defer allocator.free(data);
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, data, .{}) catch
        return error.CorruptState;
    defer parsed.deinit();
    if (parsed.value != .object) return error.CorruptState;
    var it = parsed.value.object.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .integer) return error.CorruptState;
        try map.put(try allocator.dupe(u8, entry.key_ptr.*), entry.value_ptr.integer);
    }
    return map;
}

fn saveState(allocator: Allocator, io: std.Io, path: []const u8, state: *std.StringHashMap(i64)) !void {
    if (std.Io.Dir.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.writer.writeAll("{");
    var it = state.iterator();
    var first = true;
    while (it.next()) |entry| {
        if (!first) try out.writer.writeAll(",");
        first = false;
        try out.writer.print("\"{s}\":{d}", .{ entry.key_ptr.*, entry.value_ptr.* });
    }
    try out.writer.writeAll("}\n");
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

fn checkUnit(allocator: Allocator, io: std.Io, check: Check) !Result {
    const argv = [_][]const u8{
        "systemctl", "--user",               "show", check.unit,
        "-p",        "ActiveState",          "-p",   "NRestarts",
        "-p",        "ActiveEnterTimestamp",
    };
    const result = try std.process.run(allocator, io, .{
        .argv = &argv,
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(16 * 1024),
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (!result.term.success()) return error.SystemctlFailed;
    return parseShowOutput(allocator, check, result.stdout);
}

fn parseShowOutput(allocator: Allocator, check: Check, output: []const u8) !Result {
    var result = Result{ .topic = check.topic, .unit = check.unit, .state = "unknown", .restarts = "?", .since = "" };
    var lines = mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        if (mem.startsWith(u8, line, "ActiveState=")) {
            result.state = try allocator.dupe(u8, line["ActiveState=".len..]);
        } else if (mem.startsWith(u8, line, "NRestarts=")) {
            result.restarts = try allocator.dupe(u8, line["NRestarts=".len..]);
        } else if (mem.startsWith(u8, line, "ActiveEnterTimestamp=")) {
            result.since = try allocator.dupe(u8, line["ActiveEnterTimestamp=".len..]);
        }
    }
    return result;
}

/// Known credential facts that do not change between runs. Expiry dates
/// are constants of the issued credentials; updating them is a code
/// change made when the credential is rotated/replaced.
const credential_facts = [_][]const u8{
    "Worker GitHub token: dedicated read-only token pending (human gh copy in use)",
    "Cloudflare setup token: revoke pending (dashboard)",
    "Benchmark history PAT: expires 2027-01-07 (replace with GitHub App)",
};

fn formatCombinedReport(allocator: Allocator, zulip_ok: bool, results: []const Result) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.writer.writeAll("<!-- health:Pulse -->\n");
    try out.writer.print("- Zulip API: {s}\n", .{if (zulip_ok) "reachable" else "unreachable"});
    for (results) |result| {
        if (mem.eql(u8, result.restarts, "?")) {
            try out.writer.print("- {s} ({s}): {s}\n", .{ result.topic, result.unit, result.state });
        } else {
            try out.writer.print("- {s} ({s}): {s}, restarts {s}\n", .{ result.topic, result.unit, result.state, result.restarts });
        }
        if (result.since.len > 0) {
            try out.writer.print("  - Since: {s}\n", .{result.since});
        }
    }
    for (credential_facts) |fact| {
        try out.writer.print("- Credentials: {s}\n", .{fact});
    }
    return out.toOwnedSlice();
}

/// Maintains the single bot message in a topic. Primary path: edit the
/// message id recorded in the state file. Fallback: discover Pulse's
/// message in the topic (marker match first, then any bot-authored
/// message, e.g. manually seeded status cards) and adopt it. Only when
/// neither exists is a new message posted.
fn upsertTopicMessage(allocator: Allocator, zclient: zulip.Client, topic: []const u8, content: []const u8, state: *std.StringHashMap(i64)) !i64 {
    if (state.get(topic)) |id| {
        if (zclient.editMessage(id, content)) |_| {
            return id;
        } else |_| {}
    }
    const marker = try std.fmt.allocPrint(allocator, "<!-- health:{s} -->", .{topic});
    const messages = try zclient.streamTopicMessages(stream_name, topic);
    var fallback_id: ?i64 = null;
    for (messages) |message| {
        if (!mem.eql(u8, message.sender_email, zclient.config.email)) continue;
        if (mem.indexOf(u8, message.content, marker) != null) {
            try zclient.editMessage(message.id, content);
            return message.id;
        }
        if (fallback_id == null) fallback_id = message.id;
    }
    if (fallback_id) |id| {
        try zclient.editMessage(id, content);
        return id;
    }
    return zclient.postMessage(stream_name, topic, content);
}

test "parseShowOutput reads systemctl fields" {
    const allocator = std.testing.allocator;
    const check = Check{ .topic = "pr-worker", .unit = "orchengine-worker.service" };
    const output =
        \\ActiveState=active
        \\NRestarts=3
        \\ActiveEnterTimestamp=Wed 2026-12-09 16:17:47 -03
        \\
    ;
    const result = try parseShowOutput(allocator, check, output);
    defer allocator.free(result.state);
    defer allocator.free(result.restarts);
    defer allocator.free(result.since);
    try std.testing.expectEqualStrings("active", result.state);
    try std.testing.expectEqualStrings("3", result.restarts);
    try std.testing.expectEqualStrings("Wed 2026-12-09 16:17:47 -03", result.since);
}

test "formatCombinedReport emits marker and bullets" {
    const allocator = std.testing.allocator;
    const content = try formatCombinedReport(allocator, true, &.{
        .{
            .topic = "pr-worker",
            .unit = "orchengine-worker.service",
            .state = "active",
            .restarts = "0",
            .since = "Wed 2026-12-09 16:17:47 -03",
        },
    });
    defer allocator.free(content);
    try std.testing.expect(mem.startsWith(u8, content, "<!-- health:Pulse -->"));
    try std.testing.expect(mem.indexOf(u8, content, "- pr-worker (orchengine-worker.service): active, restarts 0") != null);
    try std.testing.expect(mem.indexOf(u8, content, "- Credentials:") != null);
}
