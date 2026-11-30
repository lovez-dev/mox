//! Server-sent event callback contracts grouped by feature.

const response = @import("response.zig");

/// Runtime-owned writer; sends enqueue copies and do not confirm peer delivery.
pub const Writer = response.SseWriter;
pub const Handler = response.SseHandler;
