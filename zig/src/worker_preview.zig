//! Pure parsers for the PR worker's dependency-preview lookup: no I/O, no
//! allocation, fail closed (null) on malformed or ambiguous input.
//! `deploymentUrl` returns a slice borrowing from the caller's log.
//! Integration: `worker.zig` imports this; `unit_tests.zig` registers it.

const std = @import("std");
const mem = std.mem;

const job_name = "Dependency preview";
const changes_job_name = "Changed files";
const step_name = "Summarize preview deployment";
const marker = "Dependency preview deployed: ";
const tail = ".orchengine-zigdepends.pages.dev/report.html";
const group_run = "##[group]Run url=\"";
const group_end = "##[endgroup]";

/// Highest run id in the official `workflow_runs` payload whose root
/// `head_sha` equals `head_sha`, event is `pull_request`, and whose
/// `pull_requests` contains `number`; nested PR head SHA ignored (may mutate).
pub fn runId(value: std.json.Value, number: i64, head_sha: []const u8) ?i64 {
    if (number <= 0 or head_sha.len == 0 or value != .object) return null;
    const runs = arrayField(jsonField(value, "workflow_runs")) orelse return null;
    var best: ?i64 = null;
    for (runs) |run| {
        const event = stringField(run, "event") orelse continue;
        if (!mem.eql(u8, event, "pull_request")) continue;
        const run_sha = stringField(run, "head_sha") orelse continue;
        if (!mem.eql(u8, run_sha, head_sha)) continue;
        const prs = arrayField(jsonField(run, "pull_requests")) orelse continue;
        var associated = false;
        for (prs) |pr| {
            if (integerField(pr, "number")) |n| {
                if (n == number) associated = true;
            }
        }
        const id = integerField(run, "id") orelse continue;
        if (associated and id > 0 and (best == null or id > best.?)) best = id;
    }
    return best;
}

/// Latest eligible preview-carrying job. Each layout's job name is
/// selected and gated separately (standalone `Dependency preview`, or
/// the `Changed files` gating job carrying the preview steps since
/// Dec 14), so a rerun of one job cannot mask the other's deployment.
/// Highest eligible id wins; a cross-name tie fails closed.
pub fn jobId(value: std.json.Value) ?i64 {
    if (value != .object) return null;
    const jobs = arrayField(jsonField(value, "jobs")) orelse return null;
    const standalone = latestEligibleJob(jobs, job_name);
    const changes = latestEligibleJob(jobs, changes_job_name);
    if (standalone) |a| {
        if (changes) |b| {
            if (a == b) return null;
            return @max(a, b);
        }
        return a;
    }
    return changes;
}

fn latestEligibleJob(jobs: []const std.json.Value, name: []const u8) ?i64 {
    var best: ?i64 = null;
    var best_job: std.json.Value = .null;
    var tied = false;
    for (jobs) |job| {
        const actual = stringField(job, "name") orelse continue;
        if (!mem.eql(u8, actual, name)) continue;
        const id = integerField(job, "id") orelse continue;
        if (id <= 0) continue;
        if (best == null or id > best.?) {
            best = id;
            best_job = job;
            tied = false;
        } else if (id == best.?) tied = true;
    }
    if (tied) return null;
    const id = best orelse return null;
    if (!isCompletedSuccess(best_job)) return null;
    return if (summarizeSucceeded(best_job)) id else null;
}

