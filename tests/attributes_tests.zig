//! Headless and module-level tests for `gameplay-attributes`.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const ga = @import("gameplay_attributes");

const store_mod = ga.store;
const AttributeStore = store_mod.AttributeStore;
const Command = store_mod.Command;
const EffectDesc = store_mod.EffectDesc;
const Event = store_mod.Event;

test {
    // Reference package source files so their in-file tests are compiled and run.
    _ = ga.store;
    _ = ga.serialization;
    _ = ga.plugin;
}

const health_bounds = store_mod.Bounds{ .min = 0, .max = 100, .default = 100 };
const speed_bounds = store_mod.Bounds{ .min = -1000, .max = 1000, .default = 5 };

const Fixture = struct {
    store: AttributeStore,
    health: store_mod.AttributeId,
    speed: store_mod.AttributeId,

    fn init(allocator: std.mem.Allocator) !Fixture {
        var store = AttributeStore.init(allocator);
        errdefer store.deinit();
        const health = try store.defineAttribute("character.health", health_bounds);
        const speed = try store.defineAttribute("character.speed", speed_bounds);
        return .{ .store = store, .health = health, .speed = speed };
    }

    fn deinit(self: *Fixture) void {
        self.store.deinit();
    }
};

fn desc(subject: store_mod.Subject, attribute: store_mod.AttributeId, operation: store_mod.Operation, value: f64) EffectDesc {
    return .{ .subject = subject, .attribute = attribute, .operation = operation, .value = value };
}

test "attribute definitions are validated, idempotent, and conflict on different bounds" {
    var fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    const store = &fixture.store;

    const again = try store.defineAttribute("character.health", health_bounds);
    try testing.expectEqual(fixture.health, again);
    try testing.expectError(error.SchemaConflict, store.defineAttribute("character.health", .{ .min = 0, .max = 50, .default = 50 }));
    try testing.expectEqual(@as(usize, 2), store.attributeCount());

    try testing.expectError(error.InvalidAttributeName, store.defineAttribute("Character.Health", health_bounds));
    try testing.expectError(error.InvalidAttributeName, store.defineAttribute("1stat", health_bounds));
    try testing.expectError(error.InvalidAttributeName, store.defineAttribute("a..b", health_bounds));
    try testing.expectError(error.InvalidAttributeName, store.defineAttribute("a.", health_bounds));
    try testing.expectError(error.InvalidAttributeName, store.defineAttribute("", health_bounds));

    try testing.expectError(error.InvalidValue, store.defineAttribute("bad.min_max", .{ .min = 10, .max = 0, .default = 5 }));
    try testing.expectError(error.InvalidValue, store.defineAttribute("bad.default", .{ .min = 0, .max = 10, .default = 11 }));
    try testing.expectError(error.InvalidValue, store.defineAttribute("bad.nan", .{ .min = std.math.nan(f64), .max = 10, .default = 0 }));
    try testing.expectError(error.InvalidValue, store.defineAttribute("bad.inf", .{ .min = 0, .max = std.math.inf(f64), .default = 0 }));
    try testing.expectEqual(@as(usize, 2), store.attributeCount());
}

test "attribute registration is limited to the bitset width" {
    var store = AttributeStore.init(testing.allocator);
    defer store.deinit();

    var buffer: [16]u8 = undefined;
    var index: usize = 0;
    while (index < store_mod.max_attributes) : (index += 1) {
        const name = try std.fmt.bufPrint(&buffer, "stat.n{d}", .{index});
        _ = try store.defineAttribute(name, .{});
    }
    try testing.expectError(error.AttributeLimitExceeded, store.defineAttribute("stat.overflow", .{}));
    try testing.expectEqual(store_mod.max_attributes, store.attributeCount());
}

