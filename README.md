# shelf

[![Package Version](https://img.shields.io/hexpm/v/shelf)](https://hex.pm/packages/shelf)
[![Hex Docs](https://img.shields.io/badge/hex-docs-ffaff3)](https://hexdocs.pm/shelf/)

Persistent ETS tables backed by DETS for Gleam on the BEAM.

Shelf combines in-memory ETS tables with DETS files through a type-safe Gleam API.
Reads use ETS. By default, you save changes with `save()` or on successful close;
WriteThrough updates both stores before returning success. When you reopen a
table, your decoders validate the saved data before loading it into memory.

Use Shelf for local persistence when your data fits in memory and each DETS file
stays below 2 GB. By default, one process handles writes; other processes
can read it. Public tables also allow cross-process writes.
Shelf does not provide transactions, replication, or durability
guarantees against OS crashes and power loss.

## Quick Start

```sh
gleam add shelf
mkdir -p /tmp/shelf-quick-start
```

Use this example in your application's main module, then run `gleam run`:

```gleam
import gleam/dynamic/decode
import gleam/io
import shelf/set

pub fn main() -> Nil {
  let assert Ok(table) =
    set.open(
      name: "users",
      path: "users.dets",
      base_directory: "/tmp/shelf-quick-start",
      key: decode.string,
      value: decode.int,
    )

  let assert Ok(Nil) = set.insert(into: table, key: "alice", value: 42)
  let assert Ok(Nil) = set.insert(into: table, key: "bob", value: 99)
  let assert Ok(42) = set.lookup(from: table, key: "alice")

  let assert Ok(Nil) = set.save(table)
  let assert Ok(Nil) = set.close(table)

  // Reopen and read saved values without inserting them again.
  let assert Ok(reopened) =
    set.open(
      name: "users",
      path: "users.dets",
      base_directory: "/tmp/shelf-quick-start",
      key: decode.string,
      value: decode.int,
    )
  let assert Ok(42) = set.lookup(from: reopened, key: "alice")
  let assert Ok(99) = set.lookup(from: reopened, key: "bob")
  let assert Ok(Nil) = set.close(reopened)
  io.println("Saved users loaded from DETS.")
}
```

The second table loads the saved values from DETS into fresh ETS storage.
The [website quick start](https://shelf.tylerbutler.com/quick-start/) also shows
how to check them in a separate application run.

## How It Works

```
┌─────────────────────────────────────┐
│           Your Application          │
├─────────────────────────────────────┤
│         shelf (this library)        │
├──────────────────┬──────────────────┤
│    ETS (memory)  │   DETS (disk)    │
│  • μs reads      │  • persistence   │
│  • μs writes     │  • survives      │
│  • in-process    │    restarts      │
└──────────────────┴──────────────────┘
```

Every table follows the same life: you open it, your decoders check the
saved data, you read and write through ETS, and you save the changes to
DETS. The sections below follow that order.

## Open: Choose a Table Type

Each table type has its own module and opaque handle: `PersistentSet(k, v)`,
`PersistentBag(k, v)`, or `PersistentDuplicateBag(k, v)`. They differ in
what happens when you insert a second value for the same key.

### Set — unique keys

```gleam
import shelf
import shelf/set

let assert Ok(table) =
  set.open(name: "cache", path: "cache.dets",
    base_directory: "/app/data",
    key: decode.string, value: decode.string)
let assert Ok(Nil) = set.insert(into: table, key: "key", value: "value")       // overwrites if exists
let assert Error(shelf.KeyAlreadyPresent) = set.insert_new(into: table, key: "key", value: "value2")
let assert Ok("value") = set.lookup(from: table, key: "key")
let assert Ok(True) = set.member(of: table, key: "key")      // check existence
```

Sets also support atomic integer counters with `update_counter`.

### Bag — multiple distinct values per key

```gleam
import shelf/bag

let assert Ok(table) =
  bag.open(name: "tags", path: "tags.dets",
    base_directory: "/app/data",
    key: decode.string, value: decode.string)
let assert Ok(Nil) = bag.insert(into: table, key: "color", value: "red")
let assert Ok(Nil) = bag.insert(into: table, key: "color", value: "blue")
let assert Ok(Nil) = bag.insert(into: table, key: "color", value: "red")    // ignored (duplicate)
let assert Ok(["red", "blue"]) = bag.lookup(from: table, key: "color")
```

### Duplicate Bag — duplicates allowed

```gleam
import shelf/duplicate_bag

let assert Ok(table) =
  duplicate_bag.open(name: "events", path: "events.dets",
    base_directory: "/app/data",
    key: decode.string, value: decode.string)
let assert Ok(Nil) = duplicate_bag.insert(into: table, key: "click", value: "btn")
let assert Ok(Nil) = duplicate_bag.insert(into: table, key: "click", value: "btn")  // kept!
let assert Ok(["btn", "btn"]) = duplicate_bag.lookup(from: table, key: "click")
```

For batch inserts, deletes, folds, counters, and a full comparison of the
operations each type supports, see
[Common Patterns](https://shelf.tylerbutler.com/guides/common-patterns/).

## Load: Decoders Check Saved Data

A DETS file can outlive the code that wrote it. When you open a table,
Shelf passes every saved key and value through your `gleam/dynamic/decode`
decoders before it loads them into ETS. If a value does not match the types
your code expects now, `open()` returns `Error(TypeMismatch(...))` instead of
a table with bad data in it. `reload()` runs the same checks.

After loading, Gleam's type system keeps the table correct, so `save()`
needs no decoders and uses Erlang's bulk `ets:to_dets/2` transfer.

Shelf always writes records as `#(key, value)`. A DETS file written by other
Erlang or Elixir code can hold larger records, so Shelf rejects any record
with extra fields with `TypeMismatch` before it runs your decoders. A failed
open preserves the stored records, and a failed reload leaves the live ETS
contents unchanged.

> **Performance note**: The load streams entries through `dets:foldl`,
> validates each entry, and inserts batches into ETS. Reload also keeps a
> scratch table and needs transfer memory. See
> [Memory cost on open and reload](https://shelf.tylerbutler.com/advanced/persistence-operations/#memory-cost-on-open-and-reload).

### Schema Migration

When you change the key or value types between application versions, the
saved data fails the new decoders. You have two choices:

1. **Delete and rebuild**: Delete the DETS file and repopulate it from your source of truth.
2. **Run a migration**: Open the old file with the *old* decoders as a temporary shelf table, transform the entries, write them to a temporary path with the *new* decoders, then atomically `rename` the new file over the old one and reopen.

For a file with larger records from other Erlang or Elixir code, first use
native DETS tools to rewrite each record as `#(key, value)` at a new path.
Keep every required field inside the key or value, because Shelf does not
discard extra fields. Keep the original file until you verify the result.

The website documents the procedure at [Schema Migration](https://shelf.tylerbutler.com/advanced/schema-migration/).
Run the example in [`examples/src/shelf_examples/schema_migration.gleam`](examples/src/shelf_examples/schema_migration.gleam).

## Write: Choose When Changes Reach DETS

Reads always use ETS. The write mode decides when a change also reaches DETS:

| Write Mode | Behavior | Use Case |
|-----------|----------|----------|
| `WriteBack` (default) | ETS only; call `save()` to persist | High-throughput, periodic snapshots |
| `WriteThrough` | Both stores on each write; counters update ETS first | Persist each change without a full snapshot |

### WriteBack (default)

Writes go to ETS only, and you decide when to persist them:

```gleam
let assert Ok(table) =
  set.open(name: "sessions", path: "data/sessions.dets",
    base_directory: "/app/data",
    key: decode.string, value: session_decoder)

// These are ETS-only (fast)
let assert Ok(Nil) = set.insert(into: table, key: "user:123", value: session)
let assert Ok(Nil) = set.insert(into: table, key: "user:456", value: session)

// Persist when ready (e.g., on a timer, after N writes)
let assert Ok(Nil) = set.save(table)

// Undo unsaved changes
let assert Ok(Nil) = set.reload(table)
```

The price of that speed is that a crash loses every write since the last
`save()`. Choose a save schedule that matches how much you can lose: a
periodic timer, every N writes, or clean shutdown.

### WriteThrough

Writes go to DETS before ETS, except counters, which increment ETS first.
A reader can see an increment that is later rolled back if DETS fails.

```gleam
let config =
  shelf.config(name: "accounts", path: "data/accounts.dets",
    base_directory: "/app/data")
  |> shelf.write_mode(shelf.WriteThrough)

let assert Ok(table) =
  set.open_config(config: config,
    key: decode.string, value: account_decoder)

// This writes to both ETS and DETS
let assert Ok(Nil) = set.insert(into: table, key: "acct:789", value: account)
```

DETS can still hold these writes in its own memory buffer. Call `sync()` to
flush that buffer to the file. See [Durability](#durability) for what each
mode does and does not protect against.

## Save and Close

Four calls move data between ETS and DETS:

| Function | Behavior |
|----------|----------|
| `save(table)` | Atomic snapshot ETS → DETS (writes to temp file, then renames for crash safety) |
| `reload(table)` | Discard ETS, reload from DETS |
| `sync(table)` | Flush DETS writes and synchronize dirty file data |
| `close(table)` | Save + close DETS + delete ETS |

`save()` and `sync()` solve different problems. In WriteBack, `save()`
copies ETS into a temporary DETS file and renames it over the database, so
the file holds either the old snapshot or the new one. In WriteThrough, the
changes are already in DETS, and `sync()` flushes DETS writes and calls
`file:sync/1` when saving a dirty disk-backed table. DETS can skip file
synchronization for an already-saved table. Neither operation synchronizes
directory entries after file creation or rename.

Use `with_table` to make sure a table is always closed:

```gleam
use table <- set.with_table("cache", "data/cache.dets",
  base_directory: "/app/data",
  key: decode.string, value: decode.string)
set.insert(into: table, key: "key", value: "value")
// table is auto-closed when the callback returns
```

If the final save fails, `with_table` releases the table and returns an
error, and the unsaved changes are lost. A callback error takes precedence
over a close error. When you need to keep the handle and retry a failed
save, call `close()` yourself.

Use `with_table_config` to select WriteThrough or return your application's
error type:

```gleam
import gleam/result

pub type AppError {
  StorageError(shelf.ShelfError)
}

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
```

`map_error` handles open errors, close errors, and rescued callback panics.
Map storage errors inside your callback with `result.map_error`. A callback
error takes precedence over a close error. Both bag modules provide the same
helper. To keep `ShelfError`, pass `map_error: fn(error) { error }`.

The scope closes as soon as the callback returns. With Public WriteBack
or Public WriteThrough using `CallerManaged`, stop new writes and wait for
active writers before returning. With serialized Public WriteThrough, a
write queued after the close returns `Error(TableClosed)`.

### File metadata

Because `save()` replaces the file, it must carry the file's access controls
across. On POSIX filesystems, `save()` and `close()` preserve the mode, owner
(uid), and group (gid), and check them before the replacement. If a metadata
step fails, Shelf keeps the original file and returns an error. ACLs,
extended attributes, and file flags are not preserved; see
[file access controls](https://shelf.tylerbutler.com/advanced/persistence-operations/#file-access-controls)
before you rely on them.

### Leftovers after a VM crash

If the VM crashes during a save, it can leave a `.shelf-save-<pid>-<counter>`
directory beside the database. Shelf does not scan for these directories,
because another VM can still be writing them. After you confirm abandonment
and stop all writers, use `shelf.cleanup_snapshot(directory:, base_directory:)`
to remove one exact directory, including DETS sidecars and sorter files.
The function checks all entries before deletion and rejects links, nested
directories, and unknown files. Follow the
[manual cleanup procedure](https://shelf.tylerbutler.com/advanced/persistence-operations/#manual-cleanup-after-a-vm-crash),
and leave any directory whose owner you cannot confirm.

### Durability

Each failure removes one more layer of protection. If the owner process
exits, its ETS table goes with it: WriteBack loses unsaved changes, and
WriteThrough changes stay in DETS. If the VM crashes, writes still in the
DETS buffer can also be lost. `sync()` synchronizes dirty file data, but
Shelf does not synchronize directory entries after file creation or rename.
It does not guarantee full durability across OS crash or power loss.
If your application needs that guarantee, choose another store. The
[Durability story](https://shelf.tylerbutler.com/advanced/persistence-operations/#durability-story)
gives the exact guarantee of each call.

## Process Ownership

The process that calls `open()` owns the table. By default (`Protected`),
any process can read it, but only the owner can write. Use `Public` with
`open_config` to allow cross-process writes:

```gleam
let config =
  shelf.config("shared", "shared.dets", base_directory: "/app/data")
  |> shelf.access_mode(shelf.Public)
  |> shelf.write_mode(shelf.WriteThrough)

let assert Ok(table) = set.open_config(config, decode.string, decode.int)
```

Public WriteThrough serializes complete mutations per table by default.
Owner lifecycle calls (`save`, `reload`, `sync`, `close`) use the same queue,
but remain owner-only; other processes get `Error(NotOwner)`.
Reads remain direct ETS reads.

Tables opened with Shelf 1.1.4 stay Protected and keep working after a live
upgrade. To switch one to Public, have the owner close it, reopen it with a
new config, and give callers the new handle.

To supply your own coordination, select
`shelf.write_through_concurrency(shelf.CallerManaged)`. Your application must
then prevent overlapping mutations and lifecycle calls, or ETS and DETS can
disagree. This setting has no effect on Protected or WriteBack tables.
Public WriteBack uses native ETS concurrency; stop writers before saving,
reloading, or closing.

The owner's life decides the table's life. If the owner crashes, ETS deletes
the table and unsaved data is lost, but the DETS file stays, and the next
`open()` loads it again.

Serialization orders Shelf operations; it does not make paired ETS/DETS
writes crash-atomic. If a writer exits between the two updates, they can
disagree; after stopping writers, the owner can reload from DETS.
Readers can still see partial multi-key changes or reloads. If a reader needs
a consistent view, send both the read and the **whole** multi-key update
through one process, or use one application lock for both.

The website covers the details at
[Process Ownership](https://shelf.tylerbutler.com/advanced/limitations/#process-ownership).

## Decoder contract

Shelf stores native Gleam values, not JSON. For each key and value you
insert, its decoder must return that same value from its stored
representation without changes.
Shelf uses decoder output when it loads data. A decoder that transforms
values can change them on reload or reopening; a JSON decoder can reject
the native values that shelf saved.

For records, check the constructor tag and exact tuple size, not just the
fields starting at index 1. Otherwise a legacy record with extra fields
can pass decoding and lose those fields on close. See the
[custom-record example](https://shelf.tylerbutler.com/advanced/schema-migration/#decoder-round-trips)
and the runnable
[`safe_resource` example](examples/src/shelf_examples/safe_resource.gleam).
Shelf does not run decoders on writes or enforce the round-trip rule.
Use a separate migration to change stored values.

## Error Handling

Table operations return `Result(value, ShelfError)` for storage failures.
`with_table_config` maps scope failures to your application's error type.
Exceptions raised by a `fold` callback propagate to the caller; they are not
converted to `ShelfError`.

On an open failure, shelf includes the table's `name` in `InvalidPath`,
`FileError`, and `ErlangError` messages. It preserves the error variant and
the original reason. Other error variants do not include the name.

```gleam
case set.open(name: "cache", path: "data/cache.dets",
  base_directory: "/app/data",
  key: decode.string, value: decode.string)
{
  Ok(table) -> use_table(table)
  Error(shelf.TypeMismatch(_errors)) -> io.println("DETS data doesn't match expected types!")
  Error(shelf.NameConflict) -> io.println("DETS file already open!")
  Error(shelf.InvalidPath(message)) -> io.println("Invalid path: " <> message)
  Error(shelf.FileError(message)) -> io.println("File error: " <> message)
  Error(error) -> io.println("Unexpected: " <> string.inspect(error))
}
```

[Troubleshooting](https://shelf.tylerbutler.com/advanced/troubleshooting/)
lists every error variant and what to do about the common ones.

## Limitations

- **DETS file size**: 2 GB maximum per table
- **No ordered set**: DETS doesn't support `ordered_set`
- **Erlang only**: Requires the BEAM runtime (no JavaScript target)
- **Single node**: DETS is local to one node (use Mnesia for distribution)
- **One table per file**: Table names are only labels and need not be unique, but each database file can have one live shelf table per VM, including during save. A second open through the same path, a hard link, or a filesystem-supported case or Unicode alias returns `NameConflict`, even in the same process.
- **Registry startup**: The first open starts the reservation registry. If that caller exits, other callers can still open tables without restarting the VM. If the registry cannot start, `open()` returns `ErlangError`.
- **Filesystem identity**: Opening requires reliable device and nonzero inode values. If the filesystem cannot provide them, shelf returns `FileError` without loading entries or returning a table handle.
- **Loading large tables**: Open and reload validate DETS entries in batches. Reload also needs a scratch ETS table and transfer memory. Details and limits: [Memory cost on open and reload](https://shelf.tylerbutler.com/advanced/persistence-operations/#memory-cost-on-open-and-reload).

## Security

Shelf trusts the base directory you give it, and it stops paths from leaving
that directory. It resolves every DETS path against `base_directory`,
including symbolic links in existing directories and at the filename. A path
that escapes the resolved base returns `InvalidPath`, and so do null bytes,
link loops, and resolution errors. Aliases inside the base resolve to the
same canonical path and share one reservation. Unicode names are preserved,
and `/` is a valid base directory. Missing components can pass validation,
but opening still requires the parent directory to exist.

These checks happen once, before I/O, and inside one VM. They do not stop
another process from replacing a directory or symbolic link between
validation and I/O, they do not lock files against other VMs, and they do
not check whether a hard link points outside the base. Use a base directory
and contents that you control.

Save replaces the file at the original path. Other hard links keep pointing
to the old file, so after a successful save they name a distinct file that
can open as a separate table.

A save writes its snapshot in a private sibling directory, which it creates
exclusively on the same filesystem, then renames the DETS file over the
database. It never uses an unrelated `<database>.tmp` file, and it cleans up
only its own files. If the owner exits during save, the guardian cleans up
after temporary DETS shutdown. Only a VM crash can leave the directory behind
(see [Leftovers after a VM crash](#leftovers-after-a-vm-crash)).

## See Also

- **[bravo](https://hex.pm/packages/bravo)** — Use ETS directly when you don't need disk persistence
- **[slate](https://hex.pm/packages/slate)** — Use DETS directly when you don't need in-memory speed
- **[Erlang ETS docs](https://www.erlang.org/doc/apps/stdlib/ets.html)** — Underlying ETS documentation
- **[Erlang DETS docs](https://www.erlang.org/doc/apps/stdlib/dets.html)** — Underlying DETS documentation

## Development

Install the pinned tools with `mise install`, then use `just --list` to
find the build and test commands. See [Contributing](CONTRIBUTING.md) for
development setup, dependency audits, SBOMs, changelogs, and releases.
