//! Headless attribute store: schema-registered attributes, base values, timed modifiers, and
//! deterministic evaluation.
//!
//! A subject is an opaque nonzero `u64` chosen by the game, normally an entity handle converted
//! with `EntityHandle.toU64`. Subjects are transient runtime identities; saves use stable keys
//! (see `serialization.zig`).
//!
//! Evaluation order for one attribute, fixed and documented:
//! 1. Start from the subject's base value.
//! 2. Apply every `add` modifier in insertion order.
//! 3. Apply every `multiply` modifier in insertion order.
//! 4. If any `override` modifier exists, its value replaces the result. The highest `priority`
//!    wins; ties go to the earlier insertion.
//! 5. Clamp to the attribute bounds.
//!
//! Intermediate values are clamped to `±max_magnitude`, so finite inputs never produce NaN or
//! infinity during evaluation.
//!
//! Mutations are batches. Every command is validated (including the optional veto) and all
//! capacity is reserved before the first change. A failed batch leaves the store unchanged.

const std = @import("std");

/// Maximum number of attribute definitions per store. Each subject uses one presence bit each.
pub const max_attributes: usize = 64;
/// Maximum number of live modifiers per store.
pub const max_effects: usize = 4096;
/// Maximum number of subjects with base values per store.
pub const max_subjects: usize = 4096;
/// Largest absolute base, add, or override value, and the intermediate clamp.
pub const max_magnitude: f64 = 1.0e9;
/// Largest allowed multiplier factor.
pub const max_multiplier: f64 = 1.0e3;
/// Maximum byte length of an attribute name.
pub const max_name_len: usize = 64;

/// Dense attribute index for one store. Serialize names, never this value.
pub const AttributeId = u16;

/// Opaque subject identity. `0` is reserved for "no subject".
pub const Subject = u64;

pub const AttributeError = error{
    UnknownAttribute,
    InvalidAttributeName,
    /// An attribute with this name already exists with different bounds.
    SchemaConflict,
    AttributeLimitExceeded,
    /// A value is NaN, infinite, outside `max_magnitude`, or an invalid multiplier.
    InvalidValue,
    /// A duration is NaN, zero, or negative. `+inf` is valid and means permanent.
    InvalidDuration,
    InvalidSubject,
    /// The subject has no base value for the attribute.
    AttributeNotSet,
    CapacityExceeded,
    /// The veto callback rejected a command.
    Vetoed,
    OutOfMemory,
};

/// Clamp bounds and default for one attribute. The default is informational for games that
/// initialize subjects; the store never invents a base value on its own.
pub const Bounds = struct {
    min: f64 = -max_magnitude,
    max: f64 = max_magnitude,
    default: f64 = 0,
};

/// Modifier kinds. See the module comment for evaluation order.
pub const Operation = enum { add, multiply, override };

/// How a new effect combines with an existing effect that has the same stack identity.
/// Stack identity is `(subject, attribute, source_key, stack_key)`.
pub const StackPolicy = enum {
    /// Always creates a new effect.
    independent,
    /// Keeps the existing effect and resets its remaining duration.
    refresh,
    /// Replaces the existing effect's operation, value, priority, and duration in place.
    replace,
};

/// Describes one modifier to apply. `operation` and `value` are required. The remaining fields
/// default to a permanent, independent, persistent effect with no source.
pub const EffectDesc = struct {
    subject: Subject,
    attribute: AttributeId,
    operation: Operation,
    value: f64,
    /// Seconds until expiry, or `+inf` for an effect that expires only when cancelled.
    duration_s: f64 = std.math.inf(f64),
    priority: i32 = 0,
    stacking: StackPolicy = .independent,
    /// Game-defined grouping key used by refresh and replace policies.
    stack_key: u32 = 0,
    /// Runtime source subject, or 0. It is cleared when that source is released.
    source: Subject = 0,
    /// Stable game-defined source identity, or 0. It survives saves; `source` does not.
    source_key: u64 = 0,
    /// Whether `serialization.save` writes this effect.
    persistent: bool = true,
};