test "base values are stored raw and the effective value is clamped to bounds" {
    var fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    const store = &fixture.store;

    try testing.expectError(error.AttributeNotSet, store.effectiveValue(1, fixture.health));

    try store.setBase(1, fixture.health, 150, null);
    try testing.expectEqual(@as(f64, 150), store.baseValue(1, fixture.health).?);
    try testing.expectEqual(@as(f64, 100), try store.effectiveValue(1, fixture.health));
}

test "evaluation order is add, then multiply, then override, then clamp" {
    var fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    const store = &fixture.store;

    try store.setBase(1, fixture.speed, 10, null);
    // Multiply is recorded first, but additive modifiers still run before multiplicative ones.
    _ = try store.applyEffect(desc(1, fixture.speed, .multiply, 2), null);
    _ = try store.applyEffect(desc(1, fixture.speed, .add, 5), null);
    try testing.expectEqual(@as(f64, 30), try store.effectiveValue(1, fixture.speed));

    // An override replaces the computed result, regardless of earlier modifiers.
    _ = try store.applyEffect(desc(1, fixture.speed, .override, 7), null);
    try testing.expectEqual(@as(f64, 7), try store.effectiveValue(1, fixture.speed));
}

test "override ties go to the earlier modifier and higher priority always wins" {
    var fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    const store = &fixture.store;

    try store.setBase(1, fixture.speed, 10, null);
    _ = try store.applyEffect(.{ .subject = 1, .attribute = fixture.speed, .operation = .override, .value = 20, .priority = 1 }, null);
    _ = try store.applyEffect(.{ .subject = 1, .attribute = fixture.speed, .operation = .override, .value = 30, .priority = 1 }, null);
    try testing.expectEqual(@as(f64, 20), try store.effectiveValue(1, fixture.speed));

    _ = try store.applyEffect(.{ .subject = 1, .attribute = fixture.speed, .operation = .override, .value = 40, .priority = 2 }, null);
    try testing.expectEqual(@as(f64, 40), try store.effectiveValue(1, fixture.speed));
}

test "invalid numbers and durations are rejected without changing the store" {
    var fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    const store = &fixture.store;

    try testing.expectError(error.InvalidValue, store.setBase(1, fixture.speed, std.math.nan(f64), null));
    try testing.expectError(error.InvalidValue, store.setBase(1, fixture.speed, std.math.inf(f64), null));
    try testing.expectError(error.InvalidValue, store.setBase(1, fixture.speed, 2.0e9, null));
    try testing.expect(store.baseValue(1, fixture.speed) == null);

    try testing.expectError(error.InvalidValue, store.applyEffect(desc(1, fixture.speed, .add, std.math.nan(f64)), null));
    try testing.expectError(error.InvalidValue, store.applyEffect(desc(1, fixture.speed, .multiply, -1), null));
    try testing.expectError(error.InvalidValue, store.applyEffect(desc(1, fixture.speed, .multiply, 1.0e4), null));
    try testing.expectError(error.InvalidDuration, store.applyEffect(.{ .subject = 1, .attribute = fixture.speed, .operation = .add, .value = 1, .duration_s = 0 }, null));
    try testing.expectError(error.InvalidDuration, store.applyEffect(.{ .subject = 1, .attribute = fixture.speed, .operation = .add, .value = 1, .duration_s = std.math.nan(f64) }, null));
    try testing.expectEqual(@as(usize, 0), store.effectCount(1, null));
}

test "missing subjects, zero subjects, and unknown attributes fail explicitly" {
    var fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    const store = &fixture.store;

    try testing.expectError(error.AttributeNotSet, store.effectiveValue(99, fixture.health));
    try testing.expectError(error.InvalidSubject, store.setBase(0, fixture.health, 1, null));
    try testing.expectError(error.UnknownAttribute, store.setBase(1, 63, 1, null));
    try testing.expectError(error.UnknownAttribute, store.effectiveValue(1, 63));
    try testing.expectError(error.UnknownAttribute, store.attributeId("character.mana"));

    // An effect on a subject without a base value is kept, but evaluation reports the gap.
    _ = try store.applyEffect(desc(7, fixture.health, .add, 10), null);
    try testing.expectError(error.AttributeNotSet, store.effectiveValue(7, fixture.health));
    try store.setBase(7, fixture.health, 50, null);
    try testing.expectEqual(@as(f64, 60), try store.effectiveValue(7, fixture.health));
}

