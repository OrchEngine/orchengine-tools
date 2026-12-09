//! PR status worker: polls GitHub and keeps one card per pull request in Zulip.
//!
//! The channel is a feed of work that needs a person, not a mirror of GitHub
//! activity. Each PR gets one topic and one card message that the worker edits
//! in place; CI results, bot reviews, pushes, and merges change the card
//! without writing a new message. A message is only sent when a human has to
//! act:
//!
//!   * a PR becomes ready for review (this posts its card), and
//!   * a human reviewer requests changes, or
//!   * a human is newly asked to review.
//!
//! Drafts have no card. Closed and merged PRs get a final card and a resolved
//! topic (`✔ ...`), again without a new message. When `--archive-channel`
//! is set, a resolved PR's whole topic is then moved to that channel, so
//! the main channel only ever lists PRs that still need a person; a PR
//! that reopens is moved back.
//!
//! State lives in a small JSON file so a restart does not repost, and every
//! cycle reloads it from disk. Old state files stay readable: unknown fields
//! are ignored and new fields fall back to their defaults.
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
    /// Channel resolved PR topics are moved to; empty disables archiving.
    archive_channel: []const u8 = "",
    state_path: []const u8,
    interval_s: u32 = 60,
    once: bool = false,
};

const PrState = struct {
    number: i64,
    topic: []const u8 = "",
    status_message_id: ?i64 = null,
    /// Last card content written, so a cycle only edits real changes.
    card: []const u8 = "",
    /// Last review state (`draft`, `waiting`, `changes_requested`, `approved`).
    review: []const u8 = "",
    /// Comma-separated human reviewers asked to review, as of the last cycle.
    requested: []const u8 = "",
    resolved: bool = false,
    /// Topic has been moved to the archive channel.
    archived: bool = false,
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

    while (true) {
        {
            // A fresh client per cycle: the GitHub and Zulip servers close idle
            // keep-alive connections between polls, and reusing one surfaces as
            // `error.HttpConnectionClosing` on the next request.
            var client: std.http.Client = .{ .allocator = init.gpa, .io = init.io };
            defer client.deinit();
            syncOnce(&client, config, init) catch |err| {
                std.log.err("sync failed: {t}", .{err});
            };
        }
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
        } else if (mem.eql(u8, arg, "--archive-channel")) {
            config.archive_channel = args.next() orelse return error.MissingFlagValue;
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
    try archiveResolved(&ctx, config, &entries);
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
    errdefer out.deinit(allocator);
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
    return latestReportFrom(parsed.value.array.items);
}

fn latestReportFrom(comments: []std.json.Value) []const u8 {
    var latest: []const u8 = "";
    for (comments) |comment| {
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

const ReviewState = enum {
    waiting,
    changes_requested,
    approved,

    fn label(self: ReviewState) []const u8 {
        return switch (self) {
            .waiting => "waiting",
            .changes_requested => "changes_requested",
            .approved => "approved",
        };
    }
};

const ReviewSummary = struct {
    state: ReviewState = .waiting,
    /// Human whose latest review produced `state`.
    actor: []const u8 = "",
};

const Review = struct {
    login: []const u8,
    state: []const u8,
    id: i64,
};

fn isBotUser(login: []const u8, kind: ?[]const u8) bool {
    if (kind) |value| {
        if (mem.eql(u8, value, "Bot")) return true;
    }
    return mem.endsWith(u8, login, "[bot]");
}

/// Latest review per human reviewer. Bots are ignored: their findings belong on
/// the card or on GitHub, never in the channel as a separate message.
fn humanReviews(allocator: Allocator, reviews: []std.json.Value) ![]Review {
    var out: std.ArrayList(Review) = .empty;
    for (reviews) |value| {
        const object = value.object;
        const user = object.get("user") orelse continue;
        const login_value = user.object.get("login") orelse continue;
        if (login_value != .string) continue;
        const login = login_value.string;
        const kind = if (user.object.get("type")) |t| (if (t == .string) t.string else null) else null;
        if (isBotUser(login, kind)) continue;
        const state_value = object.get("state") orelse continue;
        if (state_value != .string) continue;
        const state = state_value.string;
        if (!mem.eql(u8, state, "APPROVED") and
            !mem.eql(u8, state, "CHANGES_REQUESTED") and
            !mem.eql(u8, state, "COMMENTED") and
            !mem.eql(u8, state, "DISMISSED")) continue;
        const id = if (object.get("id")) |id_value| (if (id_value == .integer) id_value.integer else 0) else 0;
        var replaced = false;
        for (out.items) |*existing| {
            if (!mem.eql(u8, existing.login, login)) continue;
            if (id >= existing.id) existing.* = .{ .login = login, .state = state, .id = id };
            replaced = true;
            break;
        }
        if (!replaced) try out.append(allocator, .{ .login = login, .state = state, .id = id });
    }
    return out.toOwnedSlice(allocator);
}

fn reviewSummary(reviews: []Review) ReviewSummary {
    var summary = ReviewSummary{};
    var best_id: i64 = -1;
    for (reviews) |review| {
        if (mem.eql(u8, review.state, "CHANGES_REQUESTED")) {
            if (review.id > best_id) {
                best_id = review.id;
                summary = .{ .state = .changes_requested, .actor = review.login };
            }
            continue;
        }
        if (mem.eql(u8, review.state, "APPROVED") and summary.state != .changes_requested) {
            if (review.id > best_id) {
                best_id = review.id;
                summary = .{ .state = .approved, .actor = review.login };
            }
        }
    }
    return summary;
}

fn fetchReviews(ctx: *Ctx, config: Config, number: i64) ![]Review {
    const url = try ctx.allocator.print(
        "https://api.github.com/repos/{s}/{s}/pulls/{d}/reviews?per_page=100",
        .{ config.owner, config.repo, number },
    );
    const reply = try githubGet(ctx.*, config.github_token, url);
    const parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, reply.body, .{}) catch
        return error.GithubInvalidJson;
    return humanReviews(ctx.allocator, parsed.value.array.items);
}

/// Comma-separated logins of the humans currently asked to review.
fn requestedReviewers(allocator: Allocator, pr: std.json.Value) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const reviewers = pr.object.get("requested_reviewers") orelse return out.toOwnedSlice(allocator);
    for (reviewers.array.items) |reviewer| {
        const login = reviewer.object.get("login") orelse continue;
        if (login != .string) continue;
        const kind = if (reviewer.object.get("type")) |t| (if (t == .string) t.string else null) else null;
        if (isBotUser(login.string, kind)) continue;
        if (out.items.len > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, login.string);
    }
    return out.toOwnedSlice(allocator);
}

/// Logins in `current` that were not in `previous`, comma-separated.
fn newRequested(allocator: Allocator, current: []const u8, previous: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var it = mem.splitScalar(u8, current, ',');
    while (it.next()) |login| {
        if (login.len == 0) continue;
        if (containsLogin(previous, login)) continue;
        if (out.items.len > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, login);
    }
    return out.toOwnedSlice(allocator);
}

fn containsLogin(list: []const u8, login: []const u8) bool {
    var it = mem.splitScalar(u8, list, ',');
    while (it.next()) |candidate| {
        if (mem.eql(u8, candidate, login)) return true;
    }
    return false;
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
    var rename = false;
    if (!mem.eql(u8, entry.topic, topic)) {
        entry.topic = topic;
        rename = true;
    }

    if (entry.archived) {
        // The PR reopened after being archived: move its topic back to
        // the main channel before anything edits the card again.
        if (moveTopic(ctx, config, entry, config.channel, entry.topic)) |_| {
            entry.archived = false;
        } else |err| switch (err) {
            error.ZulipApiError, error.ZulipHttpStatus => std.log.warn("moving reopened PR #{d} back to #{s} failed ({t})", .{ number, config.channel, err }),
            else => return err,
        }
    }

    if (entry.resolved) {
        try renameTopic(ctx, config, entry, entry.topic);
        entry.resolved = false;
    }

    const requested = try requestedReviewers(ctx.allocator, pr);
    const draft = if (object.get("draft")) |value| (value == .bool and value.bool) else false;
    if (draft) {
        if (entry.status_message_id != null) {
            const card = try ctx.allocator.print("**[#{d} · {s}]({s})**\nDraft", .{ number, title, url });
            try ensureCard(ctx, config, entry, card, rename);
        }
        entry.review = "draft";
        entry.requested = try ctx.allocator.dupe(u8, requested);
        return;
    }

    const checks = try checkSummary(ctx, config, sha);
    const reviews = try fetchReviews(ctx, config, number);
    const summary = reviewSummary(reviews);
    const report = try latestReportUrl(ctx, config, number);

    const card = try buildCard(ctx.allocator, .{
        .number = number,
        .title = title,
        .url = url,
        .summary = summary,
        .checks = checks,
        .report = report,
    });

    const was_ready = entry.status_message_id != null and entry.review.len > 0;
    const previous_review = entry.review;

    try ensureCard(ctx, config, entry, card, rename);

    if (was_ready and summary.state == .changes_requested and
        !mem.eql(u8, previous_review, "changes_requested"))
    {
        const text = try ctx.allocator.print(
            "**@{s} requested changes** on [#{d}]({s}).",
            .{ summary.actor, number, url },
        );
        _ = try send(ctx, config, entry, text);
    }

    const added = try newRequested(ctx.allocator, requested, entry.requested);
    if (was_ready and added.len > 0) {
        const text = try ctx.allocator.print(
            "**Review requested from @{s}** on [#{d}]({s}).",
            .{ added, number, url },
        );
        _ = try send(ctx, config, entry, text);
    }

    entry.review = try ctx.allocator.dupe(u8, summary.state.label());
    entry.requested = try ctx.allocator.dupe(u8, requested);
}

const CardInput = struct {
    number: i64,
    title: []const u8,
    url: []const u8,
    summary: ReviewSummary,
    checks: CheckSummary,
    report: []const u8,
};

fn buildCard(allocator: Allocator, input: CardInput) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.print("**[#{d} · {s}]({s})**\n", .{ input.number, input.title, input.url });
    switch (input.summary.state) {
        .waiting => try out.writer.writeAll("Needs review"),
        .changes_requested => try out.writer.print("Changes requested by @{s}", .{input.summary.actor}),
        .approved => try out.writer.print("Approved by @{s}", .{input.summary.actor}),
    }
    try out.writer.writeAll(" · ");
    if (input.checks.running > 0) {
        try out.writer.print("CI running ({d} passed, {d} running)", .{ input.checks.passed, input.checks.running });
    } else if (input.checks.failed > 0) {
        try out.writer.print("CI failing ({d} failed, {d} passed)", .{ input.checks.failed, input.checks.passed });
    } else if (input.checks.passed > 0) {
        try out.writer.print("CI passing ({d} checks)", .{input.checks.passed});
    } else {
        try out.writer.writeAll("No CI yet");
    }
    if (input.report.len > 0) {
        try out.writer.print("\nDependency report: [open]({s})", .{input.report});
    }
    return out.toOwnedSlice();
}

