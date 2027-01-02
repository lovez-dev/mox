//! Public server entry points and request contracts.

const runtime = @import("server/runtime.zig");
const context_types = @import("context.zig");
const config_types = @import("server/config.zig");

pub const serve = runtime.serve;
pub const Config = config_types.Config;
pub const Backend = config_types.Backend;
pub const ServerControl = @import("server/control.zig").ServerControl;

pub const Context = context_types.Context;
pub const Handler = context_types.Handler;
pub const ErrorHandler = context_types.ErrorHandler;
pub const urlDecode = context_types.urlDecode;