/// Transient identity of one live effect. Handles are never reused, so a stale handle simply
/// fails to match and cancelling it is a no-op.
pub const EffectHandle = struct {
    sequence: u64,

    /// Returns false for the zero handle, which never names an effect.
    pub fn isValid(self: EffectHandle) bool {
        return self.sequence != 0;
    }
};

/// Why an effect left the store.
pub const RemoveReason = enum { cancelled, expired };

/// A command for `AttributeStore.applyBatch`.
pub const SetBase = struct {
    subject: Subject,
    attribute: AttributeId,
    value: f64,
};

pub const Command = union(enum) {
    set_base: SetBase,
    apply_effect: EffectDesc,
    cancel_effect: EffectHandle,
};

/// Optional inspection hook. `allow` runs after structural validation and before any mutation.
/// Returning false aborts the whole batch with `error.Vetoed`.
pub const Veto = struct {
    context: ?*anyopaque = null,
    allow: *const fn (context: ?*anyopaque, command: Command) bool,
};

/// Change notification, in the order the store performed the work.
pub const Event = union(enum) {
    /// Effective value changed. `old` is null when the subject had no base value before.
    attribute_changed: struct {
        subject: Subject,
        attribute: AttributeId,
        old: ?f64,
        new: f64,
    },
    effect_added: struct {
        handle: EffectHandle,
        subject: Subject,
        attribute: AttributeId,
    },
    effect_removed: struct {
        handle: EffectHandle,
        subject: Subject,
        attribute: AttributeId,
        reason: RemoveReason,
    },
};

/// Live modifier. Stored in insertion order, which defines evaluation order.
pub const Effect = struct {
    handle: EffectHandle,
    subject: Subject,
    attribute: AttributeId,
    operation: Operation,
    value: f64,
    /// Seconds left. Values `<= 0` mark an expiring effect during `tick`.
    remaining_s: f64,
    priority: i32,
    stacking: StackPolicy,
    stack_key: u32,
    source: Subject,
    source_key: u64,
    persistent: bool,
};

/// Base values for one subject. Presence is a bit per attribute.
pub const SubjectState = struct {
    present: u64 = 0,
    base: [max_attributes]f64 = @splat(0),
};

const Definition = struct {
    name: []u8,
    bounds: Bounds,
};

