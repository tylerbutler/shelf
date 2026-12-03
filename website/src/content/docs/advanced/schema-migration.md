---
title: Schema Migration
description: A 6-step procedure for evolving the key/value types in a shelf table without losing data.
---

When you change the key or value types your code uses for a shelf table
between application versions, the next `open()` against the existing
DETS file fails with `Error(TypeMismatch(...))` — the new decoders
reject the on-disk entries.

This page documents the canonical migration procedure. A runnable
implementation is
[`examples/src/shelf_examples/schema_migration.gleam`](https://github.com/tylerbutler/shelf/blob/main/examples/src/shelf_examples/schema_migration.gleam).

## Decoder round trips

Shelf stores native Gleam values. It does not encode them as JSON. For each
key and value you insert, its decoder must return that same value from its
stored representation without changes.

Shelf uses the decoder's output on open and reload. A decoder that changes
values can change them again on the next load. A decoder for JSON objects
can reject the native records that shelf saved. Shelf does not run decoders
on writes or enforce this rule at runtime.

On the BEAM, a record is a tuple with its constructor tag at index 0.
`decode.field` checks the requested field, not the size or tag of the tuple.
This decoder also compares the whole stored value with the expected tuple.
It rejects older records with a different tag or an extra field, so closing
the table cannot silently save them as `User`:

```gleam
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/atom

pub type User {
  User(name: String, score: Int)
}

pub fn user_decoder() -> decode.Decoder(User) {
  let tag = atom.to_dynamic(atom.create("user"))
  use name <- decode.field(1, decode.string)
  use score <- decode.field(2, decode.int)
  use stored <- decode.then(decode.dynamic)
  let user = User(name, score)
  let tuple = dynamic.array([tag, dynamic.string(name), dynamic.int(score)])
  case stored == tuple {
    True -> decode.success(user)
    False -> decode.failure(user, "User(name: String, score: Int)")
  }
}
```

For a type with multiple constructors, decode the tag and reconstruct the
same constructor. Check each constructor. The
[`safe_resource` example](https://github.com/tylerbutler/shelf/blob/main/examples/src/shelf_examples/safe_resource.gleam)
checks a record through WriteThrough, reload, close, and reopen.
Use the migration procedure below to change stored values.

## When to migrate vs. when to rebuild

If the data is regenerable (a cache, a derived index), the simplest
"migration" is to delete the DETS file and let your app rebuild it on
next start. Only run a migration when the data is the source of truth or
recomputing it would be expensive.

## The procedure

Most schema migrations follow the same six steps:

### 1. Open the OLD file with the OLD decoders

Open the existing DETS file as a temporary shelf table using the
*previous* version's decoders, so existing entries pass validation.

```gleam
let assert Ok(old_table) =
  set.open(
    name: "sessions_v1_migration",
    path: "sessions.dets",
    base_directory: "/app/data",
    key: decode.string,
    value: decode.string, // old decoder
  )
```

### 2. Read every entry

Use `to_list` for tables that fit comfortably in memory, or `fold` for
very large tables (folding streams entries one at a time without
materialising the whole list).

```gleam
let assert Ok(old_entries) = set.to_list(from: old_table)
let assert Ok(Nil) = set.close(old_table)
```

Close the source table before touching the file on disk in step 5.

### 3. Transform values into the new shape

Pure data transformation in Gleam — no shelf calls.

```gleam
let new_entries =
  list.map(old_entries, fn(entry) {
    let #(name, user_id) = entry
    #(name, #(user_id, 0)) // legacy rows get timestamp 0
  })
```

### 4. Write to a NEW path with the NEW decoders

Open a fresh DETS file at a *different* path with the new decoders, then
insert the transformed entries. Using a separate path means a crash
during this step leaves the original file untouched.

```gleam
let assert Ok(new_table) =
  set.open(
    name: "sessions_v2_migration",
    path: "sessions.new.dets",
    base_directory: "/app/data",
    key: decode.string,
    value: new_value_decoder(),
  )
let assert Ok(Nil) = set.insert_list(into: new_table, entries: new_entries)
let assert Ok(Nil) = set.close(new_table)
```

### 5. Atomically replace the OLD file with the NEW one

Use a POSIX rename so the swap is atomic: any process that next opens
the live path sees either the old file or the new file, never a
half-written one.

```gleam
let assert Ok(Nil) =
  simplifile.rename(
    "/app/data/sessions.new.dets",
    "/app/data/sessions.dets",
  )
```

The rename must happen on the same filesystem to be atomic.

### 6. Reopen normally with the NEW decoders

The migration is complete. Open the live path the way the rest of your
app expects:

```gleam
let assert Ok(table) =
  set.open(
    name: "sessions",
    path: "sessions.dets",
    base_directory: "/app/data",
    key: decode.string,
    value: new_value_decoder(),
  )
```

## Frequently asked details

### Does the new file need to live at the same path as the old one?

No, but keeping the same path avoids changing callers. Each open gets
a unique internal DETS reference and exclusively reserves its canonical
path until close or owner-exit cleanup. If you keep the new file at a
different path, update every `open()` call site that referenced the old path.

### Should I delete the old file first?

No — that would create a window where the data doesn't exist on disk.
The point of the temp-file + rename pattern is that the live path
*always* points at a complete, valid DETS file: either the old one or
the new one.

### How do I call `dets:open_file` directly from Gleam?

For a file that shelf wrote, you don't need to. shelf's `open()` already
wraps `dets:open_file` and adds decoder-validated loading on top, so use
shelf with two different decoders (one per version).

The exception is a file written by other Erlang or Elixir code with records
larger than `#(key, value)`. shelf rejects those records before decoding, so
use native DETS tools to rewrite each one as `#(key, value)` at a new path
first. Keep the original file until you verify the result.

### Are there cleanup steps after the rename?

If the migration succeeded, the old DETS file no longer exists (the
rename overwrote it) and nothing further is required. If the migration
fails partway, delete the temp `*.new.dets` file before retrying so the
next attempt starts from a clean slate. Close each shelf table before
replacing its file; close releases its path reservation. On owner exit,
the reservation is released only after native DETS finishes closing.

### What about a "migration table" pattern?

The procedure above effectively *is* the temporary-table pattern: the
table opened in step 4 is a one-shot migration table that exists only
for the duration of the rewrite. There is no separate API for it.
