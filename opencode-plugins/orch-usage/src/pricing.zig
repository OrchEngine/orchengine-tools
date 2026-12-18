//! Real-API prices for messages, from the embedded models.dev snapshot plus
//! local overrides. Owner: data-layer agent.
const types = @import("types.zig");

/// What the message would have cost at the provider's public API price, or
/// null when the model has no known price.
pub fn apiCostUsd(provider_id: []const u8, model_id: []const u8, tokens: types.Tokens) ?f64 {
    _ = provider_id;
    _ = model_id;
    _ = tokens;
    return null;
}

/// Free or Zen models that never draw on a subscription pool
/// (`provider_id == "opencode"` or a `-free` model suffix).
pub fn isFree(provider_id: []const u8, model_id: []const u8) bool {
    _ = provider_id;
    _ = model_id;
    return false;
}
