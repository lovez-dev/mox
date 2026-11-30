//! WebSocket callback contracts grouped by feature.

const contracts = @import("websocket/types.zig");

pub const Opcode = contracts.WsOpcode;
/// Reassembled message data is valid only during the current callback.
pub const Message = contracts.WsMessage;
/// The connection handle is valid only during its callback and must not cross threads.
pub const Connection = contracts.WsConn;
pub const SendError = contracts.WsSendError;
pub const Handler = contracts.WsHandler;
pub const WorkHandler = contracts.WsWorkHandler;
