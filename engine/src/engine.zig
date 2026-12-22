//! The engine's code: the protocol and the core. The root of the `engine` module.

pub const api = @import("protocol/api.zig");
pub const core = @import("core/core.zig");
/// What holds of every state between two inputs, and of every state a client shows.
pub const invariants = core.invariants;

comptime {
    // A secret's value never enters the core: no input, state, event or effect can hold one
    // (`mvp-api`). Pointers are refused too, so nothing can point at one. The source check
    // refuses the core's code naming the types that carry one.
    for ([_]type{ core.Input, core.input.Body, core.State, api.Event, core.Effect, api.Reply, api.SealedRequest, api.Read, core.projection.Projection }) |T| {
        if (api.mayHold(T, api.SecretValue)) @compileError("a secret's value could enter the core through " ++ @typeName(T));
        if (api.mayHold(T, api.SecretAdd)) @compileError("a secret's value could enter the core through " ++ @typeName(T));
    }
}

test {
    _ = api;
    _ = core;
    _ = @import("core_test.zig");
}