fn ensureCard(ctx: *Ctx, config: Config, entry: *PrState, card: []const u8, rename: bool) !void {
    if (!rename and entry.status_message_id != null and mem.eql(u8, entry.card, card)) return;

    if (entry.status_message_id) |id| {
        var fields: [3]Field = undefined;
        var count: usize = 0;
        fields[count] = .{ .name = "content", .value = card };
        count += 1;
        if (rename) {
            fields[count] = .{ .name = "topic", .value = entry.topic };
            fields[count + 1] = .{ .name = "propagate_mode", .value = "change_all" };
            count += 2;
        }
        const path = try ctx.allocator.print("messages/{d}", .{id});
        if (zulipCall(ctx.*, config, .PATCH, path, fields[0..count])) |_| {
            entry.card = try ctx.allocator.dupe(u8, card);
            return;
        } else |err| switch (err) {
            // The edit window expired or the message is gone; the replacement
            // below becomes the current card.
            error.ZulipApiError, error.ZulipHttpStatus => {},
            else => return err,
        }
    }
    const sent = try send(ctx, config, entry, card);
    entry.status_message_id = sent;
    entry.card = try ctx.allocator.dupe(u8, card);
}

fn renameTopic(ctx: *Ctx, config: Config, entry: *PrState, topic: []const u8) !void {
    const id = entry.status_message_id orelse return;
    const path = try ctx.allocator.print("messages/{d}", .{id});
    // Topic moves expire too (a week on the default realm); a refused rename
    // must not stall the cycle or lose the rest of the state.
    _ = zulipCall(ctx.*, config, .PATCH, path, &.{
        .{ .name = "topic", .value = topic },
        .{ .name = "propagate_mode", .value = "change_all" },
    }) catch |err| switch (err) {
        error.ZulipApiError, error.ZulipHttpStatus => return,
        else => return err,
    };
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
    const final = if (merged) "Merged" else "Closed without merge";
    const card = try ctx.allocator.print("**[#{d}]({s})**\n{s}", .{
        entry.number,
        if (pr.get("html_url")) |value| value.string else "",
        final,
    });
    const resolved = try resolvedTopicName(ctx.allocator, entry.topic);
    try renameTopic(ctx, config, entry, resolved);
    editCard(ctx, config, entry, card) catch |err| switch (err) {
        // The final card is cosmetic; the resolved topic still says it merged.
        error.ZulipApiError, error.ZulipHttpStatus => {},
        else => return err,
    };
    entry.resolved = true;
    entry.review = "closed";
    // Best effort here; the archive sweep in syncOnce retries next cycle
    // while `archived` stays false.
    archiveResolvedTopic(ctx, config, entry) catch |err| switch (err) {
        error.ZulipApiError, error.ZulipHttpStatus => {},
        else => return err,
    };
}

