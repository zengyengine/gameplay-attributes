//! Save format for base values and persistent effects, keyed by stable identifiers.
//!
//! The text format is line based, with decimal keys, attribute names, and hexadecimal IEEE-754
//! bit patterns, so values round-trip exactly:
//!
//! ```text
//! gameplay-attributes 1
//! base <subject_key> <attribute_name> <value_bits>
//! effect <subject_key> <attribute_name> <operation> <priority> <stacking> <stack_key> <source_key> <value_bits> <remaining_bits>
//! ```
//!
//! Runtime subjects, effect handles, and source subjects never appear in the output. The game
//! supplies a `KeyMap` that maps each live subject to a stable key (for example, an entity GUID)
//! and back. Subjects without a key are skipped on save. Keys that cannot be mapped on load fail
//! the whole load.

const std = @import("std");
const store_mod = @import("store.zig");

const AttributeStore = store_mod.AttributeStore;
const AttributeError = store_mod.AttributeError;
const Command = store_mod.Command;
const EffectDesc = store_mod.EffectDesc;
const Subject = store_mod.Subject;

/// Header line. Loaders reject other values.
pub const header = "gameplay-attributes 1";

/// Game-provided mapping between runtime subjects and stable save keys.
pub const KeyMap = struct {
    context: ?*anyopaque = null,
    /// Returns the stable key for a live subject, or null if the subject is not saved.
    key_of: *const fn (context: ?*anyopaque, subject: Subject) ?u64,
    /// Resolves a stable key to a live subject, or null if the key is unknown.
    subject_of: *const fn (context: ?*anyopaque, key: u64) ?Subject,
};

/// Errors specific to the save format. Parse errors leave the store unchanged.
pub const FormatError = error{
    InvalidHeader,
    MalformedLine,
    UnmappedSubject,
};

const SavedSubject = struct {
    key: u64,
    subject: Subject,
};

/// Writes base values and persistent effects. Caller frees the returned bytes.
pub fn save(allocator: std.mem.Allocator, store: *const AttributeStore, keys: KeyMap) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, header);
    try out.append(allocator, '\n');

    var subjects: std.ArrayList(SavedSubject) = .empty;
    defer subjects.deinit(allocator);
    var iterator = store.subjectIterator();
    while (iterator.next()) |entry| {
        const key = keys.key_of(keys.context, entry.key_ptr.*) orelse continue;
        try subjects.append(allocator, .{ .key = key, .subject = entry.key_ptr.* });
    }
    std.mem.sort(SavedSubject, subjects.items, {}, lessThanSubject);

    var line_buffer: [512]u8 = undefined;
    for (subjects.items) |saved| {
        const state = store.subjects.getPtr(saved.subject).?;
        for (0..store.attributeCount()) |index| {
            const id: store_mod.AttributeId = @intCast(index);
            const shift: u6 = @intCast(index);
            if (state.present & (@as(u64, 1) << shift) == 0) continue;
            const line = try std.fmt.bufPrint(&line_buffer, "base {d} {s} {x}\n", .{
                saved.key,
                store.nameOf(id),
                @as(u64, @bitCast(state.base[index])),
            });
            try out.appendSlice(allocator, line);
        }
    }

    for (store.effects.items) |effect| {
        if (!effect.persistent) continue;
        const key = keys.key_of(keys.context, effect.subject) orelse continue;
        const line = try std.fmt.bufPrint(&line_buffer, "effect {d} {s} {s} {d} {s} {d} {d} {x} {x}\n", .{
            key,
            store.nameOf(effect.attribute),
            @tagName(effect.operation),
            effect.priority,
            @tagName(effect.stacking),
            effect.stack_key,
            effect.source_key,
            @as(u64, @bitCast(effect.value)),
            @as(u64, @bitCast(effect.remaining_s)),
        });
        try out.appendSlice(allocator, line);
    }
    return out.toOwnedSlice(allocator);
}

/// Parses `text` and applies it to `store` as one atomic batch. Loaded effects get a new handle
/// and no runtime source; `source_key` keeps their stable identity.
pub fn load(allocator: std.mem.Allocator, store: *AttributeStore, text: []const u8, keys: KeyMap) (FormatError || AttributeError || std.mem.Allocator.Error || std.fmt.ParseIntError)!void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    const first = lines.next() orelse return error.InvalidHeader;
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, first, "\r"), header)) return error.InvalidHeader;

    var commands: std.ArrayList(Command) = .empty;
    defer commands.deinit(allocator);
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;
        var tokens = std.mem.tokenizeScalar(u8, line, ' ');
        const kind = tokens.next() orelse return error.MalformedLine;
        if (std.mem.eql(u8, kind, "base")) {
            const key = try std.fmt.parseInt(u64, tokens.next() orelse return error.MalformedLine, 10);
            const name = tokens.next() orelse return error.MalformedLine;
            const bits = try std.fmt.parseInt(u64, tokens.next() orelse return error.MalformedLine, 16);
            if (tokens.next() != null) return error.MalformedLine;
            const subject = keys.subject_of(keys.context, key) orelse return error.UnmappedSubject;
            try commands.append(allocator, .{ .set_base = .{
                .subject = subject,
                .attribute = try store.attributeId(name),
                .value = @bitCast(bits),
            } });
        } else if (std.mem.eql(u8, kind, "effect")) {
            const key = try std.fmt.parseInt(u64, tokens.next() orelse return error.MalformedLine, 10);
            const name = tokens.next() orelse return error.MalformedLine;
            const operation = parseEnum(store_mod.Operation, tokens.next() orelse return error.MalformedLine) orelse return error.MalformedLine;
            const priority = try std.fmt.parseInt(i32, tokens.next() orelse return error.MalformedLine, 10);
            const stacking = parseEnum(store_mod.StackPolicy, tokens.next() orelse return error.MalformedLine) orelse return error.MalformedLine;
            const stack_key = try std.fmt.parseInt(u32, tokens.next() orelse return error.MalformedLine, 10);
            const source_key = try std.fmt.parseInt(u64, tokens.next() orelse return error.MalformedLine, 10);
            const value_bits = try std.fmt.parseInt(u64, tokens.next() orelse return error.MalformedLine, 16);
            const remaining_bits = try std.fmt.parseInt(u64, tokens.next() orelse return error.MalformedLine, 16);
            if (tokens.next() != null) return error.MalformedLine;
            const subject = keys.subject_of(keys.context, key) orelse return error.UnmappedSubject;
            try commands.append(allocator, .{ .apply_effect = EffectDesc{
                .subject = subject,
                .attribute = try store.attributeId(name),
                .operation = operation,
                .value = @bitCast(value_bits),
                .duration_s = @bitCast(remaining_bits),
                .priority = priority,
                .stacking = stacking,
                .stack_key = stack_key,
                .source = 0,
                .source_key = source_key,
                .persistent = true,
            } });
        } else {
            return error.MalformedLine;
        }
    }
    try store.applyBatch(commands.items, null);
}

fn lessThanSubject(_: void, lhs: SavedSubject, rhs: SavedSubject) bool {
    return lhs.key < rhs.key;
}

fn parseEnum(comptime E: type, text: []const u8) ?E {
    inline for (@typeInfo(E).@"enum".field_names) |name| {
        if (std.mem.eql(u8, text, name)) return @field(E, name);
    }
    return null;
}