/// Extracts the deployment URL from a raw job log: a timestamped
/// `##[group]Run url="<validated url>"` header, ignored script lines,
/// `##[endgroup]`, then a timestamped `Dependency preview deployed:
/// <same url>` line. Last matching sequence wins; spoofs never fail it.
pub fn deploymentUrl(log: []const u8) ?[]const u8 {
    var expected: ?[]const u8 = null;
    var found: ?[]const u8 = null;
    var in_group = false;
    var lines = mem.splitScalar(u8, log, '\n');
    while (lines.next()) |raw| {
        const line = if (mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw;
        const after_ts = contentAfterTimestamp(clean(line)) orelse continue;
        const content = clean(after_ts);
        if (in_group) {
            if (mem.startsWith(u8, content, group_end)) in_group = false;
            continue;
        }
        if (mem.startsWith(u8, content, group_run) and content.len > group_run.len and mem.endsWith(u8, content, "\"")) {
            const candidate = content[group_run.len .. content.len - 1];
            expected = if (isDeploymentUrl(candidate)) candidate else null;
            in_group = true;
            continue;
        }
        const want = expected orelse continue;
        if (!mem.startsWith(u8, content, marker)) continue;
        const emitted = content[marker.len..];
        expected = null; // first marker after endgroup consumes candidate
        if (mem.eql(u8, emitted, want)) found = emitted;
    }
    return found;
}

fn jsonField(value: std.json.Value, name: []const u8) std.json.Value {
    return if (value == .object) value.object.get(name) orelse .null else .null;
}

fn arrayField(value: std.json.Value) ?[]std.json.Value {
    return if (value == .array) value.array.items else null;
}

fn stringField(value: std.json.Value, name: []const u8) ?[]const u8 {
    const field = jsonField(value, name);
    return if (field == .string) field.string else null;
}

fn integerField(value: std.json.Value, name: []const u8) ?i64 {
    const field = jsonField(value, name);
    return if (field == .integer) field.integer else null;
}

fn isCompletedSuccess(job: std.json.Value) bool {
    const status = stringField(job, "status") orelse return false;
    const conclusion = stringField(job, "conclusion") orelse return false;
    return mem.eql(u8, status, "completed") and mem.eql(u8, conclusion, "success");
}

fn summarizeSucceeded(job: std.json.Value) bool {
    const steps = arrayField(jsonField(job, "steps")) orelse return false;
    var found = false;
    for (steps) |step| {
        const name = stringField(step, "name") orelse continue;
        if (!mem.eql(u8, name, step_name)) continue;
        found = true;
        if (!isCompletedSuccess(step)) return false;
    }
    return found;
}

/// Strips enclosing CSI SGR sequences from a line view (still borrows).
fn clean(input: []const u8) []const u8 {
    var v = input;
    while (v.len >= 3 and v[0] == 0x1b and v[1] == '[') {
        var i: usize = 2;
        while (i < v.len and !(v[i] >= 0x40 and v[i] <= 0x7e)) i += 1;
        if (i >= v.len) break;
        v = v[i + 1 ..];
    }
    if (mem.findScalarLast(u8, v, 0x1b)) |at| {
        const s = v[at..];
        if (s.len >= 3 and s[1] == '[' and s[s.len - 1] == 'm') v = v[0..at];
    }
    return v;
}

/// Content after a `<token> ` prefix whose token is timestamp-shaped
/// (digit year, `T` separator, `Z` suffix; no calendar validation).
fn contentAfterTimestamp(line: []const u8) ?[]const u8 {
    const space = mem.findScalar(u8, line, ' ') orelse return null;
    const token = line[0..space];
    if (token.len < 20) return null;
    const shaped = token[0] >= '0' and token[0] <= '9' and token[4] == '-' and
        token[7] == '-' and token[10] == 'T' and token[13] == ':' and
        token[16] == ':' and token[token.len - 1] == 'Z';
    return if (shaped) line[space + 1 ..] else null;
}

/// `https://<8 lowercase hex><tail>` exactly: unique deployment label
/// (never a moving alias), project host, and `/report.html`, nothing else.
fn isDeploymentUrl(value: []const u8) bool {
    const scheme = "https://";
    if (!mem.startsWith(u8, value, scheme)) return false;
    const rest = value[scheme.len..];
    const dot = mem.findScalar(u8, rest, '.') orelse return false;
    const label = rest[0..dot];
    if (label.len != 8) return false;
    for (label) |b| {
        if (!((b >= '0' and b <= '9') or (b >= 'a' and b <= 'f'))) return false;
    }
    return mem.eql(u8, rest[dot..], tail);
}

const sha = "0123456789abcdef0123456789abcdef01234567";

test "runId picks the highest root-SHA pull_request run for the PR" {
    const body =
        \\{"workflow_runs":[
        \\{"id":300,"event":"pull_request","head_sha":"0123456789abcdef0123456789abcdef01234567","pull_requests":[{"number":132}]},
        \\{"id":999,"event":"pull_request","head_sha":"89abcdef0123456789abcdef0123456789abcdef","pull_requests":[{"number":132}]},
        \\{"id":305,"event":"pull_request","head_sha":"0123456789abcdef0123456789abcdef01234567","pull_requests":[{"number":132,"head":{"sha":"89abcdef0123456789abcdef0123456789abcdef"}}]},
        \\{"id":1000,"event":"pull_request","head_sha":"0123456789abcdef0123456789abcdef01234567","pull_requests":[{"number":999}]},
        \\{"id":1001,"event":"push","head_sha":"0123456789abcdef0123456789abcdef01234567","pull_requests":[{"number":132}]}]}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    // 999 fails the root SHA and 1000/1001 fail PR number/event; 305 wins
    // over 300 even though its nested PR head SHA differs (ignored).
    try std.testing.expectEqual(@as(?i64, 305), runId(parsed.value, 132, sha));
    try std.testing.expectEqual(@as(?i64, null), runId(parsed.value, 133, sha));
    try std.testing.expectEqual(@as(?i64, null), runId(parsed.value, 0, sha));
    const zero = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"workflow_runs":[{"id":0,"event":"pull_request","head_sha":"0123456789abcdef0123456789abcdef01234567","pull_requests":[{"number":132}]}]}
    , .{});
    defer zero.deinit();
    try std.testing.expectEqual(@as(?i64, null), runId(zero.value, 132, sha));
    const bad = [_][]const u8{ "null", "{}", "[{\"id\":305}]", "{\"workflow_runs\":{}}" };
    for (bad) |text| {
        const p = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, text, .{});
        defer p.deinit();
        try std.testing.expectEqual(@as(?i64, null), runId(p.value, 132, sha));
    }
}