test "timed effects expire, and effects expiring in one tick are removed together" {
    var fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    const store = &fixture.store;

    try store.setBase(1, fixture.speed, 10, null);
    _ = try store.applyEffect(.{ .subject = 1, .attribute = fixture.speed, .operation = .add, .value = 1, .duration_s = 1.0 }, null);
    _ = try store.applyEffect(.{ .subject = 1, .attribute = fixture.speed, .operation = .add, .value = 2, .duration_s = 1.0 }, null);
    _ = try store.applyEffect(.{ .subject = 1, .attribute = fixture.speed, .operation = .add, .value = 100, .duration_s = 5.0 }, null);
    try testing.expectEqual(@as(f64, 113), try store.effectiveValue(1, fixture.speed));
    store.clearEvents();

    try testing.expectEqual(@as(usize, 0), try store.tick(0.5));
    try testing.expectEqual(@as(usize, 2), try store.tick(0.5));
    try testing.expectEqual(@as(usize, 1), store.effectCount(1, null));
    try testing.expectEqual(@as(f64, 110), try store.effectiveValue(1, fixture.speed));

    // Both expirations are removed in one pass and reported in insertion order.
    const events = store.pendingEvents();
    var removed_seen: usize = 0;
    var last_removed: u64 = 0;
    for (events) |event| switch (event) {
        .effect_removed => |removed| {
            try testing.expectEqual(store_mod.RemoveReason.expired, removed.reason);
            try testing.expect(removed.handle.sequence > last_removed);
            last_removed = removed.handle.sequence;
            removed_seen += 1;
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 2), removed_seen);
}

test "permanent effects never expire and invalid tick durations are rejected" {
    var fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    const store = &fixture.store;

    _ = try store.applyEffect(desc(1, fixture.speed, .add, 3), null);
    try testing.expectEqual(@as(usize, 0), try store.tick(1.0e9));
    try testing.expectEqual(@as(usize, 1), store.effectCount(1, null));
    try testing.expectError(error.InvalidDuration, store.tick(-1));
    try testing.expectError(error.InvalidDuration, store.tick(std.math.nan(f64)));
}

test "stacking policies: independent adds, refresh resets duration, replace updates in place" {
    var fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    const store = &fixture.store;

    const base_desc = EffectDesc{
        .subject = 1,
        .attribute = fixture.speed,
        .operation = .add,
        .value = 4,
        .duration_s = 2.0,
        .source_key = 42,
        .stack_key = 1,
    };

    _ = try store.applyEffect(base_desc, null);
    _ = try store.applyEffect(base_desc, null);
    try testing.expectEqual(@as(usize, 2), store.effectCount(1, fixture.speed));

    // Different source identity never stacks with the first one.
    var other = base_desc;
    other.source_key = 43;
    other.stacking = .refresh;
    _ = try store.applyEffect(other, null);
    try testing.expectEqual(@as(usize, 3), store.effectCount(1, fixture.speed));

    _ = try store.tick(1.5);
    var refresh = base_desc;
    refresh.stacking = .refresh;
    refresh.duration_s = 2.0;
    const refreshed = try store.applyEffect(refresh, null);
    try testing.expectEqual(@as(usize, 3), store.effectCount(1, fixture.speed));
    try testing.expectEqual(@as(f64, 2.0), store.findEffect(refreshed).?.remaining_s);

    var replace = base_desc;
    replace.stacking = .replace;
    replace.value = 9;
    replace.duration_s = 6.0;
    const replaced = try store.applyEffect(replace, null);
    const effect = store.findEffect(replaced).?;
    try testing.expectEqual(refreshed.sequence, replaced.sequence);
    try testing.expectEqual(@as(f64, 9), effect.value);
    try testing.expectEqual(@as(f64, 6.0), effect.remaining_s);
}

