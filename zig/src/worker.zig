//! PR status worker: polls GitHub and keeps one Zulip topic per pull request.
//!
//! For every open PR in one repository the worker maintains a status message
//! (PR state + check-run counts) and relays the dependency report link as soon
//! as it appears in the PR comments. Closed PRs resolve their topic; reopened
//! ones restore it. State lives in a small JSON file so a restart does not
//! repost, and every cycle reloads it from disk.
//!
//! This is tooling, not an OrchEngine workflow: it talks to the GitHub and
//! Zulip HTTP APIs directly with `std.http`, so it needs no runtime.
//!
//! Configuration comes from the environment:
//!   GITHUB_TOKEN, ZULIP_SERVER, ZULIP_EMAIL, ZULIP_API_KEY
//! Flags: --repo OWNER/NAME --channel NAME --state FILE --interval SECONDS --once

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;

/// Marker the dependency-preview workflow writes in its PR comment.
const report_marker = "<!-- zigdepends-preview -->";

const Config = struct {
    github_token: []const u8,
    zulip_server: []const u8,
    zulip_email: []const u8,
    zulip_api_key: []const u8,
    owner: []const u8,
    repo: []const u8,
    channel: []const u8,
    state_path: []const u8,
    interval_s: u32 = 60,
    once: bool = false,
};

const PrState = struct {
    number: i64,
    topic: []const u8 = "",
    status_message_id: ?i64 = null,
    last_status: []const u8 = "",
    last_report_url: []const u8 = "",
    resolved: bool = false,
};

const State = struct {
    prs: []PrState = &.{},
};

const Ctx = struct {
    allocator: Allocator,
    http: *std.http.Client,
};

const Reply = struct {
    status: u16,
    body: []const u8,
};

pub fn main(init: std.process.Init) !void {
    const config = try parseConfig(init);

    var client: std.http.Client = .{ .allocator = init.gpa, .io = init.io };
    defer client.deinit();

    while (true) {
        syncOnce(&client, config, init) catch |err| {
            std.log.err("sync failed: {t}", .{err});
        };
        if (config.once) return;
        try std.Io.sleep(init.io, std.Io.Duration.fromMilliseconds(config.interval_s * 1000), .awake);
    }
}

fn parseConfig(init: std.process.Init) !Config {
    const env = init.environ_map;
    var config = Config{
        .github_token = env.get("GITHUB_TOKEN") orelse return error.MissingGithubToken,
        .zulip_server = env.get("ZULIP_SERVER") orelse return error.MissingZulipServer,
        .zulip_email = env.get("ZULIP_EMAIL") orelse return error.MissingZulipEmail,
        .zulip_api_key = env.get("ZULIP_API_KEY") orelse return error.MissingZulipApiKey,
        .owner = "OrchEngine",
        .repo = "orchengine",
        .channel = "prs",
        .state_path = "worker-state.json",
    };
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    _ = args.next();
    while (args.next()) |arg| {
        if (mem.eql(u8, arg, "--once")) {
            config.once = true;
        } else if (mem.eql(u8, arg, "--repo")) {
            try applyRepo(&config, args.next() orelse return error.MissingFlagValue);
        } else if (mem.eql(u8, arg, "--channel")) {
            config.channel = args.next() orelse return error.MissingFlagValue;
        } else if (mem.eql(u8, arg, "--state")) {
            config.state_path = args.next() orelse return error.MissingFlagValue;
        } else if (mem.eql(u8, arg, "--interval")) {
            const value = args.next() orelse return error.MissingFlagValue;
            config.interval_s = try std.fmt.parseInt(u32, value, 10);
        } else {
            return error.UnknownArgument;
        }
    }
    return config;
}

fn applyRepo(config: *Config, value: []const u8) !void {
    const slash = mem.findScalar(u8, value, '/') orelse return error.InvalidRepo;
    config.owner = value[0..slash];
    config.repo = value[slash + 1 ..];
}

fn syncOnce(client: *std.http.Client, config: Config, init: std.process.Init) !void {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    var ctx = Ctx{ .allocator = allocator, .http = client };

    const loaded = try loadState(allocator, init.io, config.state_path);
    var entries: std.ArrayList(PrState) = .empty;
    try entries.appendSlice(allocator, loaded.prs);
    const open = try listPullRequests(&ctx, config, "open");
    for (open) |pr| try syncPr(&ctx, config, &entries, pr);
    const closed = try listPullRequests(&ctx, config, "closed");
    for (entries.items) |*entry| try settleClosed(&ctx, config, entry, closed);
    try saveState(allocator, init.io, config.state_path, .{ .prs = entries.items });
}

