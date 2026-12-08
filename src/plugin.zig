//! Engine module registration for `gameplay-attributes`.
//!
//! `module()` registers `AttributeStore` as a resource and installs a despawn observer, so a
//! destroyed entity releases its base values and effects in the same frame. The store never keeps
//! entity storage pointers; it keeps only `EntityHandle.toU64` subject values.

const std = @import("std");
const engine = @import("engine");
const store_mod = @import("store.zig");

const AttributeStore = store_mod.AttributeStore;
const EffectDesc = store_mod.EffectDesc;
const EffectHandle = store_mod.EffectHandle;
const Event = store_mod.Event;

/// Module id declared in the engine module descriptor.
pub const module_id = "gameplay.attributes";
/// Event name posted by `flushEvents`. Payload: `encodeEvent` bytes.
pub const changed_event_name = "gameplay.attributes.changed";

/// Largest encoded event payload in bytes.
pub const max_payload_len: usize = 28;

/// Errors specific to module lifecycle and event delivery.
pub const PluginError = error{
    AlreadyRegistered,
    NotRegistered,
};

/// Fixed-size payload for one event. Use `bytes[0..len]` as the event payload.
pub const EncodedEvent = struct {
    bytes: [max_payload_len]u8 = @splat(0),
    len: usize = 0,
};

/// Encodes an event with a kind byte followed by little-endian fields. Floating-point values are
/// stored as IEEE-754 bit patterns, so they round-trip exactly.
pub fn encodeEvent(event: Event) EncodedEvent {
    var out = EncodedEvent{};
    switch (event) {
        .attribute_changed => |change| {
            out.bytes[0] = 1;
            writeU64(&out.bytes, 1, change.subject);
            writeU16(&out.bytes, 9, change.attribute);
            out.bytes[11] = if (change.old != null) 1 else 0;
            writeU64(&out.bytes, 12, @bitCast(change.old orelse 0));
            writeU64(&out.bytes, 20, @bitCast(change.new));
            out.len = 28;
        },
        .effect_added => |added| {
            out.bytes[0] = 2;
            writeU64(&out.bytes, 1, added.handle.sequence);
            writeU64(&out.bytes, 9, added.subject);
            writeU16(&out.bytes, 17, added.attribute);
            out.len = 19;
        },
        .effect_removed => |removed| {
            out.bytes[0] = 3;
            writeU64(&out.bytes, 1, removed.handle.sequence);
            writeU64(&out.bytes, 9, removed.subject);
            writeU16(&out.bytes, 17, removed.attribute);
            out.bytes[19] = @intFromEnum(removed.reason);
            out.len = 20;
        },
    }
    return out;
}

/// Decodes a payload produced by `encodeEvent`. Returns null for malformed input.
pub fn decodeEvent(bytes: []const u8) ?Event {
    if (bytes.len == 0) return null;
    switch (bytes[0]) {
        1 => {
            if (bytes.len != 28) return null;
            return .{ .attribute_changed = .{
                .subject = readU64(bytes, 1),
                .attribute = readU16(bytes, 9),
                .old = if (bytes[11] == 1) @as(f64, @bitCast(readU64(bytes, 12))) else null,
                .new = @bitCast(readU64(bytes, 20)),
            } };
        },
        2 => {
            if (bytes.len != 19) return null;
            return .{ .effect_added = .{
                .handle = .{ .sequence = readU64(bytes, 1) },
                .subject = readU64(bytes, 9),
                .attribute = readU16(bytes, 17),
            } };
        },
        3 => {
            if (bytes.len != 20) return null;
            const reason: store_mod.RemoveReason = switch (bytes[19]) {
                0 => .cancelled,
                1 => .expired,
                else => return null,
            };
            return .{ .effect_removed = .{
                .handle = .{ .sequence = readU64(bytes, 1) },
                .subject = readU64(bytes, 9),
                .attribute = readU16(bytes, 17),
                .reason = reason,
            } };
        },
        else => return null,
    }
}