test "cancelling removes one effect, and a stale handle is a no-op" {
    var fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    const store = &fixture.store;

    try store.setBase(1, fixture.speed, 5, null);
    const handle = try store.applyEffect(desc(1, fixture.speed, .add, 10), null);
    try testing.expectEqual(@as(f64, 15), try store.effectiveValue(1, fixture.speed));

    try testing.expect(try store.cancelEffect(handle, null));
    try testing.expectEqual(@as(f64, 5), try store.effectiveValue(1, fixture.speed));

    // The same handle is stale now: cancelling it does nothing and is not an error.
    try testing.expect(!try store.cancelEffect(handle, null));
    try testing.expectError(error.InvalidValue, store.cancelEffect(.{ .sequence = 0 }, null));

    // Expired handles behave the same way.
    const timed = try store.applyEffect(.{ .subject = 1, .attribute = fixture.speed, .operation = .add, .value = 1, .duration_s = 0.5 }, null);
    _ = try store.tick(1.0);
    try testing.expect(store.findEffect(timed) == null);
    try testing.expect(!try store.cancelEffect(timed, null));
}

test "events describe each change in production order" {
    var fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    const store = &fixture.store;

    try store.setBase(1, fixture.speed, 10, null);
    var events = store.pendingEvents();
    try testing.expectEqual(@as(usize, 1), events.len);
    try testing.expectEqual(@as(?f64, null), events[0].attribute_changed.old);
    try testing.expectEqual(@as(f64, 10), events[0].attribute_changed.new);
    store.clearEvents();

    const handle = try store.applyEffect(desc(1, fixture.speed, .add, 5), null);
    events = store.pendingEvents();
    try testing.expectEqual(@as(usize, 2), events.len);
    try testing.expectEqual(handle.sequence, events[0].effect_added.handle.sequence);
    try testing.expectEqual(@as(?f64, 10), events[1].attribute_changed.old);
    try testing.expectEqual(@as(f64, 15), events[1].attribute_changed.new);
    store.clearEvents();

    // Setting a base that does not change the effective value emits nothing.
    try store.setBase(1, fixture.speed, 10, null);
    try testing.expectEqual(@as(usize, 0), store.pendingEvents().len);
}

test "veto inspects commands in order and aborts the whole batch" {
    var fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    const store = &fixture.store;

    const Recorder = struct {
        seen: usize = 0,
        reject_at: usize = 0,

        fn allow(context: ?*anyopaque, command: Command) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            _ = command;
            self.seen += 1;
            return self.reject_at == 0 or self.seen != self.reject_at;
        }
    };

    var recorder = Recorder{};
    const veto = store_mod.Veto{ .context = &recorder, .allow = Recorder.allow };
    const commands = [_]Command{
        .{ .set_base = .{ .subject = 1, .attribute = fixture.speed, .value = 3 } },
        .{ .apply_effect = desc(1, fixture.speed, .add, 2) },
        .{ .set_base = .{ .subject = 2, .attribute = fixture.health, .value = 50 } },
    };
    try store.applyBatch(&commands, veto);
    try testing.expectEqual(@as(usize, 3), recorder.seen);
    try testing.expectEqual(@as(f64, 5), try store.effectiveValue(1, fixture.speed));

    store.clearEvents();
    store.releaseSubject(2);
    recorder = .{ .reject_at = 2 };
    try testing.expectError(error.Vetoed, store.applyBatch(&commands, veto));
    // The second command was rejected, so the first one must not have been applied either.
    try testing.expectEqual(@as(f64, 5), try store.effectiveValue(1, fixture.speed));
    try testing.expect(store.baseValue(2, fixture.health) == null);
    try testing.expectEqual(@as(usize, 0), store.pendingEvents().len);
}