// ---------------------------------------------------------------------------
// HTTP

fn request(
    ctx: Ctx,
    method: std.http.Method,
    url: []const u8,
    headers: []const std.http.Header,
    payload: ?[]const u8,
) !Reply {
    var out: std.Io.Writer.Allocating = .init(ctx.allocator);
    const result = try ctx.http.fetch(.{
        .location = .{ .url = url },
        .method = method,
        .extra_headers = headers,
        .payload = payload,
        .response_writer = &out.writer,
    });
    return .{ .status = @backingInt(result.status), .body = out.written() };
}

fn githubGet(ctx: Ctx, token: []const u8, url: []const u8) !Reply {
    if (token.len == 0) return error.MissingToken;
    const authorization = try mem.concat(ctx.allocator, u8, &.{ "Bearer ", token });
    const reply = try request(ctx, .GET, url, &.{
        .{ .name = "Authorization", .value = authorization },
        .{ .name = "Accept", .value = "application/vnd.github+json" },
        .{ .name = "X-GitHub-Api-Version", .value = "2026-03-10" },
        .{ .name = "User-Agent", .value = "orchengine-tools" },
    }, null);
    if (reply.status < 200 or reply.status >= 300) return error.GithubHttpStatus;
    return reply;
}

const Field = struct { name: []const u8, value: []const u8 };

fn zulipCall(
    ctx: Ctx,
    config: Config,
    method: std.http.Method,
    path: []const u8,
    fields: []const Field,
) !Reply {
    const base = mem.trimEnd(u8, config.zulip_server, "/");
    if (base.len == 0) return error.MissingServerUrl;
    const url = try mem.concat(ctx.allocator, u8, &.{ base, "/api/v1/", path });
    const raw = try mem.concat(ctx.allocator, u8, &.{ config.zulip_email, ":", config.zulip_api_key });
    const encoded = try ctx.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(raw.len));
    const authorization = try mem.concat(ctx.allocator, u8, &.{ "Basic ", std.base64.standard.Encoder.encode(encoded, raw) });
    const body = try encodeForm(ctx.allocator, fields);

    const reply = try request(ctx, method, url, &.{
        .{ .name = "Authorization", .value = authorization },
        .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
    }, body);
    if (reply.status != 200) return error.ZulipHttpStatus;
    const parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, reply.body, .{}) catch
        return error.ZulipInvalidJson;
    const result = parsed.value.object.get("result") orelse return error.ZulipInvalidJson;
    if (!mem.eql(u8, result.string, "success")) return error.ZulipApiError;
    return reply;
}

/// Percent-encodes one form value. Keeps the unreserved characters of RFC 3986
/// and escapes everything else as `%XX`, with a space as `+`.
fn encodeForm(allocator: Allocator, fields: []const Field) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (fields, 0..) |field, index| {
        if (index > 0) try out.append(allocator, '&');
        try appendEncoded(allocator, &out, field.name);
        try out.append(allocator, '=');
        try appendEncoded(allocator, &out, field.value);
    }
    return out.toOwnedSlice(allocator);
}

fn appendEncoded(allocator: Allocator, out: *std.ArrayList(u8), value: []const u8) !void {
    for (value) |byte| {
        switch (byte) {
            'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => try out.append(allocator, byte),
            ' ' => try out.append(allocator, '+'),
            else => {
                const hex = "0123456789ABCDEF";
                try out.appendSlice(allocator, &.{ '%', hex[byte >> 4], hex[byte & 0x0f] });
            },
        }
    }
}

// ---------------------------------------------------------------------------
// GitHub reads

fn listPullRequests(ctx: *Ctx, config: Config, state_name: []const u8) ![]std.json.Value {
    const url = try ctx.allocator.print(
        "https://api.github.com/repos/{s}/{s}/pulls?state={s}&sort=updated&direction=desc&per_page=100",
        .{ config.owner, config.repo, state_name },
    );
    const reply = try githubGet(ctx.*, config.github_token, url);
    const parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, reply.body, .{}) catch
        return error.GithubInvalidJson;
    return parsed.value.array.items;
}

