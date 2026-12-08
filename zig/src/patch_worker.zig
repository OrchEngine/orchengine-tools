//! Patch · Update Intern: weekly VM update worker for orchengine-dev.
//!
//! Runs on the PC (systemd user timer), proposes/posts as the Patch bot in
//! the private `#infra-updates` Zulip stream:
//!   1. probes the VM over SSH (dedicated restricted key, forced gateway
//!      command: probe / check / upgrade / upgrade-log only),
//!   2. fetches Zulip release info from allowlisted sources only
//!      (download.zulip.com, zulip.readthedocs.io, blog.zulip.com),
//!   3. asks a headless OpenCode agent for a strict-JSON verdict
//!      (see `opencode.zig`); the agent never executes anything,
//!   4. hard gates in this process decide finally: a same-major point
//!      release with clean notes and an AUTO_UPGRADE verdict is upgraded
//!      via the VM's `zulip-upgrade-safe`; anything else posts an
//!      approval request to `#infra-updates` and stops.
//!
//! Configuration comes from the environment:
//!   ZULIP_SERVER, ZULIP_EMAIL, ZULIP_API_KEY
//! Optional overrides:
//!   PATCH_SSH_HOST (default ubuntu@100.101.196.6),
//!   PATCH_SSH_KEY (default ~/.config/patch-worker/id_ed25519),
//!   PATCH_STATE_DIR (default ~/.local/state/patch-worker)
//! Flags: --check-only (probe + latest, no post/no model/no upgrade),
//!        --test-model (probe + research + model verdict, no post/upgrade),
//!        --approve    (human-approved: run the upgrade now)

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const zulip = @import("zulip.zig");
const opencode = @import("opencode.zig");

const sums_url = "https://download.zulip.com/server/SHA256SUMS.txt";
const docs_url = "https://zulip.readthedocs.io/en/latest/overview/changelog.html";
const blog_index_url = "https://blog.zulip.com/";

const Config = struct {
    zulip: zulip.Config,
    ssh_host: []const u8,
    ssh_key: []const u8,
    state_dir: []const u8,
    check_only: bool = false,
    test_model: bool = false,
    approve: bool = false,
};

