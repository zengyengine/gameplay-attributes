//! Public facade for the `gameplay-attributes` package.
//!
//! Schema-registered attributes with base values, additive, multiplicative, and override
//! modifiers, timed effects with stacking policies, atomic command batches with a veto hook, and
//! save data keyed by stable names. The `store` and `serialization` modules are headless; `plugin`
//! adds the engine module, despawn cleanup, and event delivery.

/// Attribute schema, base values, modifiers, evaluation, and command batches.
pub const store = @import("store.zig");
/// Save format for base values and persistent effects.
pub const serialization = @import("serialization.zig");
/// Engine module, despawn cleanup, and event flushing.
pub const plugin = @import("plugin.zig");

pub const AttributeId = store.AttributeId;
pub const AttributeStore = store.AttributeStore;
pub const AttributeError = store.AttributeError;
pub const Bounds = store.Bounds;
pub const Subject = store.Subject;
pub const Operation = store.Operation;
pub const StackPolicy = store.StackPolicy;
pub const EffectDesc = store.EffectDesc;
pub const EffectHandle = store.EffectHandle;
pub const Command = store.Command;
pub const Veto = store.Veto;
pub const Event = store.Event;
pub const KeyMap = serialization.KeyMap;

/// Returns the `engine.Module` for registering `gameplay-attributes` with an `engine.App`.
pub const module = plugin.module;

test {
    _ = store;
    _ = serialization;
    _ = plugin;
}
