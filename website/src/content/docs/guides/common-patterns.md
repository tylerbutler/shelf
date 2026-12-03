---
title: Common Patterns
description: Recipes for batch operations, folding, deletion, and exports across set, bag, and duplicate bag tables.
---

This page collects recipes for the operations you'll reach for most often
across `set`, `bag`, and `duplicate_bag` tables. Each example assumes a
table value `t` opened earlier with the appropriate decoders.

## Which operations each table type supports

Most operations work on all three table types. The exceptions come from
what a key means: only a set has one value per key, so only a set can
reject a second value or treat that value as a counter.

| Operation | Set | Bag | Duplicate Bag |
|-----------|-----|-----|---------------|
| `insert` | ✅ | ✅ | ✅ |
| `insert_list` | ✅ | ✅ | ✅ |
| `insert_new` | ✅ | — | — |
| `lookup` | single value | `List(v)` | `List(v)` |
| `member` | ✅ | ✅ | ✅ |
| `delete_key` | ✅ | ✅ | ✅ |
| `delete_object` | ✅ | ✅ | ✅ |
| `delete_all` | ✅ | ✅ | ✅ |
| `update_counter` | ✅ | — | — |
| `fold` | ✅ | ✅ | ✅ |
| `size` | ✅ | ✅ | ✅ |
| `to_list` | ✅ | ✅ | ✅ |

## Batch insert

`insert_list` writes many entries in one call, which is cheaper than a
loop of `insert` because the underlying ETS/DETS write happens in a
single batch.

```gleam
let assert Ok(Nil) = set.insert_list(into: t, entries: [
  #("alice", 42),
  #("bob", 99),
  #("charlie", 7),
])
```

The same shape works for `bag.insert_list` and `duplicate_bag.insert_list`.

## Folding

`fold` walks every entry without materialising the table as a list. Use
it for aggregates (counts, sums, max-by-something).

```gleam
let assert Ok(total) = set.fold(over: t, from: 0, with: fn(sum, _key, val) {
  sum + val
})
```

For bag and duplicate-bag tables, the same `fold` is called once per
`#(key, value)` pair.

If your callback raises, shelf does not convert the exception to a
`ShelfError`. It re-raises it with the original Erlang class (`error`,
`throw`, or `exit`), reason, and stack trace. This includes Gleam panics and
failed assertions, even if the callback closes the table before it raises.
Only a failure of the traversal itself, such as a closed or deleted ETS
table, returns `Error(TableClosed)`.

## Counting and exporting

```gleam
// Count entries
let assert Ok(n) = set.size(of: t)

// Export all data (allocates a list — fine for small tables, expensive for large ones)
let assert Ok(entries) = set.to_list(from: t)
```

Prefer `size`/`fold` over `to_list` when you only need a count or
aggregate — `to_list` has to allocate the entire result list.

## Deletion

```gleam
let assert Ok(Nil) = set.delete_key(from: t, key: "alice")
let assert Ok(Nil) = set.delete_all(from: t)
```

`delete_object` behaves differently depending on the table type:

- **Bag / Duplicate Bag**: removes all occurrences of a specific
  `#(key, value)` pair while keeping other values for the same key.
- **Set**: acts as a *compare-and-delete* — only deletes if both the key
  and value match the stored entry. This is useful for optimistic
  concurrency.

```gleam
// Bag: removes only "red", keeps other values for "color"
let assert Ok(Nil) = bag.delete_object(from: t, key: "color", value: "red")

// Set: only deletes if the stored value for "key" matches "value"
let assert Ok(Nil) = set.delete_object(from: t, key: "key", value: "value")
```

## Atomic counters

The table owner can use `update_counter` to add to an integer value without
a separate lookup and insert. Like other writes, this operation is owner-only
by default. Public tables also permit other processes to increment counters;
see [WriteThrough coordination](/guides/write-modes/#public-writethrough-coordination).

```gleam
let assert Ok(Nil) = set.insert(into: t, key: "page_views", value: 0)
let assert Ok(1) = set.update_counter(in: t, key: "page_views", increment: 1)
let assert Ok(11) = set.update_counter(in: t, key: "page_views", increment: 10)
```

The increment can be negative. The stored value must already be an
integer.

## Safe resource management with `with_table`

`with_table` opens a table, runs your callback, and guarantees the table
is closed (and the final `save` attempted) even if the callback panics or
returns an error.

```gleam
let assert Ok(Nil) = {
  use table <- set.with_table(
    name: "cache",
    path: "cache.dets",
    base_directory: "/app/data",
    key: decode.string,
    value: decode.string,
  )
  set.insert(into: table, key: "key", value: "value")
}
```

### Configured scopes and application errors

Use `with_table_config` for WriteThrough tables or a callback that returns
your application's error type:

```gleam
import gleam/dynamic/decode
import gleam/result
import shelf
import shelf/set

pub type AppError {
  StorageError(shelf.ShelfError)
}

pub fn update_account() -> Result(Nil, AppError) {
  let config =
    shelf.config("accounts", "accounts.dets", base_directory: "/app/data")
    |> shelf.write_mode(shelf.WriteThrough)

  use table <- set.with_table_config(
    config,
    key: decode.string,
    value: decode.int,
    map_error: StorageError,
  )
  set.insert(table, "alice", 42) |> result.map_error(StorageError)
}
```

Shelf calls `map_error` for open errors, final close errors, and rescued
callback panics. Map storage errors inside your callback yourself. Shelf
returns application errors from the callback unchanged. A callback error
takes precedence over a close error.

If the final save fails, shelf releases the table and loses unsaved changes.
Use explicit `open_config` and `close` if you need to retain the handle and
retry. For callback and close failures, shelf releases the table before it
calls your error mapper.

Both bag modules provide `with_table_config` with the same arguments.
Pass `map_error: fn(error) { error }` to keep `ShelfError`.

The callback's return starts the final close. With Public WriteBack or
Public WriteThrough using `CallerManaged`, stop new writes and wait for
active writers before returning, including when returning an error.
Serialized Public WriteThrough puts the close in the write queue; writers
queued after it get `Error(TableClosed)`.