fn resolvedTopicName(allocator: Allocator, topic: []const u8) ![]const u8 {
    if (mem.startsWith(u8, topic, "✔ ")) return allocator.dupe(u8, topic);
    return allocator.print("✔ {s}", .{topic});
}

/// Moves every resolved-but-not-yet-archived topic to the archive channel.
/// This also cleans up topics that were resolved before archiving existed.
fn archiveResolved(ctx: *Ctx, config: Config, entries: *std.ArrayList(PrState)) !void {
    if (config.archive_channel.len == 0) return;
    for (entries.items) |*entry| {
        if (!entry.resolved or entry.archived or entry.status_message_id == null) continue;
        archiveResolvedTopic(ctx, config, entry) catch |err| switch (err) {
            error.ZulipApiError, error.ZulipHttpStatus => std.log.warn("archiving PR #{d} topic failed ({t}); will retry", .{ entry.number, err }),
            else => return err,
        };
    }
}

fn archiveResolvedTopic(ctx: *Ctx, config: Config, entry: *PrState) !void {
    if (config.archive_channel.len == 0 or entry.archived) return;
    const resolved = try resolvedTopicName(ctx.allocator, entry.topic);
    try moveTopic(ctx, config, entry, config.archive_channel, resolved);
    entry.archived = true;
}

