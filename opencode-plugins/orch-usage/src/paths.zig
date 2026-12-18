//! Where orch-usage reads and writes: OpenCode's database and its own history.
//! Owner: data-layer agent.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// `$XDG_DATA_HOME/opencode/opencode.db` (default `~/.local/share`).
pub fn opencodeDb(arena: Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    _ = arena;
    _ = env;
    return error.Unimplemented;
}

/// `$XDG_STATE_HOME/orch-usage/history.sqlite` (default `~/.local/state`).
pub fn historyDb(arena: Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    _ = arena;
    _ = env;
    return error.Unimplemented;
}
