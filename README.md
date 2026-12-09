# gameplay-attributes

Numeric attributes with base values, bounded effective values, and modifiers (effects) with duration,
stacking, and explicit evaluation order. Changes are commands and events, so a game can inspect or veto
them. Persistent state is saved through stable game-defined keys, never runtime handles.

The package has no health, mana, or any other policy. A game defines its own attributes.

## Install

Source: <https://github.com/zengyengine/gameplay-attributes>, release `v0.1.1`. It is built against the Zengy SDK 0.3.0 archive pinned in `build.zig.zon` (tag `v0.3.0`, commit `d39aa95`).

Add it to a managed Zengy project with the CLI. The CLI pins the release commit, records it in the project lock, and generates its composition:

```sh
zengy add zengyengine/gameplay-attributes@v0.1.1
```

`zengy add gameplay-attributes` resolves to the newest release tag in this repository. Use the `owner/repo@ref` form above to pin a specific version.
The package's `build.zig.zon` pins the SDK by URL and hash; do not change that pin in a consumer.

## Concepts

- **Attribute**: a name plus `Bounds { min, max, default }`. The effective value is always clamped to
  its bounds. The base value is stored raw.
- **Subject**: a `u64` identifier, usually an entity handle's value. A subject owns its base values and
  effects.
- **Effect** (`EffectDesc`): one modifier on one attribute of one subject. It has an `operation`, a
  `value`, an optional `duration_s` (default: until cancelled), `priority`, a `stacking` policy,
  `stack_key`, and an optional source.
- **Handle** (`EffectHandle`): the transient identity of one live effect. Handles are never reused, so
  a stale handle cancels nothing and reports `false`.

## Evaluation order

Effective value = clamp( override ?? ((base + sum of adds) * product of multiplies) ).

1. Start from the subject's base value. Apply every `add` modifier in insertion order.
2. Apply every `multiply` modifier in insertion order.
3. If any `override` modifier exists, its value replaces the result. The highest `priority` wins;
   ties go to the earlier insertion.
4. Clamp to the attribute's bounds.

Intermediate values are clamped to ±`max_magnitude` (1e9), so finite inputs never produce NaN or
infinity during evaluation. Non-finite numbers and out-of-range magnitudes are rejected before any
change is made.

## Stacking

| Policy | Effect when the same `(subject, attribute, source_key, stack_key)` already exists |
| --- | --- |
| `independent` | Always creates a new effect. |
| `refresh` | Keeps the existing effect and resets its remaining duration. |
| `replace` | Updates the existing effect's operation, value, priority, and duration in place. |

## Time and expiry

`AttributeStore.tick(dt_s)` advances every timed effect and returns how many expired. Effects that expire in
the same tick are removed together, so the evaluation after the tick already excludes all of them. Each
expired effect produces its own `effect_removed` event with reason `expired`, in storage order, followed
by an `attribute_changed` event when the effective value actually changed. Permanent effects (`duration_s = +inf`) never
expire. A negative or non-finite `dt_s` is rejected.

## Commands, vetoes, and events

Changes go through `applyBatch(commands, veto)`. A command is `set_base`, `apply_effect`, or
`cancel_effect`. The optional `veto` callback sees each command in order and can refuse one. A refusal, or
any invalid command, aborts the whole batch: nothing changes, including earlier valid commands in the same
batch.

Each committed change adds an `Event` to the store's queue:

- `attribute_changed { old, new }`
- `effect_added`
- `effect_removed { reason }`, where the reason is `cancelled` or `expired`

Call `gameplay_attributes.plugin.flushEvents(app)` at one documented boundary per frame. It posts
`gameplay.attributes.changed` events in production order and clears the queue. If posting fails partway,
the posted events stay posted and the queue is kept.

## Save data

`serialization.save(allocator, store, keys)` writes a text file that starts with the header
`gameplay-attributes 1`. It writes base values and persistent effects, using stable keys from `KeyMap`.
Runtime handles and runtime `source` subjects are never written. Effects with `persistent = false` are
skipped. Output is sorted, so it is deterministic.

`serialization.load(allocator, store, text, keys)` parses the entire file first and applies it as one
batch. An unknown name, unknown key, or malformed line leaves the target unchanged.

`KeyMap` is game-provided: `key_of(subject)` returns a stable key for a live subject, and
`subject_of(key)` resolves a key back to a live subject.

## Engine module

```zig
try app.registerModule(gameplay_attributes.module());
```

The module registers `AttributeStore` as a resource and installs a despawn observer. Destroying an entity
drops its base values and effects in the same frame. Clearing `source` on effects that point to it keeps
the remaining effects valid. Deinit removes the observer before the resource.

Helpers:

- `applyEffectTo(app, target, desc)`: applies an effect to a live entity. Fails before any change if the
  entity is dead.
- `setBaseOf(app, target, attribute, value)`: sets a base value on a live entity.

## Tags as an optional dependency

Conditional effects, for example "only while `character.state.sprinting`", are not implemented in this
package. The package does not depend on `gameplay-tags`. A game that needs that condition reads its own
tag check and then issues the `apply_effect` or `cancel_effect` command. This keeps the package usable
without tags, as the plan requires. A tag-gated helper can be added later as a separate integration if a
reference game needs it.

## Limits

| Limit | Value |
| --- | --- |
| `max_attributes` | 64 |
| `max_effects` | 4096 |
| `max_subjects` | 4096 |
| `max_magnitude` | 1e9 |
| `max_multiplier` | 1e3 |
| `max_name_len` | 64 |

Exceeding a limit returns an error before any mutation.

## Tests

```sh
zig build test --summary all
zig build test -Doptimize=ReleaseSafe --summary all
```

The tests cover stacking policies, simultaneous expiration, missing and dead subjects, invalid numbers,
veto and rollback, capacity limits, allocation failure during definition, save and load through stable
keys, atomic load failures, and module lifecycle.