const Probe = struct {
    version: []const u8 = "",
    health: []const u8 = "",
    reboot: []const u8 = "",
    failed: []const u8 = "",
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
    std.Io.Dir.cwd().createDirPath(io, config.state_dir) catch {};

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    const zclient: zulip.Client = .{ .allocator = allocator, .http = &client, .config = config.zulip };

    const probe = try probeVm(allocator, io, config);
    const latest = try latestZulipVersion(allocator, &client);
    std.log.info("probe: version={s} health={s} reboot={s} failed={s}; latest={s}", .{ probe.version, probe.health, probe.reboot, probe.failed, latest });

    if (config.check_only) return;

    if (config.approve) {
        if (mem.eql(u8, probe.version, latest)) {
            std.log.info("approve: already at latest {s}", .{latest});
            return;
        }
        try post(zclient, try std.fmt.allocPrint(allocator, "Approved upgrade starting: Zulip {s} -> {s} on orchengine-dev.", .{ probe.version, latest }));
        try upgradeAndWait(allocator, io, config, &client, latest);
        try post(zclient, try std.fmt.allocPrint(allocator, "Upgrade complete: Zulip {s} -> {s} on orchengine-dev.", .{ probe.version, latest }));
        return;
    }

    if (mem.eql(u8, probe.version, latest) and !config.test_model) {
        try post(zclient, try std.fmt.allocPrint(allocator, "Weekly VM update check: Zulip {s} is latest. Health /login/={s}, reboot pending: {s}, failed units: {s}. OS security/Tailscale/PostgreSQL are on daily unattended-upgrades.", .{ probe.version, probe.health, probe.reboot, probe.failed }));
        return;
    }

    // Research from allowlisted sources, then advisory model verdict.
    const research_dir = try std.fmt.allocPrint(allocator, "{s}/research-{s}", .{ config.state_dir, latest });
    try std.Io.Dir.cwd().createDirPath(io, research_dir);
    try fetchResearch(allocator, io, &client, latest, research_dir);

    const decision_path = try std.fmt.allocPrint(allocator, "{s}/decision.json", .{config.state_dir});
    const assessment = opencode.assess(allocator, io, try decisionPrompt(allocator, config, probe.version, latest, research_dir, decision_path), decision_path, null) catch |err| blk: {
        std.log.warn("assessment unavailable ({t}); failing closed", .{err});
        break :blk opencode.Assessment{ .kind = .needs_approval, .reasons = &.{}, .model_used = "none" };
    };
    const reasons_text = if (assessment.reasons.len > 0)
        try mem.join(allocator, "; ", assessment.reasons)
    else
        "no reasons provided";
    std.log.info("verdict={t} model={s} reasons={s}", .{ assessment.kind, assessment.model_used, reasons_text });

    if (config.test_model) return;

    // Hard gates: model optimism never overrides these.
    const notes_path = try std.fmt.allocPrint(allocator, "{s}/release-notes.txt", .{research_dir});
    var notes = std.Io.Dir.cwd().readFileAlloc(io, notes_path, allocator, .limited(4 << 20)) catch "";
    if (notes.len == 0) {
        const changelog_path = try std.fmt.allocPrint(allocator, "{s}/changelog.txt", .{research_dir});
        notes = std.Io.Dir.cwd().readFileAlloc(io, changelog_path, allocator, .limited(4 << 20)) catch "";
    }
    const gate_reason: ?[]const u8 = blk: {
        if (assessment.kind != .auto_upgrade) break :blk "model verdict NEEDS_APPROVAL";
        if (!sameMajor(probe.version, latest)) break :blk "major version bump";
        if (notes.len == 0) break :blk "release notes not fetched";
        break :blk null;
    };

    if (gate_reason) |gate| {
        const pending_path = try std.fmt.allocPrint(allocator, "{s}/pending-approval.txt", .{config.state_dir});
        const pending = try std.fmt.allocPrint(allocator, "latest={s}\ngate={s}\nverdict={t}\n{s}\n", .{ latest, gate, assessment.kind, reasons_text });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = pending_path, .data = pending });
        try post(zclient, try std.fmt.allocPrint(allocator, "Approval needed: Zulip {s} available (installed {s}) on orchengine-dev — NOT auto-upgraded. Gate: {s}. Assessment ({s}): {s}. Approve with: patch-worker --approve", .{ latest, probe.version, gate, assessment.model_used, reasons_text }));
        return;
    }

    try post(zclient, try std.fmt.allocPrint(allocator, "Auto-upgrading Zulip {s} -> {s} on orchengine-dev (same-major point release, notes checked, verdict AUTO_UPGRADE by {s}).", .{ probe.version, latest, assessment.model_used }));
    upgradeAndWait(allocator, io, config, &client, latest) catch |err| {
        try post(zclient, try std.fmt.allocPrint(allocator, "Auto-upgrade FAILED/timeout targeting {s} on orchengine-dev ({t}). VM log: /root/zulip-upgrade-agent.log. Investigate before retry.", .{ latest, err }));
        return err;
    };
    try post(zclient, try std.fmt.allocPrint(allocator, "Upgrade complete: Zulip {s} -> {s} on orchengine-dev.", .{ probe.version, latest }));
}

fn parseConfig(allocator: Allocator, init: std.process.Init) !Config {
    const env = init.environ_map;
    const home = env.get("HOME") orelse return error.MissingHome;
    var config = Config{
        .zulip = try zulip.Config.fromEnv(env),
        .ssh_host = env.get("PATCH_SSH_HOST") orelse "ubuntu@100.101.196.6",
        .ssh_key = env.get("PATCH_SSH_KEY") orelse try std.fmt.allocPrint(allocator, "{s}/.config/patch-worker/id_ed25519", .{home}),
        .state_dir = env.get("PATCH_STATE_DIR") orelse try std.fmt.allocPrint(allocator, "{s}/.local/state/patch-worker", .{home}),
    };
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer args.deinit();
    _ = args.next();
    while (args.next()) |arg| {
        if (mem.eql(u8, arg, "--check-only")) {
            config.check_only = true;
        } else if (mem.eql(u8, arg, "--test-model")) {
            config.test_model = true;
        } else if (mem.eql(u8, arg, "--approve")) {
            config.approve = true;
        } else {
            return error.UnknownArgument;
        }
    }
    return config;
}

fn post(zclient: zulip.Client, content: []const u8) !void {
    const id = zclient.postMessage("infra-updates", "server-updates", content) catch |err| {
        std.log.err("zulip post failed: {t}", .{err});
        return err;
    };
    std.log.info("posted to #infra-updates msg={d}", .{id});
}

fn sameMajor(installed: []const u8, latest: []const u8) bool {
    return mem.eql(u8, mem.sliceTo(installed, '.'), mem.sliceTo(latest, '.'));
}

