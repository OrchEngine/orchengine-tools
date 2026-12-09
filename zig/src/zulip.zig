//! Minimal Zulip HTTP client shared by the tools workers.
//!
//! Extracted from `worker.zig` (pr-worker) so every worker talks to Zulip
//! the same way: basic auth with the bot's email/API key, form-encoded
//! requests, and a hard check that the JSON reply says `"result":"success"`
//! (Zulip returns HTTP 200 for some application errors). This module is the
//! seed of the OrchEngine Zulip SDK primitive: it needs no runtime and only
//! uses `std.http`.
//!
//! Configuration comes from the environment:
//!   ZULIP_SERVER (e.g. https://zulip.tail9bc211.ts.net),
//!   ZULIP_EMAIL, ZULIP_API_KEY

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;

pub const Config = struct {
    server: []const u8,
    email: []const u8,
    api_key: []const u8,

    pub fn fromEnv(env: anytype) !Config {
        return .{
            .server = env.get("ZULIP_SERVER") orelse return error.MissingZulipServer,
            .email = env.get("ZULIP_EMAIL") orelse return error.MissingZulipEmail,
            .api_key = env.get("ZULIP_API_KEY") orelse return error.MissingZulipApiKey,
        };
    }
};

pub const Client = struct {
    allocator: Allocator,
    http: *std.http.Client,
    config: Config,

    const Field = struct { name: []const u8, value: []const u8 };

    /// Sends a stream message and returns its Zulip message id.
    pub fn postMessage(self: Client, stream: []const u8, topic: []const u8, content: []const u8) !i64 {
        const reply = try self.call(.POST, "messages", &.{
            .{ .name = "type", .value = "stream" },
            .{ .name = "to", .value = stream },
            .{ .name = "topic", .value = topic },
            .{ .name = "content", .value = content },
        });
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, reply.body, .{}) catch
            return error.ZulipInvalidJson;
        defer parsed.deinit();
        const id = parsed.value.object.get("id") orelse return error.ZulipInvalidJson;
        return switch (id) {
            .integer => |v| v,
            else => error.ZulipInvalidJson,
        };
    }

    /// Edits the content of a message the bot can edit (its own card messages).
    pub fn editMessage(self: Client, message_id: i64, content: []const u8) !void {
        const path = try self.allocator.print("messages/{d}", .{message_id});
        _ = try self.call(.PATCH, path, &.{.{ .name = "content", .value = content }});
    }

    /// Posts through the Slack-compatible incoming-webhook endpoint.
    /// Webhook bots (bot_type 1) use this with their API key in the query
    /// string, exactly like the benchmark workflow does for Pickle.
    pub fn slackIncoming(self: Client, stream: []const u8, topic: []const u8, text: []const u8) !void {
        const query = try encodeForm(self.allocator, &.{
            .{ .name = "api_key", .value = self.config.api_key },
            .{ .name = "stream", .value = stream },
            .{ .name = "topic", .value = topic },
        });
        const base = mem.trimEnd(u8, self.config.server, "/");
        const url = try self.allocator.print("{s}/api/v1/external/slack_incoming?{s}", .{ base, query });
        var payload: std.Io.Writer.Allocating = .init(self.allocator);
        defer payload.deinit();
        try payload.writer.writeAll("{\"text\": ");
        try writeJsonString(&payload.writer, text);
        try payload.writer.writeByte('}');
        const reply = try self.request(.POST, url, &.{.{ .name = "Content-Type", .value = "application/json" }}, payload.written());
        if (reply.status != 200) return error.ZulipHttpStatus;
        // HTTP 200 alone is not success: the webhook endpoint answers
        // Zulip's `json_success` body (`{"result":"success","msg":"","ok":true}`,
        // with `result` present in every version and `ok` added in Zulip
        // 9.3), while a proxy or error page can return 200 with `{}`.
        // Callers checkpoint progress on this call returning, so require
        // the explicit success result.
        try validateSlackIncomingReply(self.allocator, reply.body);
    }

    /// Uploads plain text and returns the realm-relative Zulip attachment URI.
    pub fn uploadText(self: Client, content: []const u8) ![]u8 {
        const base = mem.trimEnd(u8, self.config.server, "/");
        if (base.len == 0) return error.MissingZulipServer;
        const url = try mem.concat(self.allocator, u8, &.{ base, "/api/v1/user_uploads" });
        const boundary = "orchengine-worker-crash-report";
        const body = try mem.concat(self.allocator, u8, &.{
            "--" ++ boundary ++ "\r\n",
            "Content-Disposition: form-data; name=\"file\"; filename=\"pr-worker-crash.txt\"\r\n",
            "Content-Type: text/plain; charset=utf-8\r\n\r\n",
            content,
            "\r\n--" ++ boundary ++ "--\r\n",
        });
        const reply = try self.request(.POST, url, &.{
            .{ .name = "Authorization", .value = try self.authorizationHeader() },
            .{ .name = "Content-Type", .value = "multipart/form-data; boundary=" ++ boundary },
        }, body);
        if (reply.status != 200) return error.ZulipHttpStatus;
        const Upload = struct { result: []const u8, uri: []const u8 };
        const parsed = std.json.parseFromSlice(Upload, self.allocator, reply.body, .{ .ignore_unknown_fields = true }) catch
            return error.ZulipInvalidJson;
        defer parsed.deinit();
        if (!mem.eql(u8, parsed.value.result, "success")) return error.ZulipApiError;
        const uri = parsed.value.uri;
        if (!mem.startsWith(u8, uri, "/user_uploads/") or mem.indexOfAny(u8, uri, "()<> \t\r\n") != null) {
            return error.ZulipInvalidJson;
        }
        return self.allocator.dupe(u8, uri);
    }

    pub const MessageSummary = struct {
        id: i64,
        sender_email: []const u8,
        content: []const u8,
    };

    /// Lists recent messages in one stream topic (newest first). Used by
    /// workers that maintain a single editable status message per topic:
    /// they find their own previous message here and edit it in place.
    pub fn streamTopicMessages(self: Client, stream: []const u8, topic: []const u8) ![]MessageSummary {
        const narrow = try std.fmt.allocPrint(self.allocator, "[{{\"operator\":\"channel\",\"operand\":\"{s}\"}},{{\"operator\":\"topic\",\"operand\":\"{s}\"}}]", .{ stream, topic });
        const query = try encodeForm(self.allocator, &.{
            .{ .name = "anchor", .value = "newest" },
            .{ .name = "num_before", .value = "20" },
            .{ .name = "num_after", .value = "0" },
            .{ .name = "narrow", .value = narrow },
        });
        const path = try self.allocator.print("messages?{s}", .{query});
        const reply = try self.get(path);
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, reply.body, .{}) catch
            return error.ZulipInvalidJson;
        defer parsed.deinit();
        const messages = parsed.value.object.get("messages") orelse return error.ZulipInvalidJson;
        var out: std.ArrayList(MessageSummary) = .empty;
        for (messages.array.items) |message| {
            const id = message.object.get("id") orelse continue;
            const sender = message.object.get("sender_email") orelse continue;
            const content = message.object.get("content") orelse continue;
            if (id != .integer or sender != .string or content != .string) continue;
            try out.append(self.allocator, .{
                .id = id.integer,
                .sender_email = try self.allocator.dupe(u8, sender.string),
                .content = try self.allocator.dupe(u8, content.string),
            });
        }
        return out.toOwnedSlice(self.allocator);
    }

    /// True when the configured credentials authenticate (GET /users/me).
    pub fn me(self: Client) !void {
        _ = try self.get("users/me");
    }

    fn authorizationHeader(self: Client) ![]u8 {
        const raw = try mem.concat(self.allocator, u8, &.{ self.config.email, ":", self.config.api_key });
        const encoded = try self.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(raw.len));
        return mem.concat(self.allocator, u8, &.{ "Basic ", std.base64.standard.Encoder.encode(encoded, raw) });
    }

    fn get(self: Client, path: []const u8) !Reply {
        const base = mem.trimEnd(u8, self.config.server, "/");
        if (base.len == 0) return error.MissingZulipServer;
        const url = try mem.concat(self.allocator, u8, &.{ base, "/api/v1/", path });
        const authorization = try self.authorizationHeader();
        const reply = try self.request(.GET, url, &.{
            .{ .name = "Authorization", .value = authorization },
        }, null);
        if (reply.status != 200) return error.ZulipHttpStatus;
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, reply.body, .{}) catch
            return error.ZulipInvalidJson;
        defer parsed.deinit();
        if (parsed.value != .object) return error.ZulipInvalidJson;
        const result = parsed.value.object.get("result") orelse return error.ZulipInvalidJson;
        if (result != .string or !mem.eql(u8, result.string, "success")) return error.ZulipApiError;
        return reply;
    }

    fn call(self: Client, method: std.http.Method, path: []const u8, fields: []const Field) !Reply {
        const base = mem.trimEnd(u8, self.config.server, "/");
        if (base.len == 0) return error.MissingZulipServer;
        const url = try mem.concat(self.allocator, u8, &.{ base, "/api/v1/", path });
        const authorization = try self.authorizationHeader();
        const body = try encodeForm(self.allocator, fields);
        const reply = try self.request(method, url, &.{
            .{ .name = "Authorization", .value = authorization },
            .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
        }, body);
        if (reply.status != 200) return error.ZulipHttpStatus;
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, reply.body, .{}) catch
            return error.ZulipInvalidJson;
        defer parsed.deinit();
        if (parsed.value != .object) return error.ZulipInvalidJson;
        const result = parsed.value.object.get("result") orelse return error.ZulipInvalidJson;
        if (result != .string or !mem.eql(u8, result.string, "success")) return error.ZulipApiError;
        return reply;
    }

    fn request(self: Client, method: std.http.Method, url: []const u8, headers: []const std.http.Header, payload: ?[]const u8) !Reply {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        const result = try self.http.fetch(.{
            .location = .{ .url = url },
            .method = method,
            // Every request here is authenticated (Basic Authorization
            // header, or the webhook api_key in the query string). Never
            // follow a redirect: Zig replays extra headers across it, so
            // the credential would be sent to the redirect target.
            .redirect_behavior = .not_allowed,
            .extra_headers = headers,
            .payload = payload,
            .response_writer = &out.writer,
        });
        return .{ .status = @backingInt(result.status), .body = out.written() };
    }
};