test "jobId returns the latest deployed preview job only" {
    const body =
        \\{"jobs":[
        \\{"id":950,"name":"Dependency preview","status":"completed","conclusion":"success","steps":[{"name":"Summarize preview deployment","status":"completed","conclusion":"success"}]},
        \\{"id":800,"name":"Dependency preview","status":"completed","conclusion":"success","steps":[{"name":"Summarize preview deployment","status":"completed","conclusion":"success"}]},
        \\{"id":960,"name":"Tooling","status":"completed","conclusion":"success","steps":[]}]}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(?i64, 950), jobId(parsed.value));

    const bad = [_][]const u8{
        "{\"jobs\":[{\"id\":800,\"name\":\"Dependency preview\",\"status\":\"completed\",\"conclusion\":\"success\",\"steps\":[{\"name\":\"Summarize preview deployment\",\"status\":\"completed\",\"conclusion\":\"success\"}]},{\"id\":950,\"name\":\"Dependency preview\",\"status\":\"completed\",\"conclusion\":\"failure\",\"steps\":[]}]}",
        "{\"jobs\":[{\"id\":950,\"name\":\"Dependency preview\",\"status\":\"completed\",\"conclusion\":\"skipped\",\"steps\":[{\"name\":\"Summarize preview deployment\",\"status\":\"completed\",\"conclusion\":\"skipped\"}]}]}",
        "{\"jobs\":[{\"id\":950,\"name\":\"Dependency preview\",\"status\":\"completed\",\"conclusion\":\"success\",\"steps\":[{\"name\":\"Summarize preview deployment\",\"status\":\"completed\",\"conclusion\":\"skipped\"}]}]}",
        "{\"jobs\":[{\"id\":950,\"name\":\"Dependency preview\",\"status\":\"completed\",\"conclusion\":\"success\",\"steps\":[{\"name\":\"Deploy the preview\",\"status\":\"completed\",\"conclusion\":\"success\"}]}]}",
        \\{"jobs":[{"id":0,"name":"Dependency preview","status":"completed","conclusion":"success","steps":[{"name":"Summarize preview deployment","status":"completed","conclusion":"success"}]}]}
        ,
        "{}",
    };
    for (bad) |text| {
        const p = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, text, .{});
        defer p.deinit();
        try std.testing.expectEqual(@as(?i64, null), jobId(p.value));
    }
}