fn probeVm(allocator: Allocator, io: std.Io, config: Config) !Probe {
    const out = try sshCapture(allocator, io, config, "probe");
    var probe = Probe{};
    var lines = mem.tokenizeScalar(u8, out, '\n');
    while (lines.next()) |line| {
        const eq = mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = line[0..eq];
        const value = mem.trim(u8, line[eq + 1 ..], " \t\r");
        if (mem.eql(u8, key, "version")) probe.version = value;
        if (mem.eql(u8, key, "health")) probe.health = value;
        if (mem.eql(u8, key, "reboot")) probe.reboot = value;
        if (mem.eql(u8, key, "failed")) probe.failed = value;
    }
    if (probe.version.len == 0) return error.ProbeFailed;
    return probe;
}

fn sshCapture(allocator: Allocator, io: std.Io, config: Config, remote_command: []const u8) ![]u8 {
    const capture_path = try std.fmt.allocPrint(allocator, "{s}/.capture", .{config.state_dir});
    var file = try std.Io.Dir.cwd().createFile(io, capture_path, .{ .truncate = true });
    defer file.close(io);
    const argv = [_][]const u8{ "ssh", "-i", config.ssh_key, "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", "-o", "StrictHostKeyChecking=yes", config.ssh_host, remote_command };
    var child = try std.process.spawn(io, .{
        .argv = &argv,
        .stdin = .ignore,
        .stdout = .{ .file = file },
    });
    const term = try child.wait(io);
    if (!term.success()) return error.RemoteCommandFailed;
    return std.Io.Dir.cwd().readFileAlloc(io, capture_path, allocator, .limited(64 * 1024));
}

fn sshRun(io: std.Io, config: Config, remote_command: []const u8) !void {
    const argv = [_][]const u8{ "ssh", "-i", config.ssh_key, "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", "-o", "StrictHostKeyChecking=yes", config.ssh_host, remote_command };
    var child = try std.process.spawn(io, .{ .argv = &argv, .stdin = .ignore });
    const term = try child.wait(io);
    if (!term.success()) return error.RemoteCommandFailed;
}

fn upgradeAndWait(allocator: Allocator, io: std.Io, config: Config, client: *std.http.Client, target: []const u8) !void {
    _ = client;
    try sshRun(io, config, "upgrade");
    var tries: usize = 0;
    while (tries < 40) : (tries += 1) {
        try std.Io.sleep(io, std.Io.Duration.fromMilliseconds(30_000), .awake);
        const probe = probeVm(allocator, io, config) catch continue;
        std.log.info("poll: version={s} health={s}", .{ probe.version, probe.health });
        if (mem.eql(u8, probe.version, target) and mem.eql(u8, probe.health, "200")) return;
    }
    return error.UpgradeTimedOut;
}

fn httpGet(allocator: Allocator, client: *std.http.Client, url: []const u8) !zulip.Reply {
    var out: std.Io.Writer.Allocating = .init(allocator);
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        .extra_headers = &.{.{ .name = "User-Agent", .value = "patch-worker" }},
        .response_writer = &out.writer,
    });
    return .{ .status = @backingInt(result.status), .body = out.written() };
}

fn latestZulipVersion(allocator: Allocator, client: *std.http.Client) ![]const u8 {
    const reply = try httpGet(allocator, client, sums_url);
    if (reply.status != 200) return error.SumsHttpStatus;
    return versionFromSums(reply.body) orelse return error.SumsParseFailed;
}

fn versionFromSums(sums: []const u8) ?[]const u8 {
    var latest_hash: ?[]const u8 = null;
    var lines = mem.tokenizeScalar(u8, sums, '\n');
    while (lines.next()) |line| {
        var fields = mem.tokenizeScalar(u8, mem.trim(u8, line, " \t\r"), ' ');
        const hash = fields.next() orelse continue;
        const name = fields.next() orelse continue;
        if (mem.eql(u8, name, "zulip-server-latest.tar.gz")) latest_hash = hash;
    }
    const want = latest_hash orelse return null;
    var best: ?[]const u8 = null;
    var all = mem.tokenizeScalar(u8, sums, '\n');
    while (all.next()) |line| {
        var fields = mem.tokenizeScalar(u8, mem.trim(u8, line, " \t\r"), ' ');
        const hash = fields.next() orelse continue;
        const name = fields.next() orelse continue;
        if (!mem.eql(u8, hash, want) or mem.eql(u8, name, "zulip-server-latest.tar.gz")) continue;
        const prefix = "zulip-server-";
        if (!mem.startsWith(u8, name, prefix)) continue;
        const version = name[prefix.len .. name.len - ".tar.gz".len];
        if (best == null or std.mem.order(u8, best.?, version) == .lt) best = version;
    }
    return best;
}