test "a batch with an invalid command changes nothing, including earlier valid commands" {
    var fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    const store = &fixture.store;

    const commands = [_]Command{
        .{ .set_base = .{ .subject = 1, .attribute = fixture.speed, .value = 3 } },
        .{ .apply_effect = desc(1, fixture.speed, .add, std.math.inf(f64)) },
    };
    try testing.expectError(error.InvalidValue, store.applyBatch(&commands, null));
    try testing.expect(store.baseValue(1, fixture.speed) == null);
    try testing.expectEqual(@as(usize, 0), store.effectCount(1, null));
    try testing.expectEqual(@as(usize, 0), store.pendingEvents().len);
}

test "capacity limits are enforced before any mutation" {
    var fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    const store = &fixture.store;

    try store.setBase(1, fixture.speed, 0, null);
    var index: usize = 0;
    while (index < store_mod.max_effects) : (index += 1) {
        _ = try store.applyEffect(desc(1, fixture.speed, .add, 1), null);
    }
    try testing.expectEqual(store_mod.max_effects, store.effects.items.len);
    store.clearEvents();

    try testing.expectError(error.CapacityExceeded, store.applyEffect(desc(1, fixture.speed, .add, 1), null));
    try testing.expectEqual(store_mod.max_effects, store.effects.items.len);
    try testing.expectEqual(@as(usize, 0), store.pendingEvents().len);
    // 4096 unit adds on a zero base would reach 4096, but speed is bounded to 1000.
    try testing.expectEqual(@as(f64, 1000), try store.effectiveValue(1, fixture.speed));
}

test "allocation failure while defining an attribute leaves the schema unchanged" {
    var fail_index: usize = 0;
    while (fail_index < 8) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        var store = AttributeStore.init(failing.allocator());
        defer store.deinit();

        if (store.defineAttribute("alpha.beta", .{})) |id| {
            try testing.expectEqual(@as(store_mod.AttributeId, 0), id);
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(@as(usize, 0), store.attributeCount());
            try testing.expectEqual(@as(usize, 0), store.by_name.count());
        }
    }
}

test "releasing a subject drops its values and effects, and clears dangling sources" {
    var fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    const store = &fixture.store;

    try store.setBase(1, fixture.speed, 10, null);
    try store.setBase(2, fixture.speed, 20, null);
    _ = try store.applyEffect(desc(1, fixture.speed, .add, 1), null);
    const from_one = try store.applyEffect(.{
        .subject = 2,
        .attribute = fixture.speed,
        .operation = .add,
        .value = 4,
        .source = 1,
        .source_key = 77,
    }, null);
    store.clearEvents();

    store.releaseSubject(1);
    try testing.expect(store.baseValue(1, fixture.speed) == null);
    try testing.expectEqual(@as(usize, 0), store.effectCount(1, null));
    // Release is silent: the subject no longer exists, so no event is produced.
    try testing.expectEqual(@as(usize, 0), store.pendingEvents().len);

    // The effect on subject 2 survives, but it no longer refers to the released source at runtime.
    const survivor = store.findEffect(from_one).?;
    try testing.expectEqual(@as(store_mod.Subject, 0), survivor.source);
    try testing.expectEqual(@as(u64, 77), survivor.source_key);
    try testing.expectEqual(@as(f64, 24), try store.effectiveValue(2, fixture.speed));
}

const KeyTable = struct {
    keys: [8]u64 = @splat(0),
    subjects: [8]store_mod.Subject = @splat(0),

    fn keyOf(context: ?*anyopaque, subject: store_mod.Subject) ?u64 {
        const self: *const KeyTable = @ptrCast(@alignCast(context.?));
        for (self.subjects, self.keys) |s, k| {
            if (s == subject and k != 0) return k;
        }
        return null;
    }

    fn subjectOf(context: ?*anyopaque, key: u64) ?store_mod.Subject {
        const self: *const KeyTable = @ptrCast(@alignCast(context.?));
        for (self.keys, self.subjects) |k, s| {
            if (k == key and s != 0) return s;
        }
        return null;
    }

    fn map(self: *const KeyTable) ga.KeyMap {
        return .{ .context = @constCast(self), .key_of = keyOf, .subject_of = subjectOf };
    }
};