test "jobId accepts the Changed files job that now carries the preview" {
    const body =
        \\{"jobs":[
        \\{"id":975,"name":"Changed files","status":"completed","conclusion":"success","steps":[{"name":"Classify the diff","status":"completed","conclusion":"success"},{"name":"Deploy the preview","status":"completed","conclusion":"success"},{"name":"Summarize preview deployment","status":"completed","conclusion":"success"}]}]}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(?i64, 975), jobId(parsed.value));

    // Per-name selection: a rerun Changed files job with no summarize
    // step must not mask an eligible standalone job (and vice versa);
    // highest eligible id wins, cross-name tie fails closed.
    const mixed = [_]struct { body: []const u8, want: ?i64 }{
        .{ .body = "{\"jobs\":[{\"id\":950,\"name\":\"Changed files\",\"status\":\"completed\",\"conclusion\":\"success\",\"steps\":[{\"name\":\"Classify the diff\",\"status\":\"completed\",\"conclusion\":\"success\"}]},{\"id\":800,\"name\":\"Dependency preview\",\"status\":\"completed\",\"conclusion\":\"success\",\"steps\":[{\"name\":\"Summarize preview deployment\",\"status\":\"completed\",\"conclusion\":\"success\"}]}]}", .want = 800 },
        .{ .body = "{\"jobs\":[{\"id\":950,\"name\":\"Changed files\",\"status\":\"completed\",\"conclusion\":\"success\",\"steps\":[{\"name\":\"Summarize preview deployment\",\"status\":\"completed\",\"conclusion\":\"success\"}]},{\"id\":800,\"name\":\"Dependency preview\",\"status\":\"completed\",\"conclusion\":\"success\",\"steps\":[{\"name\":\"Summarize preview deployment\",\"status\":\"completed\",\"conclusion\":\"success\"}]}]}", .want = 950 },
        .{ .body = "{\"jobs\":[{\"id\":800,\"name\":\"Changed files\",\"status\":\"completed\",\"conclusion\":\"success\",\"steps\":[{\"name\":\"Summarize preview deployment\",\"status\":\"completed\",\"conclusion\":\"success\"}]},{\"id\":950,\"name\":\"Dependency preview\",\"status\":\"completed\",\"conclusion\":\"success\",\"steps\":[{\"name\":\"Summarize preview deployment\",\"status\":\"completed\",\"conclusion\":\"success\"}]}]}", .want = 950 },
        .{ .body = "{\"jobs\":[{\"id\":900,\"name\":\"Changed files\",\"status\":\"completed\",\"conclusion\":\"success\",\"steps\":[{\"name\":\"Summarize preview deployment\",\"status\":\"completed\",\"conclusion\":\"success\"}]},{\"id\":900,\"name\":\"Dependency preview\",\"status\":\"completed\",\"conclusion\":\"success\",\"steps\":[{\"name\":\"Summarize preview deployment\",\"status\":\"completed\",\"conclusion\":\"success\"}]}]}", .want = null },
        .{ .body = "{\"jobs\":[{\"id\":950,\"name\":\"Changed files\",\"status\":\"completed\",\"conclusion\":\"failure\",\"steps\":[{\"name\":\"Summarize preview deployment\",\"status\":\"completed\",\"conclusion\":\"success\"}]}]}", .want = null },
        .{ .body = "{\"jobs\":[{\"id\":950,\"name\":\"Changed files\",\"status\":\"completed\",\"conclusion\":\"success\",\"steps\":[{\"name\":\"Summarize preview deployment\",\"status\":\"completed\",\"conclusion\":\"success\"},{\"name\":\"Summarize preview deployment\",\"status\":\"completed\",\"conclusion\":\"skipped\"}]}]}", .want = null },
    };
    for (mixed) |case| {
        const m = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.body, .{});
        defer m.deinit();
        try std.testing.expectEqual(case.want, jobId(m.value));
    }

    // The gating job itself succeeds even when preview steps fail
    // (continue-on-error), so a skipped/absent summarize step yields null.
    const bad = [_][]const u8{
        "{\"jobs\":[{\"id\":975,\"name\":\"Changed files\",\"status\":\"completed\",\"conclusion\":\"success\",\"steps\":[{\"name\":\"Summarize preview deployment\",\"status\":\"completed\",\"conclusion\":\"skipped\"}]}]}",
        "{\"jobs\":[{\"id\":975,\"name\":\"Changed files\",\"status\":\"completed\",\"conclusion\":\"success\",\"steps\":[{\"name\":\"Deploy the preview\",\"status\":\"completed\",\"conclusion\":\"success\"}]}]}",
    };
    for (bad) |text| {
        const p = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, text, .{});
        defer p.deinit();
        try std.testing.expectEqual(@as(?i64, null), jobId(p.value));
    }
}