/// Moves the entry's whole topic to another channel by resolving the
/// channel name to its ID through the bot's own subscriptions.
fn moveTopic(ctx: *Ctx, config: Config, entry: *PrState, target_channel: []const u8, topic: []const u8) !void {
    const id = entry.status_message_id orelse return;
    const stream_id = try streamIdByName(ctx, config, target_channel);
    const path = try ctx.allocator.print("messages/{d}", .{id});
    const stream_field = try ctx.allocator.print("{d}", .{stream_id});
    _ = try zulipCall(ctx.*, config, .PATCH, path, &.{
        .{ .name = "stream_id", .value = stream_field },
        .{ .name = "topic", .value = topic },
        .{ .name = "propagate_mode", .value = "change_all" },
    });
}

fn streamIdByName(ctx: *Ctx, config: Config, name: []const u8) !i64 {
    const reply = try zulipCall(ctx.*, config, .GET, "users/me/subscriptions", &.{});
    const parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, reply.body, .{}) catch
        return error.ZulipInvalidJson;
    const subs = parsed.value.object.get("subscriptions") orelse return error.ZulipApiError;
    for (subs.array.items) |sub| {
        const sub_name = sub.object.get("name") orelse continue;
        const sub_id = sub.object.get("stream_id") orelse continue;
        if (sub_name == .string and sub_id == .integer and mem.eql(u8, sub_name.string, name)) {
            return sub_id.integer;
        }
    }
    return error.ZulipApiError;
}

