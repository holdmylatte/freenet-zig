//! freenet-zig: write Freenet delegates, contracts and web apps in Zig.
//!
//! Most programs only need the names re-exported here; the submodules hold
//! the details. See README.md and docs/ for guides.

pub const delegate = @import("delegate.zig");
pub const contract = @import("contract.zig");
pub const host = @import("host.zig");
pub const types = @import("types.zig");
pub const webapp = @import("webapp.zig");
pub const testing = @import("testing.zig");
pub const bincode = @import("bincode.zig");
pub const abi = @import("abi.zig");
/// Native programs talking to a node (WebSocket API): get a state, send a delta.
pub const client = @import("client.zig");
/// App grants: a native program acting as a web app on the node (freenet 0.2.167 and later).
pub const grants = @import("grants.zig");
/// Reading a signed site back: its files and freenet-pack's embedded table (native programs).
pub const sitereader = @import("sitereader.zig");
/// A long-running native program's connections to its node by role (D, P, the S pool), with
/// followed copies kept by deltas (native programs).
pub const hub = @import("hub.zig");
/// A followed contract's copy, merged by the contract's own code (`hub.zig` drives it).
pub const follow = @import("follow.zig");

// ---- delegates ----
pub const exportDelegate = delegate.exportDelegate;
pub const Delegate = delegate.Delegate;
pub const Inbound = delegate.Inbound;
pub const Origin = delegate.Origin;
pub const UserResponse = delegate.UserResponse;
pub const UserInputRequest = delegate.UserInputRequest;
pub const ContractState = delegate.ContractState;
pub const ContractRequest = delegate.ContractRequest;

// ---- contracts ----
pub const exportContract = contract.exportContract;
pub const Contract = contract.Contract;
pub const ValidateResult = contract.ValidateResult;
pub const UpdateResult = contract.UpdateResult;
pub const Update = contract.Update;
pub const Updates = contract.Updates;
pub const RelatedContracts = contract.RelatedContracts;
pub const RelatedRequest = contract.RelatedRequest;

// ---- host functions ----
pub const random = host.random;
pub const log = host.log;
pub const time = host.time;

// ---- identifiers ----
pub const ContractInstanceId = types.ContractInstanceId;
pub const DelegateKey = types.DelegateKey;

/// The signed-site web-app contract `addWebApp` uses.
pub const WebContainer = @import("webcontainer.zig");

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("tests.zig");
}