fn findPr(entries: *std.ArrayList(PrState), number: i64) ?usize {
    for (entries.items, 0..) |entry, index| {
        if (entry.number == number) return index;
    }
    return null;
}

const CheckSummary = struct { passed: i64 = 0, running: i64 = 0, failed: i64 = 0 };

fn checkSummary(ctx: *Ctx, config: Config, sha: []const u8) !CheckSummary {
    const url = try ctx.allocator.print(
        "https://api.github.com/repos/{s}/{s}/commits/{s}/check-runs?per_page=100",
        .{ config.owner, config.repo, sha },
    );
    const reply = try githubGet(ctx.*, config.github_token, url);
    const parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, reply.body, .{}) catch
        return error.GithubInvalidJson;
    var summary = CheckSummary{};
    const runs = parsed.value.object.get("check_runs") orelse return summary;
    for (runs.array.items) |run| {
        const object = run.object;
        const status = object.get("status") orelse continue;
        if (!mem.eql(u8, status.string, "completed")) {
            summary.running += 1;
            continue;
        }
        const conclusion = object.get("conclusion") orelse {
            summary.running += 1;
            continue;
        };
        if (mem.eql(u8, conclusion.string, "success") or mem.eql(u8, conclusion.string, "neutral") or
            mem.eql(u8, conclusion.string, "skipped"))
        {
            summary.passed += 1;
        } else {
            summary.failed += 1;
        }
    }
    return summary;
}

fn latestReportUrl(ctx: *Ctx, config: Config, number: i64) ![]const u8 {
    const url = try ctx.allocator.print(
        "https://api.github.com/repos/{s}/{s}/issues/{d}/comments?per_page=100",
        .{ config.owner, config.repo, number },
    );
    const reply = try githubGet(ctx.*, config.github_token, url);
    const parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, reply.body, .{}) catch
        return error.GithubInvalidJson;
    var latest: []const u8 = "";
    for (parsed.value.array.items) |comment| {
        const body = comment.object.get("body") orelse continue;
        if (body != .string) continue;
        const marker = mem.find(u8, body.string, report_marker) orelse continue;
        const rest = body.string[marker + report_marker.len ..];
        const open = mem.find(u8, rest, "](") orelse continue;
        const after = rest[open + 2 ..];
        const close = mem.findScalar(u8, after, ')') orelse continue;
        latest = after[0..close];
    }
    return latest;
}

// ---------------------------------------------------------------------------
// Sync

fn syncPr(ctx: *Ctx, config: Config, entries: *std.ArrayList(PrState), pr: std.json.Value) !void {
    const object = pr.object;
    const number = object.get("number").?.integer;
    const title = object.get("title").?.string;
    const url = object.get("html_url").?.string;
    const sha = object.get("head").?.object.get("sha").?.string;

    const index = findPr(entries, number) orelse blk: {
        try entries.append(ctx.allocator, .{ .number = number });
        break :blk entries.items.len - 1;
    };
    const entry = &entries.items[index];

    const topic = try ctx.allocator.print("{s} / PR #{d} {s}", .{ config.repo, number, title });
    if (!mem.eql(u8, entry.topic, topic)) {
        entry.topic = topic;
        entry.status_message_id = null;
        entry.last_status = "";
    }

    if (entry.resolved) {
        try renameTopic(ctx, config, entry, entry.topic);
        entry.resolved = false;
    }

    const checks = try checkSummary(ctx, config, sha);
    const status = try ctx.allocator.print(
        "**PR #{d}** · open\nCI: {d} passed · {d} running · {d} failed\n{s}",
        .{ number, checks.passed, checks.running, checks.failed, url },
    );
    try ensureStatus(ctx, config, entry, status);

    const report = try latestReportUrl(ctx, config, number);
    if (report.len > 0 and !mem.eql(u8, report, entry.last_report_url)) {
        const short = sha[0..@min(sha.len, 7)];
        const text = try ctx.allocator.print("Dependency report for `{s}`: {s}", .{ short, report });
        _ = try send(ctx, config, entry, text);
        entry.last_report_url = try ctx.allocator.dupe(u8, report);
    }
}