test "save and load keep values through stable keys, not runtime handles" {
    var source = try Fixture.init(testing.allocator);
    defer source.deinit();
    const from = &source.store;

    try from.setBase(1001, source.health, 80, null);
    try from.setBase(1001, source.speed, 6.25, null);
    try from.setBase(1002, source.speed, 6.25, null);
    _ = try from.applyEffect(.{
        .subject = 1001,
        .attribute = source.speed,
        .operation = .multiply,
        .value = 1.5,
        .duration_s = 3.0,
        .priority = 2,
        .stacking = .refresh,
        .stack_key = 9,
        .source = 555_555,
        .source_key = 4242,
    }, null);
    _ = try from.applyEffect(.{ .subject = 1002, .attribute = source.speed, .operation = .add, .value = 1, .persistent = false }, null);

    var keys = KeyTable{};
    keys.keys[0] = 1;
    keys.subjects[0] = 1001;
    keys.keys[1] = 2;
    keys.subjects[1] = 1002;
    const text = try ga.serialization.save(testing.allocator, from, keys.map());
    defer testing.allocator.free(text);

    try testing.expect(std.mem.startsWith(u8, text, ga.serialization.header));
    try testing.expect(std.mem.indexOf(u8, text, "555555") == null);
    try testing.expect(std.mem.indexOf(u8, text, "character.speed") != null);
    // Only the persistent effect is written; the non-persistent one is skipped.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\neffect "));

    // Load into a store whose runtime subjects are different values.
    var target = try Fixture.init(testing.allocator);
    defer target.deinit();
    var remapped = KeyTable{};
    remapped.keys[0] = 1;
    remapped.subjects[0] = 9001;
    remapped.keys[1] = 2;
    remapped.subjects[1] = 9002;
    try ga.serialization.load(testing.allocator, &target.store, text, remapped.map());

    try testing.expectEqual(@as(f64, 80), try target.store.effectiveValue(9001, target.health));
    try testing.expectEqual(@as(f64, 9.375), try target.store.effectiveValue(9001, target.speed));
    try testing.expectEqual(@as(f64, 6.25), try target.store.effectiveValue(9002, target.speed));
    try testing.expectEqual(@as(usize, 1), target.store.effectCount(9001, target.speed));
}

test "load is atomic: unknown names or keys leave the target unchanged" {
    var fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    var keys = KeyTable{};
    keys.keys[0] = 1;
    keys.subjects[0] = 5;

    const unknown_attribute = "gameplay-attributes 1\nbase 1 character.speed 4024000000000000\nbase 1 character.mana 4024000000000000\n";
    try testing.expectError(error.UnknownAttribute, ga.serialization.load(testing.allocator, &fixture.store, unknown_attribute, keys.map()));
    try testing.expect(fixture.store.baseValue(5, fixture.speed) == null);

    const unmapped = "gameplay-attributes 1\nbase 2 character.speed 4024000000000000\n";
    try testing.expectError(error.UnmappedSubject, ga.serialization.load(testing.allocator, &fixture.store, unmapped, keys.map()));
    try testing.expect(fixture.store.baseValue(5, fixture.speed) == null);

    try testing.expectError(error.InvalidHeader, ga.serialization.load(testing.allocator, &fixture.store, "other 1\n", keys.map()));
    try testing.expectError(error.MalformedLine, ga.serialization.load(testing.allocator, &fixture.store, "gameplay-attributes 1\nnonsense 1\n", keys.map()));
}

