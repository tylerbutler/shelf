---
title: Persistence Operations
description: Save, reload, sync, and close operations for managing data persistence.
---

shelf provides four persistence operations to control how and when data moves between memory (ETS) and disk (DETS).

## Overview

| Function | Behavior |
|----------|----------|
| `save(table)` | Atomic snapshot ETS → DETS (writes to a temp file, then renames for crash safety) |
| `reload(table)` | Discard ETS, reload from DETS |
| `sync(table)` | Flush DETS writes and synchronize dirty file data |
| `close(table)` | Save + close DETS + delete ETS |

## save

Atomically snapshots the entire ETS table into DETS, replacing all DETS contents with the current ETS state.

The save uses a temp-file-plus-rename strategy for crash safety: data is written to a temporary file first, then atomically renamed over the original DETS file. If the process is killed mid-save, the original file remains intact until the rename succeeds.

The rename is atomic only on one filesystem, so each save first creates a
private directory beside the database and writes the temporary file there.
It creates the directory exclusively and never touches an unrelated
`<database>.tmp` file. When the save succeeds or fails in a handled way, it
removes its snapshot, native sidecars, and directory. The guardian tracks the
directory too: if the owner exits during save, it waits for the temporary
DETS file to close and then cleans up. Only a VM crash leaves the directory
behind; see [Manual cleanup after a VM crash](#manual-cleanup-after-a-vm-crash).
While save closes and reopens the original DETS file, the database path stays
reserved, so no other table can open it in between.

Internally, the ETS-to-DETS copy uses `ets:to_dets/2`, which transfers entries inside the Erlang VM without materializing the table as a list.

```gleam
// After a batch of writes...
let assert Ok(Nil) = set.save(table)
```

**When to use**: In WriteBack mode, call `save()` to persist changes to disk. Common strategies:
- On a periodic timer (e.g., every 30 seconds)
- After a batch of N writes
- At application shutdown
- After critical data changes

In WriteThrough mode, each successful write has reached DETS, so you do not
need a full snapshot after every change. DETS can buffer writes; call
`sync()` after critical writes.

For exactly which on-disk layer this call advances data past, and what
guarantees it gives across crashes, see [Durability story](#durability-story).

### File access controls

On POSIX filesystems, `save()` preserves the original file's permission and
special mode bits, owner (uid), and group (gid). Shelf applies ownership to
the snapshot before the final mode, since an ownership change can clear
special mode bits. It reads back these values before replacing the original
file. If a metadata read, update, or check fails, Shelf returns an error
without replacing the original. You can correct the cause and retry with
the same table handle. `close()` uses the same save procedure.

The Erlang file metadata API does not expose ACLs, extended attributes
(including security labels), or file flags. Shelf does not copy these
controls to the replacement file. Do not rely on them to restrict access
across `save()` or `close()`. Use a restricted parent directory and POSIX
mode bits for access control.

## reload

Validates DETS entries in a scratch ETS table before discarding unsaved
changes. Validation failure leaves the live table unchanged. On success,
reload clears the live table and copies the validated entries into it.
Concurrent readers can see empty or partially reloaded contents during
this transfer; reload is not a transaction.

```gleam
// Undo unsaved changes
let assert Ok(Nil) = set.reload(table)
```

**When to use**: In WriteBack mode, use `reload()` to discard in-memory changes and revert to the last saved state. In WriteThrough mode, it can restore ETS after an interrupted paired write. Stop writers first; see [public WriteThrough coordination](/guides/write-modes/#public-writethrough-coordination).

## sync

Calls `dets:sync/1` to flush pending DETS writes. When saving a dirty
disk-backed table, DETS also calls `file:sync/1` to synchronize file data.
Use `sync()` after a critical WriteThrough write.

```gleam
let assert Ok(Nil) = set.sync(table)
```

`sync()` does not copy unsaved ETS changes into DETS. In WriteBack mode,
call `save()` to write those changes.

DETS can skip file synchronization if it has already marked the table as
saved. Calling `sync()` after `save()` is therefore not a general way to
make the snapshot rename durable. Neither call synchronizes the containing
directory after file creation or rename.

## close

Performs a final `save()`, closes the DETS file, and deletes the ETS table. The table handle must not be used after closing.

```gleam
let assert Ok(Nil) = set.close(table)
```

For guaranteed cleanup, use `with_table` instead of manual open/close:

```gleam
let assert Ok(Nil) = {
  use table <- set.with_table("cache", "data/cache.dets", base_directory: "/app/data", key: decode.string, value: decode.string)
  set.insert(into: table, key: "key", value: "value")
}
// table is automatically closed here
```

## Persistence Flow

```mermaid
%% Mermaid stacks subgraphs in reverse declaration order, so WriteThrough is
%% declared first to render WriteBack on top — matching the WriteBack-first
%% ordering every other page uses. Swapping these reverses the diagram.
flowchart LR
  subgraph wt["WriteThrough mode"]
    direction LR
    I2[insert] -->|"dets:insert"| D2[DETS]
    I2 -->|"ets:insert"| E2[ETS]
    D2 -->|"sync()"| F2[filesystem]
  end
  subgraph wb["WriteBack mode"]
    direction LR
    I1[insert] -->|write| E1[ETS]
    E1 -->|"save()"| D1[DETS]
    D1 -->|"sync()"| F1[filesystem]
  end
```

## Durability story

Data goes through several layers between an `insert()` call and physical
storage. Use this section to choose a persistence operation.

| Layer | Data location | Operation |
|-------|------------------|------------------------------------------|
| 1 | Application memory | `insert()`, `delete_*`, `update_counter` |
| 2 | ETS table | WriteBack: `save()`. WriteThrough: each write also goes to DETS |
| 3 | DETS in-memory buffer | `sync()` (open DETS) or `save()` (closes a temp DETS, which flushes) |
| 4 | File data in the OS cache | `sync()` calls `file:sync/1` when saving a dirty disk-backed DETS table |
| 5 | Directory entries after file creation or rename | Shelf does not synchronize directories |

File synchronization depends on the guarantees of the filesystem, operating
system, and storage device. It does not synchronize a separate directory
entry that creates or replaces the database path.

What the calls actually do:

- **`save()`** snapshots ETS → a *temporary* DETS file (`ets:to_dets/2`), closes
  that temp file (flushing its buffer), then atomically `file:rename/2`s it
  over the original DETS path and reopens at the original path. The rename
  replaces the path atomically on one filesystem. With writers stopped,
  readers of that path see the previous file or the completed snapshot.
  This does not guarantee durability across OS crash or power loss.
- **`sync()`** calls `dets:sync/1` on the currently open DETS. In the pinned
  OTP 29.1.2 implementation, saving a dirty disk-backed table calls
  `file:sync/1`. An already-saved table can return without that call. See
  OTP's [`sync` request](https://github.com/erlang/otp/blob/OTP-29.1.2/lib/stdlib/src/dets.erl#L2269-L2273),
  [`perform_save/2` and `ensure_written/2`](https://github.com/erlang/otp/blob/OTP-29.1.2/lib/stdlib/src/dets.erl#L2508-L2540),
  and [`dets_utils:sync/1`](https://github.com/erlang/otp/blob/OTP-29.1.2/lib/stdlib/src/dets_utils.erl#L273-L280).
  OTP 27.2.1 uses the same
  [dirty-table save path](https://github.com/erlang/otp/blob/OTP-27.2.1/lib/stdlib/src/dets.erl#L2490-L2522)
  and [`file:sync/1` call](https://github.com/erlang/otp/blob/OTP-27.2.1/lib/stdlib/src/dets_utils.erl#L266-L273).
  Shelf does not synchronize the containing directory.
- **`reload()`** replaces the ETS contents with the validated contents of the
  DETS file. It does not change durability — it changes which copy of the
  data the table reflects.
- **`close()`** performs a `save()` and then closes DETS / deletes ETS.

Practical guarantees:

| You want… | Then call |
|-----------|-----------|
| WriteBack changes safe across a process crash | `save()` |
| WriteThrough writes flushed, with file synchronization when DETS is dirty | `sync()` |
| Replace the database path with a completed snapshot | Stop writers, then `save()` |
| Full durability across OS crash or power loss | Shelf does not guarantee this. File data and directory entries after creation or rename both need synchronization, with suitable filesystem and device guarantees. |

## Memory cost on open and reload

On open, shelf uses `dets:safe_fixtable/2` to fix the table during traversal
and `dets:select/3` to start reading entries in chunks. Shelf validates each
entry with your decoders and inserts batches of 5,000 entries into ETS without
building a list of the full table.

Reload first loads a scratch ETS table while the live table remains in
memory. After validation, it clears the live table and transfers entries
from scratch. Set transfers use selection batches of 5,000 entries. Bags
and duplicate bags copy one complete key group at a time to preserve value
order and duplicates. A single large key group can still require a
full-table-sized list.

Plan for both ETS tables, transfer batches, and DETS and decoder memory
during reload. The batch size limits entry counts, not bytes; memory use
depends on the size of your values and the runtime. Reducing transfer
memory does not remove the scratch table.

Open and reload costs grow with the number and size of entries. Reads
after loading use ETS without further DETS I/O.

## Manual cleanup after a VM crash

A VM crash during `save()` or the save in `close()` can leave a
`.shelf-save-<pid>-<counter>` directory beside the database. It can contain
`snapshot.dets`, DETS sidecars such as `snapshot.dets.1`, and file_sorter
temporary files such as `fs_nonode@nohost_86491_386.17`. Leftovers can approach
the table's size, and repeated crashes can consume more disk space.

Later `open()`, `save()`, and `close()` calls do not scan for these abandoned
directories. Use `shelf.cleanup_snapshot(directory:, base_directory:)` to
remove one exact directory after you confirm abandonment and stop all
writers. The function supports existing leftovers without an owner marker.

Existing directories, including legacy leftovers, have no database or host
ownership marker. The directory name, PID, age, or expected filenames do not
prove ownership or abandonment. Another VM can still be writing a snapshot,
including for another database in the same parent directory.

1. Stop all applications and BEAM VMs that can write to the parent directory,
   including users of other databases and other hosts that share the storage.
   Prevent restarts until cleanup ends. Closing one table in one VM is not
   sufficient.
2. Confirm the intended database path and back up the database file. Do not
   replace it with a leftover `snapshot.dets`; an interrupted save can leave
   an incomplete snapshot.
3. Inspect one exact candidate directory without following symbolic links.
   Use independent records of the interrupted save to establish ownership
   of the directory and its contents. Shelf does not store that attribution.
   If you cannot establish ownership, leave the directory untouched.
4. Call `shelf.cleanup_snapshot` for that exact directory. It checks all
   entries before deletion and rejects unknown files, symbolic links, nested
   directories, and special files. It accepts regular `snapshot.dets`,
   numeric `snapshot.dets.N` sidecars, and recognized file_sorter temporary
   names. It removes those files, then the empty directory. It does not
   recurse, scan siblings, or restore the interrupted snapshot.
5. If an inspection, backup, or removal fails, stop and retain the remaining
   files. Record the exact path and error before investigating. Resume the
   applications only after cleanup ends, then verify the expected persisted
   data.

Leave unrelated files, directories, and symbolic-link targets unchanged. If
ownership remains uncertain, retain the candidate and investigate rather than
delete it to reclaim space.

```gleam
import shelf

// Run only after completing steps 1 through 3 above.
shelf.cleanup_snapshot(
  directory: ".shelf-save-86491-18",
  base_directory: "/app/data",
)
```

The cleanup call resolves the directory against `base_directory` and rejects
paths outside that base. A name, PID, or recognized file layout does not prove
abandonment; you must establish that before calling. The function does not
detect or prevent concurrent writers, and it requires trusted directories
with no concurrent path replacement.

Unsafe candidates return `InvalidPath`. Filesystem failures return
`FileError` with the failing path and operation. A removal failure can leave
part of the directory behind; correct the cause and retry that same directory.
The call does not change the committed database. If your OTP version uses
unrecognized sorter names, inspect and remove those files by hand after
confirming ownership instead of renaming them to pass the check.