fn editCard(ctx: *Ctx, config: Config, entry: *PrState, card: []const u8) !void {
    const id = entry.status_message_id orelse return;
    const path = try ctx.allocator.print("messages/{d}", .{id});
    _ = try zulipCall(ctx.*, config, .PATCH, path, &.{
        .{ .name = "content", .value = card },
    });
    entry.card = try ctx.allocator.dupe(u8, card);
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
    try std.testing.expectEqualStrings(
        "https://b.example/report.html",
        latestReportFrom(parsed.value.array.items),
    );
}

test "keeps the newest review per human and drops bots" {
    const body =
        \\[{"id":1,"state":"COMMENTED","user":{"login":"alice","type":"User"}},
        \\ {"id":2,"state":"CHANGES_REQUESTED","user":{"login":"alice","type":"User"}},
        \\ {"id":3,"state":"APPROVED","user":{"login":"bob","type":"User"}},
        \\ {"id":4,"state":"CHANGES_REQUESTED","user":{"login":"reviewer[bot]","type":"Bot"}},
        \\ {"id":5,"state":"CHANGES_REQUESTED","user":{"login":"ci","type":"Bot"}}]
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    const reviews = try humanReviews(std.testing.allocator, parsed.value.array.items);
    defer std.testing.allocator.free(reviews);

    try std.testing.expectEqual(@as(usize, 2), reviews.len);
    const summary = reviewSummary(reviews);
    try std.testing.expectEqual(ReviewState.changes_requested, summary.state);
    try std.testing.expectEqualStrings("alice", summary.actor);
}

test "an approval wins when no human still requests changes" {
    const body =
        \\[{"id":3,"state":"APPROVED","user":{"login":"bob","type":"User"}},
        \\ {"id":4,"state":"DISMISSED","user":{"login":"alice","type":"User"}}]
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    const reviews = try humanReviews(std.testing.allocator, parsed.value.array.items);
    defer std.testing.allocator.free(reviews);

    const summary = reviewSummary(reviews);
    try std.testing.expectEqual(ReviewState.approved, summary.state);
    try std.testing.expectEqualStrings("bob", summary.actor);
}

test "lists only newly requested human reviewers" {
    const added = try newRequested(std.testing.allocator, "alice,bob", "alice");
    defer std.testing.allocator.free(added);
    try std.testing.expectEqualStrings("bob", added);

    const none = try newRequested(std.testing.allocator, "alice", "alice");
    defer std.testing.allocator.free(none);
    try std.testing.expectEqualStrings("", none);
}

test "a card is one link line plus state and CI" {
    const card = try buildCard(std.testing.allocator, .{
        .number = 678,
        .title = "GitHub + Zulip integrations",
        .url = "https://github.com/OrchEngine/orchengine/pull/678",
        .summary = .{ .state = .changes_requested, .actor = "alice" },
        .checks = .{ .passed = 3, .failed = 2 },
        .report = "",
    });
    defer std.testing.allocator.free(card);
    try std.testing.expectEqualStrings(
        "**[#678 · GitHub + Zulip integrations](https://github.com/OrchEngine/orchengine/pull/678)**\n" ++
            "Changes requested by @alice · CI failing (2 failed, 3 passed)",
        card,
    );
}

test "an old state file still loads" {
    const old =
        \\{"prs":[{"number":7,"topic":"orchengine / PR #7 x","status_message_id":12,
        \\"last_status":"**PR #7** · open","last_report_url":"https://a.example","resolved":false}]}
    ;
    const parsed = try std.json.parseFromSlice(State, std.testing.allocator, old, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.value.prs.len);
    try std.testing.expectEqual(@as(i64, 12), parsed.value.prs[0].status_message_id.?);
    try std.testing.expectEqualStrings("", parsed.value.prs[0].card);
    try std.testing.expect(!parsed.value.prs[0].archived);
}

test "resolvedTopicName prefixes exactly once" {
    const plain = try resolvedTopicName(std.testing.allocator, "orchengine / PR #7 x");
    defer std.testing.allocator.free(plain);
    try std.testing.expectEqualStrings("✔ orchengine / PR #7 x", plain);

    const already = try resolvedTopicName(std.testing.allocator, plain);
    defer std.testing.allocator.free(already);
    try std.testing.expectEqualStrings("✔ orchengine / PR #7 x", already);
}