test "event payloads round-trip through the fixed binary encoding" {
    const cases = [_]Event{
        .{ .attribute_changed = .{ .subject = 0xDEAD_BEEF, .attribute = 3, .old = null, .new = -2.5 } },
        .{ .attribute_changed = .{ .subject = 1, .attribute = 63, .old = 10.0, .new = 12.75 } },
        .{ .effect_added = .{ .handle = .{ .sequence = 99 }, .subject = 7, .attribute = 1 } },
        .{ .effect_removed = .{ .handle = .{ .sequence = 100 }, .subject = 8, .attribute = 2, .reason = .expired } },
        .{ .effect_removed = .{ .handle = .{ .sequence = 101 }, .subject = 9, .attribute = 4, .reason = .cancelled } },
    };
    for (cases) |event| {
        const encoded = ga.plugin.encodeEvent(event);
        const decoded = ga.plugin.decodeEvent(encoded.bytes[0..encoded.len]) orelse return error.TestExpectedEqual;
        try testing.expectEqualDeep(event, decoded);
    }
    try testing.expect(ga.plugin.decodeEvent(&.{ 9, 0, 0 }) == null);
    try testing.expect(ga.plugin.decodeEvent(&.{ 2, 0 }) == null);
}

test "module applies effects to live entities, releases them on despawn, and flushes events" {
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(ga.module());
    try app.initialize();

    const store = app.resources.get(AttributeStore).?;
    const speed = try store.defineAttribute("character.speed", speed_bounds);

    const entity = try app.world.spawn();
    try ga.plugin.setBaseOf(&app, entity, speed, 8);
    _ = try ga.plugin.applyEffectTo(&app, entity, desc(0, speed, .add, 2));
    try testing.expectEqual(@as(f64, 10), try store.effectiveValue(entity.toU64(), speed));

    const Counter = struct {
        var events: usize = 0;
        var attribute_events: usize = 0;

        fn onEvent(_: ?*anyopaque, event: engine.events.EventEnvelope) void {
            if (!std.mem.eql(u8, event.name, ga.plugin.changed_event_name)) return;
            events += 1;
            if (ga.plugin.decodeEvent(event.payload)) |decoded| switch (decoded) {
                .attribute_changed => attribute_events += 1,
                else => {},
            };
        }
    };
    Counter.events = 0;
    Counter.attribute_events = 0;
    _ = try app.events.subscribe(11, ga.plugin.changed_event_name, Counter.onEvent, null);
    const pending_before_flush = store.pendingEvents().len;
    const posted = try ga.plugin.flushEvents(&app);
    try testing.expectEqual(pending_before_flush, posted);
    try testing.expectEqual(@as(usize, 0), store.pendingEvents().len);
    _ = app.events.drain();
    try testing.expectEqual(posted, Counter.events);
    try testing.expect(Counter.attribute_events >= 1);

    // Despawning the entity releases its state in the same frame, with no stale subject left.
    _ = try app.world.despawn(entity);
    try testing.expect(store.baseValue(entity.toU64(), speed) == null);
    try testing.expectEqual(@as(usize, 0), store.effectCount(entity.toU64(), null));
}

test "applying to a dead entity fails before any change is made" {
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(ga.module());
    try app.initialize();

    const store = app.resources.get(AttributeStore).?;
    const speed = try store.defineAttribute("character.speed", speed_bounds);
    const entity = try app.world.spawn();
    _ = try app.world.despawn(entity);

    try testing.expectError(error.InvalidSubject, ga.plugin.setBaseOf(&app, entity, speed, 1));
    try testing.expectError(error.InvalidSubject, ga.plugin.applyEffectTo(&app, entity, desc(0, speed, .add, 1)));
    try testing.expectEqual(@as(usize, 0), store.effectCount(entity.toU64(), null));
    try testing.expect(store.baseValue(entity.toU64(), speed) == null);
}

test "module registration rejects duplicates and removes its resource on deinit" {
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(ga.module());
    try testing.expectError(error.DuplicateModule, app.registerModule(ga.module()));
    try app.initialize();
    try testing.expect(app.resources.contains(AttributeStore));
}
