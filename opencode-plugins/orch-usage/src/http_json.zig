//! HTTP and JSON plumbing shared by the provider quota checks.
//!
//! `send` is the only place that touches the network: it performs one request
//! without following redirects (every request here carries a credential, and
//! Zig replays headers across redirects) and returns the status and a bounded
//! body. Everything else here is pure: JSON field access, text scrubbing and
//! the user-facing error words, so provider parsing stays testable on fixtures.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;

/// Largest reply body read. Quota replies are a few KiB; anything bigger is
/// not a quota reply and is refused instead of buffered.
pub const max_body_bytes = 256 * 1024;

pub const login_expired_text = "login expired — open OpenCode to refresh it";

pub const Request = struct {
    method: std.http.Method = .GET,
    url: []const u8,
    headers: []const std.http.Header = &.{},
    payload: ?[]const u8 = null,
};

pub const Reply = struct {
    status: u16,
    body: []const u8,

    pub fn ok(reply: Reply) bool {
        return reply.status >= 200 and reply.status < 300;
    }
};

pub const SendError = error{ Network, TooLarge, OutOfMemory };

/// One request on the shared `client` (its connection pool and CA bundle are
/// thread safe; `fetch` is documented as thread safe). `arena` owns the
/// returned body and must be confined to the calling task. A non-2xx status is
/// a normal `Reply`, not an error.
///
/// There is no per-request timeout here: `std.http.Client.fetch` takes none
/// (only the TCP connect has one internally). The deadline lives in
/// `providers.runAll`, which cancels stragglers.
pub fn send(arena: Allocator, client: *std.http.Client, request: Request) SendError!Reply {
    const buffer = try arena.alloc(u8, max_body_bytes);
    var body: Io.Writer = .fixed(buffer);
    const result = client.fetch(.{
        .location = .{ .url = request.url },
        .method = request.method,
        .payload = request.payload,
        .redirect_behavior = .not_allowed,
        .extra_headers = request.headers,
        .response_writer = &body,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A fixed writer reports a full buffer as WriteFailed.
        error.WriteFailed => return error.TooLarge,
        else => return error.Network,
    };
    return .{ .status = @backingInt(result.status), .body = body.buffered() };
}

/// Parse a reply body as JSON, or null when it is not JSON.
pub fn parseJson(arena: Allocator, body: []const u8) Allocator.Error!?std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

/// User-facing words for a failed request, never containing the reply body.
/// Only a 401 says "login expired": the credential's own expiry is checked
/// before any request, and a 403 on a token OpenCode just refreshed more likely
/// means the account has no access, so it keeps the status.
pub fn failureText(arena: Allocator, name: []const u8, status: u16) Allocator.Error![]const u8 {
    return switch (status) {
        401 => login_expired_text,
        403 => arena.print("{s} refused the quota request (403)", .{name}),
        429 => arena.print("{s} is rate limiting quota checks, try again later", .{name}),
        else => arena.print("{s} API error {d}", .{ name, status }),
    };
}

pub fn sendFailureText(err: SendError) []const u8 {
    return switch (err) {
        error.Network => "network error, could not reach the provider",
        error.TooLarge => "provider reply was too large",
        error.OutOfMemory => "out of memory",
    };
}

// ---------------------------------------------------------------------------
// JSON access. `std.json.Value` is dynamic; these helpers return null for
// anything that is not the expected shape, mirroring the TypeScript guards.
// ---------------------------------------------------------------------------

pub fn asObject(value: std.json.Value) ?std.json.ObjectMap {
    return switch (value) {
        .object => |object| object,
        else => null,
    };
}

pub fn get(value: std.json.Value, key: []const u8) ?std.json.Value {
    const object = asObject(value) orelse return null;
    return object.get(key);
}

/// A trimmed, non-empty string field.
pub fn str(value: std.json.Value, key: []const u8) ?[]const u8 {
    const field = get(value, key) orelse return null;
    return nonEmpty(field);
}

pub fn nonEmpty(value: std.json.Value) ?[]const u8 {
    const text = switch (value) {
        .string => |s| s,
        else => return null,
    };
    const trimmed = mem.trim(u8, text, " \t\r\n");
    return if (trimmed.len == 0) null else trimmed;
}

/// A finite number; JSON numbers of any representation count.
pub fn asNumber(value: std.json.Value) ?f64 {
    const number: f64 = switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return null,
        else => return null,
    };
    return if (std.math.isFinite(number)) number else null;
}

pub fn num(value: std.json.Value, key: []const u8) ?f64 {
    return asNumber(get(value, key) orelse return null);
}

/// A number, or a numeric string such as "35".
pub fn numOrNumericString(value: std.json.Value) ?f64 {
    if (asNumber(value)) |number| return number;
    const text = nonEmpty(value) orelse return null;
    const parsed = std.fmt.parseFloat(f64, text) catch return null;
    return if (std.math.isFinite(parsed)) parsed else null;
}

pub fn array(value: std.json.Value, key: []const u8) ?[]const std.json.Value {
    const field = get(value, key) orelse return null;
    return switch (field) {
        .array => |items| items.items,
        else => null,
    };
}