const url = "https://f48d014c.orchengine-zigdepends.pages.dev/report.html";
const other_url = "https://0123abcd.orchengine-zigdepends.pages.dev/report.html";
const header = "2026-12-11T14:00:49.0000000Z ##[group]Run url=\"" ++ url ++ "\"\n";
const endgroup = "2026-12-11T14:00:49.0000000Z ##[endgroup]\n";
const deployed_line = "2026-12-11T14:00:50.1502835Z Dependency preview deployed: " ++ url;

test "deploymentUrl binds the group URL to the emitted marker" {
    const log = header ++
        "2026-12-11T14:00:49.0000000Z echo \"Dependency preview deployed: ${url}\"\n" ++
        "2026-12-11T14:00:49.0000000Z echo \"Dependency preview deployed: ${url}\" >> \"$GITHUB_STEP_SUMMARY\"\n" ++
        "2026-12-11T14:00:49.0000000Z shell: /usr/bin/bash -e {0}\n" ++
        endgroup ++ deployed_line ++ "\n" ++
        "2026-12-11T14:00:51.0000000Z Post job cleanup.\n";
    const got = deploymentUrl(log) orelse return error.MissingUrl;
    try std.testing.expectEqualStrings(url, got);
    const at = mem.find(u8, log, deployed_line).?;
    try std.testing.expectEqual(@intFromPtr(log.ptr) + at + deployed_line.len - url.len, @intFromPtr(got.ptr));

    // Enclosing SGR around the group lines, fraction-free timestamp.
    const styled = "2026-12-11T14:00:49Z \x1b[36;1m##[group]Run url=\"" ++ url ++ "\"\x1b[0m\n" ++
        "2026-12-11T14:00:49Z \x1b[36;1m##[endgroup]\x1b[0m\n" ++
        "2026-12-11T14:00:50Z Dependency preview deployed: " ++ url ++ "\n";
    try std.testing.expectEqualStrings(url, deploymentUrl(styled) orelse return error.MissingUrl);

    // Earlier spoofed sequence loses; trailing bare header keeps result.
    const fake_header = "2026-12-11T14:00:10Z ##[group]Run url=\"" ++ other_url ++ "\"\n";
    const spoof = fake_header ++
        "2026-12-11T14:00:10Z ##[endgroup]\n" ++
        "2026-12-11T14:00:11Z Dependency preview deployed: " ++ other_url ++ "\n" ++
        header ++ endgroup ++ deployed_line ++ "\n" ++ fake_header;
    try std.testing.expectEqualStrings(url, deploymentUrl(spoof) orelse return error.MissingUrl);
}