/// Posts every pending store event as `gameplay.attributes.changed`, in production order, then
/// clears the store's queue. Call this at one documented boundary per frame. If posting fails
/// partway, already posted events stay posted and the queue is kept, so the caller decides how to
/// recover. Returns the number of events posted.
pub fn flushEvents(app: *engine.App) !usize {
    const store = app.resources.get(AttributeStore) orelse return PluginError.NotRegistered;
    const pending = store.pendingEvents();
    for (pending) |event| {
        const encoded = encodeEvent(event);
        try app.events.post(.{
            .name = changed_event_name,
            .payload = encoded.bytes[0..encoded.len],
            .entity_handle = subjectOf(event),
        });
    }
    const posted = pending.len;
    store.clearEvents();
    return posted;
}

/// Applies a modifier to a live entity. The descriptor's `subject` is replaced with the entity.
/// A dead entity fails with `InvalidSubject` before anything changes.
pub fn applyEffectTo(app: *engine.App, target: engine.EntityHandle, desc: EffectDesc) !EffectHandle {
    if (!app.world.isAlive(target)) return store_mod.AttributeError.InvalidSubject;
    const store = app.resources.get(AttributeStore) orelse return PluginError.NotRegistered;
    var checked = desc;
    checked.subject = target.toU64();
    return store.applyEffect(checked, null);
}

/// Sets a base value on a live entity. A dead entity fails with `InvalidSubject`.
pub fn setBaseOf(app: *engine.App, target: engine.EntityHandle, attribute: store_mod.AttributeId, value: f64) !void {
    if (!app.world.isAlive(target)) return store_mod.AttributeError.InvalidSubject;
    const store = app.resources.get(AttributeStore) orelse return PluginError.NotRegistered;
    try store.setBase(target.toU64(), attribute, value, null);
}

fn subjectOf(event: Event) u64 {
    return switch (event) {
        .attribute_changed => |change| change.subject,
        .effect_added => |added| added.subject,
        .effect_removed => |removed| removed.subject,
    };
}

fn onDespawn(user_data: ?*anyopaque, entity: engine.EntityHandle) void {
    const store: *AttributeStore = @ptrCast(@alignCast(user_data.?));
    store.releaseSubject(entity.toU64());
}

fn buildModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    if (app.resources.contains(AttributeStore)) return PluginError.AlreadyRegistered;

    var store = AttributeStore.init(app.allocator);
    app.resources.insert(AttributeStore, store) catch |err| {
        store.deinit();
        return err;
    };
    errdefer _ = app.resources.remove(AttributeStore);

    const stored = app.resources.get(AttributeStore).?;
    stored.observer_id = try app.world.addDespawnObserver(onDespawn, stored);
}

fn stopModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    const stored = app.resources.get(AttributeStore) orelse return;
    // Remove the observer before the resource, so it can never run against freed storage.
    if (stored.observer_id) |id| {
        _ = app.world.removeDespawnObserver(id);
        stored.observer_id = null;
    }
    _ = app.resources.remove(AttributeStore);
}

/// Returns the `engine.Module` descriptor for `gameplay-attributes`.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = module_id,
            .version = "0.1.0",
            .provides_capabilities = &.{"gameplay.attributes/1"},
        },
        .build = buildModule,
        .rollback = stopModule,
        .stop = stopModule,
    };
}

fn writeU64(bytes: *[max_payload_len]u8, offset: usize, value: u64) void {
    std.mem.writeInt(u64, bytes[offset..][0..8], value, .little);
}

fn writeU16(bytes: *[max_payload_len]u8, offset: usize, value: u16) void {
    std.mem.writeInt(u16, bytes[offset..][0..2], value, .little);
}

fn readU64(bytes: []const u8, offset: usize) u64 {
    return std.mem.readInt(u64, bytes[offset..][0..8], .little);
}

fn readU16(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}