/// Owns attribute definitions, subject base values, modifiers, and pending events for one
/// simulation.
pub const AttributeStore = struct {
    allocator: std.mem.Allocator,
    definitions: std.ArrayList(Definition) = .empty,
    /// Keys borrow `Definition.name`.
    by_name: std.StringHashMapUnmanaged(AttributeId) = .empty,
    subjects: std.AutoHashMapUnmanaged(Subject, SubjectState) = .empty,
    effects: std.ArrayList(Effect) = .empty,
    events: std.ArrayList(Event) = .empty,
    next_sequence: u64 = 1,
    /// Despawn observer id owned by the engine plugin, if registered.
    observer_id: ?u64 = null,

    /// Creates an empty store.
    pub fn init(allocator: std.mem.Allocator) AttributeStore {
        return .{ .allocator = allocator };
    }

    /// Releases all storage. Subjects, handles, and events become invalid.
    pub fn deinit(self: *AttributeStore) void {
        for (self.definitions.items) |definition| self.allocator.free(definition.name);
        self.definitions.deinit(self.allocator);
        self.by_name.deinit(self.allocator);
        self.subjects.deinit(self.allocator);
        self.effects.deinit(self.allocator);
        self.events.deinit(self.allocator);
        self.* = undefined;
    }

    /// Registers an attribute. Re-registering the same name with identical bounds returns the
    /// existing id. Different bounds fail with `SchemaConflict` and change nothing.
    pub fn defineAttribute(self: *AttributeStore, name: []const u8, bounds: Bounds) AttributeError!AttributeId {
        if (!isValidName(name)) return error.InvalidAttributeName;
        try validateBounds(bounds);
        if (self.by_name.get(name)) |existing| {
            const current = self.definitions.items[existing].bounds;
            if (current.min != bounds.min or current.max != bounds.max or current.default != bounds.default) {
                return error.SchemaConflict;
            }
            return existing;
        }
        if (self.definitions.items.len >= max_attributes) return error.AttributeLimitExceeded;

        const id: AttributeId = @intCast(self.definitions.items.len);
        const owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned);
        try self.definitions.append(self.allocator, .{ .name = owned, .bounds = bounds });
        errdefer _ = self.definitions.pop();
        try self.by_name.put(self.allocator, owned, id);
        return id;
    }

    /// Returns the id registered for `name`.
    pub fn attributeId(self: *const AttributeStore, name: []const u8) AttributeError!AttributeId {
        return self.by_name.get(name) orelse error.UnknownAttribute;
    }

    /// Returns the registered name of `id`.
    pub fn nameOf(self: *const AttributeStore, id: AttributeId) []const u8 {
        return self.definitions.items[id].name;
    }

    /// Returns the bounds registered for `id`.
    pub fn boundsOf(self: *const AttributeStore, id: AttributeId) Bounds {
        return self.definitions.items[id].bounds;
    }

    /// Returns the number of registered attributes.
    pub fn attributeCount(self: *const AttributeStore) usize {
        return self.definitions.items.len;
    }

    /// Returns the subject's base value, or null if it was never set.
    pub fn baseValue(self: *const AttributeStore, subject: Subject, id: AttributeId) ?f64 {
        const state = self.subjects.getPtr(subject) orelse return null;
        if (!hasBit(state.present, id)) return null;
        return state.base[id];
    }

    /// Returns the evaluated value. Fails with `AttributeNotSet` when there is no base value,
    /// which is also how a missing or released subject appears.
    pub fn effectiveValue(self: *const AttributeStore, subject: Subject, id: AttributeId) AttributeError!f64 {
        if (id >= self.definitions.items.len) return error.UnknownAttribute;
        return self.evaluate(subject, id, false) orelse error.AttributeNotSet;
    }

    /// Returns the number of live effects, optionally for one subject and attribute.
    pub fn effectCount(self: *const AttributeStore, subject: Subject, id: ?AttributeId) usize {
        var total: usize = 0;
        for (self.effects.items) |effect| {
            if (effect.subject != subject) continue;
            if (id) |wanted| if (effect.attribute != wanted) continue;
            total += 1;
        }
        return total;
    }

    /// Returns the live effect with `handle`, or null if it expired, was cancelled, or is stale.
    pub fn findEffect(self: *const AttributeStore, handle: EffectHandle) ?*const Effect {
        for (self.effects.items) |*effect| {
            if (effect.handle.sequence == handle.sequence) return effect;
        }
        return null;
    }

    /// Sets one base value. Validation, veto, and capacity are handled by `applyBatch`.
    pub fn setBase(self: *AttributeStore, subject: Subject, id: AttributeId, value: f64, veto: ?Veto) AttributeError!void {
        _ = try self.execute(&.{.{ .set_base = .{ .subject = subject, .attribute = id, .value = value } }}, veto);
    }

    /// Applies one modifier and returns its handle. For refresh and replace policies, the handle
    /// of the existing effect is returned.
    pub fn applyEffect(self: *AttributeStore, desc: EffectDesc, veto: ?Veto) AttributeError!EffectHandle {
        const handle = try self.execute(&.{.{ .apply_effect = desc }}, veto);
        return handle.?;
    }

    /// Cancels one effect. Returns false when the handle is stale, which is not an error.
    pub fn cancelEffect(self: *AttributeStore, handle: EffectHandle, veto: ?Veto) AttributeError!bool {
        if (!handle.isValid()) return error.InvalidValue;
        const existed = self.findEffect(handle) != null;
        _ = try self.execute(&.{.{ .cancel_effect = handle }}, veto);
        return existed;
    }

    /// Applies commands in order, all or nothing. Validation and capacity reservation complete
    /// before the first mutation, so a failure cannot leave a partial batch behind.
    pub fn applyBatch(self: *AttributeStore, commands: []const Command, veto: ?Veto) AttributeError!void {
        _ = try self.execute(commands, veto);
    }

    /// Advances every timed effect by `dt_s` seconds and removes effects whose remaining time
    /// reaches zero. Expirations in one tick are removed together, in insertion order. Returns the
    /// number removed. Call this at one documented boundary, not from inside an evaluation.
    pub fn tick(self: *AttributeStore, dt_s: f64) AttributeError!usize {
        if (!std.math.isFinite(dt_s) or dt_s < 0) return error.InvalidDuration;
        try self.events.ensureUnusedCapacity(self.allocator, 2 * self.effects.items.len);

        for (self.effects.items) |*effect| {
            if (std.math.isInf(effect.remaining_s)) continue;
            effect.remaining_s -= dt_s;
        }

        var expired: usize = 0;
        for (self.effects.items) |effect| {
            if (!(effect.remaining_s <= 0)) continue;
            expired += 1;
            // Evaluate with the expiring effect present, then without it, so the event shows the
            // value change that the removal causes.
            const before = self.evaluate(effect.subject, effect.attribute, false);
            const after = self.evaluate(effect.subject, effect.attribute, true);
            self.events.appendAssumeCapacity(.{ .effect_removed = .{
                .handle = effect.handle,
                .subject = effect.subject,
                .attribute = effect.attribute,
                .reason = .expired,
            } });
            self.recordChangeWith(effect.subject, effect.attribute, before, after);
        }

        var write: usize = 0;
        for (self.effects.items) |effect| {
            if (effect.remaining_s <= 0) continue;
            self.effects.items[write] = effect;
            write += 1;
        }
        self.effects.shrinkRetainingCapacity(write);
        return expired;
    }

    /// Drops all state for a destroyed subject. Effects targeting it are removed, and effects it
    /// sourced keep their `source_key` but lose the runtime `source`. This cannot fail and emits
    /// no events, because the subject no longer exists.
    pub fn releaseSubject(self: *AttributeStore, subject: Subject) void {
        _ = self.subjects.remove(subject);
        var write: usize = 0;
        for (self.effects.items) |effect| {
            if (effect.subject == subject) continue;
            var kept = effect;
            if (kept.source == subject) kept.source = 0;
            self.effects.items[write] = kept;
            write += 1;
        }
        self.effects.shrinkRetainingCapacity(write);
    }

    /// Returns pending events in production order. The slice is valid until the next mutation.
    pub fn pendingEvents(self: *const AttributeStore) []const Event {
        return self.events.items;
    }

    /// Discards pending events after the caller has consumed them.
    pub fn clearEvents(self: *AttributeStore) void {
        self.events.clearRetainingCapacity();
    }

    /// Iterates subjects with base values, in unspecified hash order. Serialization sorts keys.
    pub fn subjectIterator(self: *const AttributeStore) std.AutoHashMapUnmanaged(Subject, SubjectState).Iterator {
        return self.subjects.iterator();
    }

    fn execute(self: *AttributeStore, commands: []const Command, veto: ?Veto) AttributeError!?EffectHandle {
        var new_subjects: usize = 0;
        var new_effects: usize = 0;
        for (commands) |command| {
            try self.validate(command);
            if (veto) |hook| {
                if (!hook.allow(hook.context, command)) return error.Vetoed;
            }
            switch (command) {
                .set_base => |set| if (!self.subjects.contains(set.subject)) {
                    new_subjects += 1;
                },
                .apply_effect => new_effects += 1,
                .cancel_effect => {},
            }
        }
        if (self.subjects.count() + new_subjects > max_subjects) return error.CapacityExceeded;
        if (self.effects.items.len + new_effects > max_effects) return error.CapacityExceeded;

        try self.subjects.ensureUnusedCapacity(self.allocator, @intCast(new_subjects));
        try self.effects.ensureUnusedCapacity(self.allocator, new_effects);
        try self.events.ensureUnusedCapacity(self.allocator, 2 * commands.len);

        // Commit point: nothing below allocates or fails.
        var last: ?EffectHandle = null;
        for (commands) |command| switch (command) {
            .set_base => |set| self.commitSetBase(set),
            .apply_effect => |desc| last = self.commitApplyEffect(desc),
            .cancel_effect => |handle| self.commitCancel(handle),
        };
        return last;
    }

    fn validate(self: *const AttributeStore, command: Command) AttributeError!void {
        switch (command) {
            .set_base => |set| {
                if (set.subject == 0) return error.InvalidSubject;
                if (set.attribute >= self.definitions.items.len) return error.UnknownAttribute;
                if (!isBounded(set.value)) return error.InvalidValue;
            },
            .apply_effect => |desc| {
                if (desc.subject == 0) return error.InvalidSubject;
                if (desc.attribute >= self.definitions.items.len) return error.UnknownAttribute;
                if (std.math.isNan(desc.duration_s) or desc.duration_s <= 0) return error.InvalidDuration;
                switch (desc.operation) {
                    .add, .override => if (!isBounded(desc.value)) return error.InvalidValue,
                    .multiply => if (!std.math.isFinite(desc.value) or desc.value < 0 or desc.value > max_multiplier) {
                        return error.InvalidValue;
                    },
                }
            },
            .cancel_effect => |handle| {
                if (!handle.isValid()) return error.InvalidValue;
            },
        }
    }

    fn commitSetBase(self: *AttributeStore, set: SetBase) void {
        const before = self.evaluate(set.subject, set.attribute, false);
        const gop = self.subjects.getOrPutAssumeCapacity(set.subject);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        gop.value_ptr.base[set.attribute] = set.value;
        gop.value_ptr.present |= bitFor(set.attribute);
        self.recordChange(set.subject, set.attribute, before);
    }

    fn commitApplyEffect(self: *AttributeStore, desc: EffectDesc) EffectHandle {
        if (desc.stacking != .independent) {
            if (self.findStacked(desc)) |index| {
                const before = self.evaluate(desc.subject, desc.attribute, false);
                const existing = &self.effects.items[index];
                existing.remaining_s = desc.duration_s;
                if (desc.stacking == .replace) {
                    existing.operation = desc.operation;
                    existing.value = desc.value;
                    existing.priority = desc.priority;
                    existing.persistent = desc.persistent;
                    existing.source = desc.source;
                }
                const handle = existing.handle;
                self.recordChange(desc.subject, desc.attribute, before);
                return handle;
            }
        }

        const before = self.evaluate(desc.subject, desc.attribute, false);
        const handle = EffectHandle{ .sequence = self.next_sequence };
        self.next_sequence += 1;
        self.effects.appendAssumeCapacity(.{
            .handle = handle,
            .subject = desc.subject,
            .attribute = desc.attribute,
            .operation = desc.operation,
            .value = desc.value,
            .remaining_s = desc.duration_s,
            .priority = desc.priority,
            .stacking = desc.stacking,
            .stack_key = desc.stack_key,
            .source = desc.source,
            .source_key = desc.source_key,
            .persistent = desc.persistent,
        });
        self.events.appendAssumeCapacity(.{ .effect_added = .{
            .handle = handle,
            .subject = desc.subject,
            .attribute = desc.attribute,
        } });
        self.recordChange(desc.subject, desc.attribute, before);
        return handle;
    }

    fn commitCancel(self: *AttributeStore, handle: EffectHandle) void {
        for (self.effects.items, 0..) |effect, index| {
            if (effect.handle.sequence != handle.sequence) continue;
            const before = self.evaluate(effect.subject, effect.attribute, false);
            _ = self.effects.orderedRemove(index);
            self.events.appendAssumeCapacity(.{ .effect_removed = .{
                .handle = effect.handle,
                .subject = effect.subject,
                .attribute = effect.attribute,
                .reason = .cancelled,
            } });
            self.recordChange(effect.subject, effect.attribute, before);
            return;
        }
    }

    fn findStacked(self: *const AttributeStore, desc: EffectDesc) ?usize {
        for (self.effects.items, 0..) |effect, index| {
            if (effect.subject != desc.subject or effect.attribute != desc.attribute) continue;
            if (effect.source_key != desc.source_key or effect.stack_key != desc.stack_key) continue;
            return index;
        }
        return null;
    }

    /// Evaluates the effective value. `skip_expired` ignores effects whose remaining time has
    /// reached zero, which is used only inside `tick`.
    fn evaluate(self: *const AttributeStore, subject: Subject, id: AttributeId, skip_expired: bool) ?f64 {
        const state = self.subjects.getPtr(subject) orelse return null;
        if (!hasBit(state.present, id)) return null;
        const bounds = self.definitions.items[id].bounds;

        var value = state.base[id];
        for (self.effects.items) |effect| {
            if (!applies(effect, subject, id, skip_expired)) continue;
            if (effect.operation == .add) value = clampMagnitude(value + effect.value);
        }
        for (self.effects.items) |effect| {
            if (!applies(effect, subject, id, skip_expired)) continue;
            if (effect.operation == .multiply) value = clampMagnitude(value * effect.value);
        }

        var winner: ?Effect = null;
        for (self.effects.items) |effect| {
            if (!applies(effect, subject, id, skip_expired)) continue;
            if (effect.operation != .override) continue;
            // Higher priority wins. Equal priority keeps the earlier entry, which is already held.
            if (winner == null or effect.priority > winner.?.priority) winner = effect;
        }
        if (winner) |override| value = override.value;

        return std.math.clamp(value, bounds.min, bounds.max);
    }

    fn recordChange(self: *AttributeStore, subject: Subject, id: AttributeId, before: ?f64) void {
        const after = self.evaluate(subject, id, false);
        self.recordChangeWith(subject, id, before, after);
    }

    fn recordChangeWith(self: *AttributeStore, subject: Subject, id: AttributeId, before: ?f64, after: ?f64) void {
        const new_value = after orelse return;
        if (before) |old| {
            if (old == new_value) return;
        }
        self.events.appendAssumeCapacity(.{ .attribute_changed = .{
            .subject = subject,
            .attribute = id,
            .old = before,
            .new = new_value,
        } });
    }
};