pub const Reply = struct {
    status: u16,
    body: []const u8,
};

/// Validates a Slack-incoming webhook reply: only a JSON object whose
/// `result` is exactly `"success"` counts as posted. `{}`, an error
/// result, a Slack-style `ok` without `result`, and non-JSON bodies
/// (e.g. a proxy error page served as 200) are all failures.
fn validateSlackIncomingReply(allocator: Allocator, body: []const u8) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch
        return error.ZulipInvalidJson;
    defer parsed.deinit();
    if (parsed.value != .object) return error.ZulipInvalidJson;
    const result = parsed.value.object.get("result") orelse return error.ZulipApiError;
    if (result != .string or !mem.eql(u8, result.string, "success")) return error.ZulipApiError;
}

/// Percent-encodes one form value. Keeps the unreserved characters of RFC 3986
/// and escapes everything else as `%XX`, with a space as `+`.
pub fn encodeForm(allocator: Allocator, fields: []const Client.Field) ![]const u8 {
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

fn writeJsonString(writer: *std.Io.Writer, value: []const u8) !void {
    try writer.writeByte('"');
    for (value) |byte| {
        if (byte == '"') {
            try writer.writeAll("\\\"");
        } else if (byte == '\\') {
            try writer.writeAll("\\\\");
        } else if (byte == '\n') {
            try writer.writeAll("\\n");
        } else if (byte == '\r') {
            // skip carriage returns
        } else if (byte < 0x20) {
            try writer.print("\\u{x:0>4}", .{byte});
        } else {
            try writer.writeByte(byte);
        }
    }
    try writer.writeByte('"');
}

test "validateSlackIncomingReply requires an explicit success result" {
    const alloc = std.testing.allocator;
    // Zulip's json_success shape (current and pre-`ok` versions).
    try validateSlackIncomingReply(alloc, "{\"result\":\"success\",\"msg\":\"\",\"ok\":true}");
    try validateSlackIncomingReply(alloc, "{\"result\":\"success\",\"msg\":\"\"}");
    // HTTP 200 with an empty object is not a posted message.
    try std.testing.expectError(error.ZulipApiError, validateSlackIncomingReply(alloc, "{}"));
    try std.testing.expectError(error.ZulipApiError, validateSlackIncomingReply(alloc, "{\"result\":\"error\",\"msg\":\"nope\"}"));
    try std.testing.expectError(error.ZulipApiError, validateSlackIncomingReply(alloc, "{\"ok\":true}"));
    try std.testing.expectError(error.ZulipInvalidJson, validateSlackIncomingReply(alloc, "not json"));
    try std.testing.expectError(error.ZulipInvalidJson, validateSlackIncomingReply(alloc, "[]"));
}

test "encodeForm keeps unreserved and escapes the rest" {
    const encoded = try encodeForm(std.testing.allocator, &.{
        .{ .name = "to", .value = "infra updates" },
        .{ .name = "topic", .value = "a/b:c" },
    });
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualStrings("to=infra+updates&topic=a%2Fb%3Ac", encoded);
}
