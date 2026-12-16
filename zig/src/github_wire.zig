//! Generate private GitHub wire types from the pinned GitHub REST OpenAPI
//! description. The caller supplies the already-downloaded upstream JSON and
//! the upstream commit SHA; generation is offline and all-or-nothing.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const extract = @import("github_wire_extract.zig");
const gen = @import("github_wire_gen.zig");

pub const Error = error{ OutOfMemory, InvalidJson, UnsupportedSchema, InvalidCommit };

pub fn generateFromUpstream(
    allocator: Allocator,
    upstream: []const u8,
    commit: []const u8,
    unsupported_path: *[]const u8,
) Error![]u8 {
    if (!validCommit(commit)) return error.InvalidCommit;
    var digest: [std.crypto.hash.sha2.Sha256.digest_length * 2]u8 = undefined;
    sha256Hex(upstream, &digest);
    const subset = try extract.extract(allocator, upstream, unsupported_path);
    defer allocator.free(subset);
    return gen.generate(allocator, subset, .{ .commit = commit, .description_sha256 = digest[0..] }, unsupported_path);
}

fn validCommit(commit: []const u8) bool {
    if (commit.len != 40) return false;
    for (commit) |byte| {
        if (!((byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f'))) return false;
    }
    return true;
}

fn sha256Hex(bytes: []const u8, out: *[64]u8) void {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const digits = "0123456789abcdef";
    for (digest, 0..) |byte, i| {
        out[i * 2] = digits[byte >> 4];
        out[i * 2 + 1] = digits[byte & 0x0f];
    }
}

test "generateFromUpstream rejects malformed commit pins" {
    var path: []const u8 = "";
    try std.testing.expectError(error.InvalidCommit, generateFromUpstream(std.testing.allocator, "{}", "main", &path));
    try std.testing.expectError(error.InvalidCommit, generateFromUpstream(std.testing.allocator, "{}", "b773c8cab42a20659b8aa3a5f26704a23e7bebb2\n", &path));
}