fn fetchResearch(allocator: Allocator, io: std.Io, client: *std.http.Client, version: []const u8, dir: []const u8) !void {
    if (httpGet(allocator, client, sums_url)) |reply| {
        if (reply.status == 200) {
            try writeFile(allocator, io, dir, "SHA256SUMS.txt", reply.body);
        }
    } else |err| std.log.warn("research sums fetch failed: {t}", .{err});

    if (httpGet(allocator, client, docs_url)) |reply| {
        if (reply.status == 200) {
            const text = try stripHtml(allocator, reply.body);
            try writeFile(allocator, io, dir, "changelog.txt", windowAround(allocator, text, version));
        } else {
            std.log.warn("research docs fetch status={d}", .{reply.status});
        }
    } else |err| std.log.warn("research docs fetch failed: {t}", .{err});

    const slug = try mem.replaceOwned(u8, allocator, version, ".", "-");
    if (httpGet(allocator, client, blog_index_url)) |reply| {
        if (reply.status == 200) {
            if (blogReleaseUrl(allocator, reply.body, slug)) |url| {
                if (httpGet(allocator, client, url)) |page| {
                    if (page.status == 200) {
                        const text = try stripHtml(allocator, page.body);
                        try writeFile(allocator, io, dir, "release-notes.txt", text);
                        try writeFile(allocator, io, dir, "release-notes.url", url);
                    } else {
                        std.log.warn("research blog page status={d} url={s}", .{ page.status, url });
                    }
                } else |err| std.log.warn("research blog page fetch failed: {t}", .{err});
            } else {
                std.log.warn("research blog index has no link for version {s}", .{version});
            }
        }
    } else |err| std.log.warn("research blog index fetch failed: {t}", .{err});

    // Advisory keyword scan, saved for the model prompt context.
    const keywords = [_][]const u8{ "breaking change", "manual step", "action required", "incompatible", "you must", "required migration", "before upgrading", "after upgrading" };
    var hits: std.ArrayList(u8) = .empty;
    defer hits.deinit(allocator);
    for ([_][]const u8{ "changelog.txt", "release-notes.txt" }) |name| {
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, name });
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(4 << 20)) catch continue;
        var ls = mem.tokenizeScalar(u8, text, '\n');
        while (ls.next()) |line| {
            for (keywords) |kw| {
                if (containsIgnoreCase(line, kw)) {
                    try hits.appendSlice(allocator, line);
                    try hits.append(allocator, '\n');
                    break;
                }
            }
            if (hits.items.len > 64 * 1024) break;
        }
    }
    try writeFile(allocator, io, dir, "keyword-hits.txt", hits.items);
}

/// Finds the blog-index href mentioning `zulip-server-<slug>` and returns
/// its absolute URL. Hrefs are date-relative (`2026/12/08/zulip-server-13-4-…/`)
/// or absolute; both are handled.
fn blogReleaseUrl(allocator: Allocator, index_html: []const u8, slug: []const u8) ?[]const u8 {
    const needle = std.fmt.allocPrint(allocator, "zulip-server-{s}", .{slug}) catch return null;
    defer allocator.free(needle);
    const at = mem.indexOf(u8, index_html, needle) orelse return null;
    const window_start = if (at > 256) at - 256 else 0;
    const window = index_html[window_start..at];
    const quote_rel = mem.lastIndexOfScalar(u8, window, '"') orelse return null;
    const href_start = window_start + quote_rel + 1;
    const href_end = mem.indexOfScalarPos(u8, index_html, href_start, '"') orelse return null;
    const href = index_html[href_start..href_end];
    if (mem.startsWith(u8, href, "http")) return href;
    const base = mem.trimEnd(u8, blog_index_url, "/");
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, href }) catch null;
}

/// Extracts a window around the section headed for `version` in the
/// changelog text (falling back to the full text when not found).
fn windowAround(allocator: Allocator, text: []const u8, version: []const u8) []const u8 {
    const slug = mem.replaceOwned(u8, allocator, version, ".", "-") catch return text;
    defer allocator.free(slug);
    const needle_a = std.fmt.allocPrint(allocator, "Server {s}", .{version}) catch return text;
    defer allocator.free(needle_a);
    const needle_b = std.fmt.allocPrint(allocator, "zulip-server-{s}", .{slug}) catch return text;
    defer allocator.free(needle_b);
    for ([_][]const u8{ needle_a, needle_b }) |needle| {
        if (mem.indexOf(u8, text, needle)) |at| {
            const start = if (at > 2000) at - 2000 else 0;
            const end = @min(text.len, at + 30000);
            return text[start..end];
        }
    }
    return text;
}