pub fn isNull(value: std.json.Value, key: []const u8) bool {
    const field = get(value, key) orelse return false;
    return field == .null;
}

/// JavaScript truthiness of a field, for guards such as `bucket.disabled`.
pub fn truthy(value: std.json.Value, key: []const u8) bool {
    const field = get(value, key) orelse return false;
    return switch (field) {
        .null => false,
        .bool => |b| b,
        .integer => |i| i != 0,
        .float => |f| f != 0 and !std.math.isNan(f),
        .number_string => true,
        .string => |s| s.len > 0,
        .array, .object => true,
    };
}

/// A string field of the credential value, looked up at the top level first and
/// then under `metadata`, the way OpenCode flattens a login (metadata fields on
/// top, kept under `metadata` too).
pub fn credentialStr(value: std.json.Value, key: []const u8) ?[]const u8 {
    if (str(value, key)) |text| return text;
    const metadata = get(value, "metadata") orelse return null;
    return str(metadata, key);
}

pub fn credentialNum(value: std.json.Value, key: []const u8) ?f64 {
    if (num(value, key)) |number| return number;
    const metadata = get(value, "metadata") orelse return null;
    return num(metadata, key);
}

pub const CredentialMethod = enum { oauth, key, other };

/// The login method of a credential value. OpenCode stores API keys as `key`;
/// the TypeScript reader maps them to `api`, so both spellings count.
pub fn credentialMethod(value: std.json.Value) CredentialMethod {
    const kind = str(value, "type") orelse return .other;
    if (mem.eql(u8, kind, "oauth")) return .oauth;
    if (mem.eql(u8, kind, "key") or mem.eql(u8, kind, "api")) return .key;
    return .other;
}

// ---------------------------------------------------------------------------
// Scrubbing
// ---------------------------------------------------------------------------

/// Make `text` safe to show: each secret replaced by `[redacted]`, control
/// characters dropped, whitespace collapsed, cut to `max_len` bytes (on a UTF-8
/// boundary). Secrets shorter than 6 bytes are not matched, to avoid mangling
/// ordinary words.
pub fn scrub(arena: Allocator, text: []const u8, secrets: []const []const u8, max_len: usize) Allocator.Error![]const u8 {
    var current: []const u8 = text;
    for (secrets) |secret| {
        if (secret.len < 6) continue;
        if (mem.find(u8, current, secret) == null) continue;
        current = try mem.replaceOwned(u8, arena, current, secret, "[redacted]");
    }

    var out: std.ArrayList(u8) = .empty;
    var pending_space = false;
    var view = (std.unicode.Utf8View.init(current) catch return "unreadable text").iterator();
    while (view.nextCodepointSlice()) |slice| {
        const first = slice[0];
        const is_space = first == ' ' or first == '\t' or first == '\n' or first == '\r';
        if (is_space) {
            pending_space = out.items.len > 0;
            continue;
        }
        if (first < 0x20 or first == 0x7f) continue;
        const needed = slice.len + @intFromBool(pending_space);
        if (out.items.len + needed > max_len) break;
        if (pending_space) try out.append(arena, ' ');
        pending_space = false;
        try out.appendSlice(arena, slice);
    }
    return out.toOwnedSlice(arena);
}

test "scrub redacts secrets, controls and long text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const secrets = [_][]const u8{ "sk-secret-token", "ab" };
    const scrubbed = try scrub(arena, "bad\x1b[0m  token sk-secret-token\nand ab here", &secrets, 100);
    try std.testing.expectEqualStrings("bad[0m token [redacted] and ab here", scrubbed);

    const cut = try scrub(arena, "héllo wörld", &.{}, 5);
    try std.testing.expectEqualStrings("héll", cut);
}

test "json helpers tolerate wrong shapes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const value = (try parseJson(arena,
        \\{"a":" x ","b":3,"c":"4","d":null,"metadata":{"e":"inner"},"f":[1],"type":"key"}
    )).?;
    try std.testing.expectEqualStrings("x", str(value, "a").?);
    try std.testing.expect(str(value, "b") == null);
    try std.testing.expectEqual(@as(f64, 3), num(value, "b").?);
    try std.testing.expect(num(value, "c") == null);
    try std.testing.expectEqual(@as(f64, 4), numOrNumericString(get(value, "c").?).?);
    try std.testing.expect(isNull(value, "d"));
    try std.testing.expectEqualStrings("inner", credentialStr(value, "e").?);
    try std.testing.expectEqual(@as(usize, 1), array(value, "f").?.len);
    try std.testing.expectEqual(CredentialMethod.key, credentialMethod(value));
    try std.testing.expect(truthy(value, "a"));
    try std.testing.expect(!truthy(value, "d"));
    try std.testing.expect((try parseJson(arena, "not json")) == null);
}

test "failure text never carries a body" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings(login_expired_text, try failureText(arena, "OpenAI", 401));
    try std.testing.expectEqualStrings("OpenAI refused the quota request (403)", try failureText(arena, "OpenAI", 403));
    try std.testing.expectEqualStrings("OpenAI API error 500", try failureText(arena, "OpenAI", 500));
}