test "deploymentUrl binds after preceding non-URL groups in a long log" {
    const log =
        "2026-12-15T00:56:10Z ##[group]Run set -euo pipefail\n" ++
        "2026-12-15T00:56:10Z echo \"Dependency preview deployed: https://f48d014c.orchengine-zigdepends.pages.dev/report.html\"\n" ++
        "2026-12-15T00:56:10Z ##[endgroup]\n" ++
        "2026-12-15T00:56:11Z ##[group]Run cloudflare/wrangler-action@v4\n" ++
        "2026-12-15T00:56:12Z Deploying...\n" ++
        "2026-12-15T00:56:12Z ##[endgroup]\n" ++
        header ++ endgroup ++ deployed_line ++ "\n" ++
        "2026-12-11T14:00:51Z Post job cleanup.\n";
    try std.testing.expectEqualStrings(url, deploymentUrl(log) orelse return error.MissingUrl);
}

test "deploymentUrl never panics on any truncated prefix" {
    const log = header ++
        "2026-12-11T14:00:49Z echo \"Dependency preview deployed: " ++ url ++ "\"\n" ++
        endgroup ++ deployed_line ++ "\n" ++
        "2026-12-11T14:00:51Z Post job cleanup.\n";
    const complete_at = mem.find(u8, log, deployed_line).? + deployed_line.len;
    for (0..log.len + 1) |i| {
        const got = deploymentUrl(log[0..i]);
        if (i < complete_at) {
            try std.testing.expectEqual(@as(?[]const u8, null), got);
        } else {
            try std.testing.expectEqualStrings(url, got orelse return error.MissingUrl);
        }
    }
}

test "deploymentUrl rejects unbound, mismatched, and hostile markers" {
    const other_header = "2026-12-11T14:00:49Z ##[group]Run url=\"" ++ other_url ++ "\"\n";
    const cases = [_][]const u8{
        deployed_line,
        header ++ endgroup,
        other_header ++ endgroup ++ deployed_line,
        header ++ endgroup ++ "Dependency preview deployed: " ++ url,
        header ++ endgroup ++ "2026-12-11T14:00:50Z Dependency preview deployed: " ++ other_url,
    };
    for (cases) |log| {
        try std.testing.expectEqual(@as(?[]const u8, null), deploymentUrl(log));
    }

    const bad_urls = [_][]const u8{
        "https://pr-132.orchengine-zigdepends.pages.dev/report.html",
        "https://orchengine-zigdepends.pages.dev/report.html",
        "https://f48d014c.other.pages.dev/report.html",
        "https://f48d014c.orchengine-zigdepends.pages.dev.evil.test/report.html",
        "https://F48D014C.orchengine-zigdepends.pages.dev/report.html",
        "https://abc123.orchengine-zigdepends.pages.dev/report.html",
        "https://f48d014c.orchengine-zigdepends.pages.dev/index.html",
        "https://f48d014c.orchengine-zigdepends.pages.dev/report.html?x=1",
    };
    const ts1 = "2026-12-11T14:00:49Z ";
    const ts2 = "2026-12-11T14:00:50Z ";
    for (bad_urls) |bad_url| {
        var buf: [512]u8 = undefined;
        const log = try mem.print(&buf, "{s}##[group]Run url=\"{s}\"\n{s}##[endgroup]\n{s}Dependency preview deployed: {s}\n", .{ ts1, bad_url, ts1, ts2, bad_url });
        try std.testing.expectEqual(@as(?[]const u8, null), deploymentUrl(log));
    }
}