fn writeFile(allocator: Allocator, io: std.Io, dir: []const u8, name: []const u8, data: []const u8) !void {
    const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, name });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var start: usize = 0;
    while (start + needle.len <= haystack.len) : (start += 1) {
        var i: usize = 0;
        while (i < needle.len and std.ascii.toLower(haystack[start + i]) == std.ascii.toLower(needle[i])) i += 1;
        if (i == needle.len) return true;
    }
    return false;
}

fn stripHtml(allocator: Allocator, html: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    var last_space = true;
    while (i < html.len) {
        const byte = html[i];
        if (byte == '<') {
            while (i < html.len and html[i] != '>') i += 1;
            if (i < html.len) i += 1;
            if (!last_space) {
                try out.append(allocator, ' ');
                last_space = true;
            }
            continue;
        }
        if (byte == ' ' or byte == '\n' or byte == '\t' or byte == '\r') {
            if (!last_space) try out.append(allocator, ' ');
            last_space = true;
        } else {
            try out.append(allocator, byte);
            last_space = false;
        }
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn decisionPrompt(allocator: Allocator, config: Config, installed: []const u8, latest: []const u8, research_dir: []const u8, decision_path: []const u8) ![]const u8 {
    _ = config;
    return std.fmt.allocPrint(allocator,
        \\You are the update-decision assessor for the VM orchengine-dev (Ubuntu 24.04, runs Zulip server). You are read-only: do NOT ssh anywhere, do NOT run upgrades, do NOT post messages, do NOT browse the web. The worker script already fetched everything from allowlisted sources and will execute based on your verdict.
        \\
        \\Installed Zulip version: {s}
        \\Latest Zulip version: {s}
        \\Research directory (read all files in it, especially changelog.txt, release-notes.txt, keyword-hits.txt): {s}
        \\
        \\Decide conservatively. AUTO_UPGRADE only if ALL hold: same major version as installed (point release, e.g. 13.3 -> 13.4), this version's notes show no breaking changes, no manual steps beyond the standard upgrade script, and no risky/irreversible migrations, and the research covers this version. Otherwise NEEDS_APPROVAL (new major, breaking changes, manual steps, risky migrations, missing/thin notes, or any uncertainty).
        \\
        \\Write strict JSON to {s} with exactly this shape:
        \\{{"verdict":"AUTO_UPGRADE","reasons":["..."]}}
        \\verdict must be AUTO_UPGRADE or NEEDS_APPROVAL. reasons: 3-8 short strings citing what the notes actually say. Write only that JSON file; do not invent facts not in the research files.
    , .{ installed, latest, research_dir, decision_path });
}

test "stripHtml removes tags and collapses whitespace" {
    const cleaned = try stripHtml(std.testing.allocator, "<p>Hi <b>there</b></p>\n  world");
    defer std.testing.allocator.free(cleaned);
    try std.testing.expectEqualStrings("Hi there world", mem.trim(u8, cleaned, " "));
}

test "versionFromSums picks the version sharing the latest hash" {
    const sums =
        "aaa111  zulip-server-latest.tar.gz\n" ++
        "aaa111  zulip-server-13.4.tar.gz\n" ++
        "bbb222  zulip-server-13.3.tar.gz\n";
    try std.testing.expectEqualStrings("13.4", versionFromSums(sums).?);
}

test "sameMajor" {
    try std.testing.expect(sameMajor("13.3", "13.4"));
    try std.testing.expect(!sameMajor("13.4", "14.0"));
}

test "blogReleaseUrl resolves relative date hrefs" {
    const html = "<a href=\"2026/12/08/zulip-server-13-4-security-release/\">x</a>";
    const url = blogReleaseUrl(std.testing.allocator, html, "13-4").?;
    defer std.testing.allocator.free(url);
    try std.testing.expectEqualStrings("https://blog.zulip.com/2026/12/08/zulip-server-13-4-security-release/", url);
}

test "windowAround slices around the version section" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try buf.appendNTimes(std.testing.allocator, 'x', 5000);
    try buf.appendSlice(std.testing.allocator, " Zulip Server 13.4 notes ");
    try buf.appendNTimes(std.testing.allocator, 'y', 5000);
    const slice = windowAround(std.testing.allocator, buf.items, "13.4");
    try std.testing.expect(mem.indexOf(u8, slice, "Server 13.4") != null);
    try std.testing.expect(slice.len < buf.items.len);
}