fn ensureStatus(ctx: *Ctx, config: Config, entry: *PrState, status: []const u8) !void {
    if (mem.eql(u8, entry.last_status, status)) return;
    if (entry.status_message_id) |id| {
        var edited = true;
        const path = try ctx.allocator.print("messages/{d}", .{id});
        if (zulipCall(ctx.*, config, .PATCH, path, &.{
            .{ .name = "content", .value = status },
        })) |_| {} else |err| switch (err) {
            // The edit window expired; the replacement below becomes current.
            error.ZulipApiError, error.ZulipHttpStatus => edited = false,
            else => return err,
        }
        if (edited) {
            entry.last_status = try ctx.allocator.dupe(u8, status);
            return;
        }
    }
    const sent = try send(ctx, config, entry, status);
    entry.status_message_id = sent;
    entry.last_status = try ctx.allocator.dupe(u8, status);
}

fn renameTopic(ctx: *Ctx, config: Config, entry: *PrState, topic: []const u8) !void {
    const id = entry.status_message_id orelse return;
    const path = try ctx.allocator.print("messages/{d}", .{id});
    _ = try zulipCall(ctx.*, config, .PATCH, path, &.{
        .{ .name = "topic", .value = topic },
        .{ .name = "propagate_mode", .value = "change_all" },
    });
}

fn send(ctx: *Ctx, config: Config, entry: *PrState, content: []const u8) !i64 {
    const reply = try zulipCall(ctx.*, config, .POST, "messages", &.{
        .{ .name = "type", .value = "stream" },
        .{ .name = "to", .value = config.channel },
        .{ .name = "topic", .value = entry.topic },
        .{ .name = "content", .value = content },
    });
    const parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, reply.body, .{}) catch
        return error.ZulipInvalidJson;
    const id = parsed.value.object.get("id") orelse return error.ZulipInvalidJson;
    return id.integer;
}

fn settleClosed(ctx: *Ctx, config: Config, entry: *PrState, closed: []std.json.Value) !void {
    const index = findPrValue(closed, entry.number) orelse return;
    const pr = closed[index].object;
    const merged = if (pr.get("merged_at")) |value| value != .null else false;
    if (entry.resolved) return;
    if (entry.status_message_id == null) return;
    const resolved = try ctx.allocator.print("✔ {s}", .{entry.topic});
    try renameTopic(ctx, config, entry, resolved);
    entry.resolved = true;
    const note = try ctx.allocator.print("PR #{d} {s}. Topic resolved.", .{
        entry.number,
        if (merged) "merged" else "closed without merge",
    });
    _ = try zulipCall(ctx.*, config, .POST, "messages", &.{
        .{ .name = "type", .value = "stream" },
        .{ .name = "to", .value = config.channel },
        .{ .name = "topic", .value = resolved },
        .{ .name = "content", .value = note },
    });
}

fn findPrValue(values: []std.json.Value, number: i64) ?usize {
    for (values, 0..) |value, index| {
        const candidate = value.object.get("number") orelse continue;
        if (candidate.integer == number) return index;
    }
    return null;
}

// ---------------------------------------------------------------------------
// State

fn loadState(allocator: Allocator, io: std.Io, path: []const u8) !State {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    const parsed = std.json.parseFromSlice(State, allocator, bytes, .{ .ignore_unknown_fields = true }) catch
        return error.InvalidState;
    return parsed.value;
}

fn saveState(allocator: Allocator, io: std.Io, path: []const u8, state: State) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.json.Stringify.value(state, .{}, &out.writer);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.written() });
}

// ---------------------------------------------------------------------------
// Tests

test "percent-encodes every reserved byte" {
    const fields = [_]Field{.{ .name = "a b", .value = "ü&=" }};
    const encoded = try encodeForm(std.testing.allocator, &fields);
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualStrings("a+b=%C3%BC%26%3D", encoded);
}

test "extracts the latest report link from marked comments" {
    const body =
        \\[{"body":"no marker https://x"},
        \\ {"body":"<!-- zigdepends-preview --> [Open](https://a.example/report.html)"},
        \\ {"body":"<!-- zigdepends-preview --> [Open](https://b.example/report.html) more"}]
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    var latest: []const u8 = "";
    for (parsed.value.array.items) |comment| {
        const text = comment.object.get("body").?.string;
        const marker = mem.find(u8, text, report_marker) orelse continue;
        const rest = text[marker + report_marker.len ..];
        const open = mem.find(u8, rest, "](") orelse continue;
        const after = rest[open + 2 ..];
        const close = mem.findScalar(u8, after, ')') orelse continue;
        latest = after[0..close];
    }
    try std.testing.expectEqualStrings("https://b.example/report.html", latest);
}
