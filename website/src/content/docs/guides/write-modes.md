---
title: Write Modes
description: Choose between WriteBack and WriteThrough persistence strategies.
---

Choose when your writes reach DETS: save a batch with WriteBack, or send
each change to DETS with WriteThrough. Both modes serve reads from ETS,
and all three table types support both. You choose the mode when you open
the table.

## WriteBack (Default)

In WriteBack mode, writes go to ETS only. Call `save()` to snapshot the
changes to DETS. Successful close also saves the table.

```gleam
import gleam/dynamic/decode
import shelf/set

let assert Ok(table) =
  set.open(name: "sessions", path: "data/sessions.dets", base_directory: "/app/data", key: decode.string, value: decode.string)

// Fast writes — ETS only
let assert Ok(Nil) = set.insert(into: table, key: "user:1", value: session_1)
let assert Ok(Nil) = set.insert(into: table, key: "user:2", value: session_2)

// Persist to disk when ready
let assert Ok(Nil) = set.save(table)
```

**Best for**: High-throughput writes where you can tolerate some data loss on crash.

:::caution[Data loss on crash]
In WriteBack mode, data written since the last `save()` is lost if the process crashes. Design your save schedule based on your durability needs — e.g., periodic timer, after every N writes, or at clean shutdown.
:::

### Discarding Unsaved Changes

Use `reload()` to discard unsaved ETS changes and restore from the last DETS snapshot:

```gleam
let assert Ok(Nil) = set.insert(into: table, key: "temp", value: "data")
// Changed our mind — discard unsaved changes
let assert Ok(Nil) = set.reload(table)
// "temp" key no longer exists
```

## WriteThrough

In WriteThrough mode, writes go to DETS first, then ETS. Counters are the
exception: they increment ETS first and roll back if the DETS write fails.

```gleam
import gleam/dynamic/decode
import shelf
import shelf/set

let config =
  shelf.config(name: "accounts", path: "data/accounts.dets", base_directory: "/app/data")
  |> shelf.write_mode(shelf.WriteThrough)

let assert Ok(table) = set.open_config(config: config, key: decode.string, value: decode.string)

// This writes to both ETS and DETS
let assert Ok(Nil) = set.insert(into: table, key: "acct:1", value: account)
```

Use this mode when you want each change handed to DETS before the operation
returns, without saving a full-table snapshot.

### Public WriteThrough coordination

Access mode is separate from write mode. Protected is the default and
restricts writes to the owner. To allow other processes to write:

```gleam
let config =
  shelf.config("shared", "shared.dets", base_directory: "/app/data")
  |> shelf.access_mode(shelf.Public)
  |> shelf.write_mode(shelf.WriteThrough)
```

Open it with `set.open_config`, `bag.open_config`, or
`duplicate_bag.open_config`. Public WriteThrough uses `Serialized`
coordination by default: a local queue admits one complete mutation at a
time, including `insert_new` checks and counter persistence or rollback.
Owner save, reload, sync, and close use the same queue. Readers do not
wait: they can see a counter increment before rollback, or part of a
multi-key update or reload. If a read needs a consistent view, route it
and the entire update through the same process or application lock.

A reload holds its place in the queue while it runs your decoders. A decoder
can read or sync the table, but trying to write, save, reload, or close the
same table returns `Error(ErlangError(...))`. Do not wait for a worker that
needs the queue: it cannot proceed until the decoder returns.

If your application already coordinates all mutations and lifecycle calls,
you can skip this queue:

```gleam
let config =
  config
  |> shelf.write_through_concurrency(shelf.CallerManaged)
```

With CallerManaged, overlapping operations can update ETS and DETS in
different orders. Native ETS atomicity does not protect the paired writes.
The setting has no effect on Protected or WriteBack tables; Public WriteBack
keeps direct ETS writes, and writers must stop before save, reload, or close.

Neither option makes paired writes crash-atomic. If a writer exits between
the DETS and ETS updates, stop writers and have the owner reload from DETS
before resuming. Direct native ETS/DETS calls bypass Shelf's coordination.

### Flush DETS buffers and account for crash limits

After a WriteThrough write, the data has been handed to DETS but may still
be in DETS's in-memory write buffer. Call `sync()` to flush pending writes
and synchronize file data when DETS is dirty:

```gleam
let assert Ok(Nil) = set.insert(into: table, key: "critical", value: value)
let assert Ok(Nil) = set.sync(table)
```

For a dirty disk-backed table, `dets:sync/1` calls `file:sync/1`. DETS can
skip this step for an already-saved table. Shelf does not synchronize
directory entries after file creation or rename, so this is not a full
power-loss guarantee. See the
[Durability story](/advanced/persistence-operations/#durability-story).

Each failure removes one more layer. If the owner exits, ETS goes with it,
but the guardian closes DETS, so WriteThrough changes stay in the file. If
the VM crashes, the guardian cannot run, and writes still in the DETS buffer
can be lost. File-data synchronization alone does not guarantee durability
across OS crash or power loss: Shelf does not synchronize directory entries
after file creation or rename. If your application needs full durability
across those failures, choose another store.

## Comparison

| | WriteBack | WriteThrough |
|---|-----------|-------------|
| Write speed | Fast (ETS only) | Slower (ETS + DETS) |
| On owner-process exit | Unsaved ETS changes are lost | Changes have reached DETS; cleanup closes the file |
| On VM crash | Unsaved ETS changes are lost | Buffered DETS writes may be lost |
| OS crash / power-loss guarantees | Not provided | Not provided |
| When to persist | `save()` or successful close | Each write reaches DETS; `sync()` flushes its buffer |
| `reload()` useful? | Yes — discards unsaved changes | Can restore ETS after an interrupted paired write |
| Best for | Caches, sessions, high-throughput | Accounts, config, audit logs |