fn applies(effect: Effect, subject: Subject, id: AttributeId, skip_expired: bool) bool {
    if (effect.subject != subject or effect.attribute != id) return false;
    if (skip_expired and effect.remaining_s <= 0) return false;
    return true;
}

fn isBounded(value: f64) bool {
    return std.math.isFinite(value) and @abs(value) <= max_magnitude;
}

fn clampMagnitude(value: f64) f64 {
    return std.math.clamp(value, -max_magnitude, max_magnitude);
}

fn bitFor(id: AttributeId) u64 {
    const shift: u6 = @intCast(id);
    return @as(u64, 1) << shift;
}

fn hasBit(present: u64, id: AttributeId) bool {
    return (present & bitFor(id)) != 0;
}

fn validateBounds(bounds: Bounds) AttributeError!void {
    if (!isBounded(bounds.min) or !isBounded(bounds.max) or !isBounded(bounds.default)) return error.InvalidValue;
    if (bounds.min > bounds.max) return error.InvalidValue;
    if (bounds.default < bounds.min or bounds.default > bounds.max) return error.InvalidValue;
}

/// Attribute names are lowercase ASCII letters, digits, `_`, and single dots. The first byte
/// must be a letter.
pub fn isValidName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_len) return false;
    if (!(name[0] >= 'a' and name[0] <= 'z')) return false;
    var previous_dot = true;
    for (name) |byte| {
        if (byte == '.') {
            if (previous_dot) return false;
            previous_dot = true;
            continue;
        }
        const valid = (byte >= 'a' and byte <= 'z') or (byte >= '0' and byte <= '9') or byte == '_';
        if (!valid) return false;
        previous_dot = false;
    }
    return !previous_dot;
}
