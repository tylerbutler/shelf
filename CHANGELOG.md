# Changelog

## v1.2.1 - 2026-12-11

#### Fixed

##### Classify DETS 2 GB limit errors as FileSizeLimitExceeded, report save filesystem failures as FileError, and make WriteThrough update_counter and insert_new write DETS first.
##### Release the open lock and reservations when open or save recovery raises.

Unexpected exceptions during native table opening or save recovery now
close DETS handles, remove registry entries, and release the node-local
open lock instead of deadlocking later opens.
##### Return valid, bounded UTF-8 strings for Erlang and panic errors.

Error formatting now encodes non-ASCII paths as valid UTF-8 and caps
formatted Erlang terms at 4096 characters. Also marks
`shelf/internal.rescue` as `@internal`.
##### Unfix and unlink DETS tables when reload fails.

Failed reloads from decode errors or decoder crashes now release
`dets:safe_fixtable` and unlink the owner process from the DETS worker.

## v1.2.0 - 2026-12-03

#### Added

##### Configured table scopes support custom settings and application errors.

Use `with_table_config` in `shelf/set`, `shelf/bag`, or `shelf/duplicate_bag`
to open a table with a `Config` and close it after the callback. Scopes
support WriteThrough, Public access, and the configured write coordination.
Existing `with_table` signatures and defaults are unchanged.

On serialized Public WriteThrough tables, writes queued behind the final
close return `TableClosed` without changing the file, even if the save
fails. For Public WriteBack or caller-managed Public WriteThrough, stop
writers before the callback returns.

The `map_error` callback converts open errors, close errors, and rescued
callback panics to your application's error type. Callback errors take
precedence over close errors. For callback and close failures, the table is
released before error mapping. If the final save fails, the scope releases
the table and discards unsaved changes; use explicit `open_config` and
`close` calls when you need to retain the handle and retry.
##### Public tables support cross-process writes with configurable WriteThrough coordination.

Use `shelf.access_mode(shelf.Public)` with `open_config` for sets, bags, and
duplicate bags. Protected remains the default. Public WriteThrough queues
complete mutations and owner lifecycle operations on the local node;
`shelf.write_through_concurrency(shelf.CallerManaged)` lets applications
supply their own coordination. Lifecycle operations remain owner-only, and
WriteBack keeps direct ETS writes. Serialization does not make paired
ETS/DETS writes crash-atomic. Reload decoders must not modify the table
or wait for another writer. Handles opened with Shelf 1.1.4 remain usable
after a live upgrade.

#### Fixed

##### Open error messages identify the table that failed.

When opening a table returns `InvalidPath`, `FileError`, or `ErlangError`,
the message includes the configured table name and the original reason.
This helps identify the failed table when an application opens several
tables. Error variants and reasons are preserved; other error variants
remain unchanged.

## v1.1.4 - 2026-11-23

#### Fixed

##### Interrupted save directories can be removed with explicit cleanup.

Use `shelf.cleanup_snapshot(directory:, base_directory:)` to remove one abandoned snapshot directory, including DETS sidecars and recognized sorter files. The function rejects links and unknown entries before deletion. Confirm abandonment and stop all writers first; Shelf does not probe OS processes or scan sibling directories.

## v1.1.3 - 2026-11-17

#### Fixed

##### Preserve `fold` callback exceptions for all three table types. ([#109](https://github.com/tylerbutler/shelf/pull/109))

Callback exceptions propagate with their original Erlang class, reason, and stack trace, even if the callback closes the table. If you relied on conversion to `ShelfError`, handle expected failures in the callback or at your application's exception boundary. Closed-table traversal still returns `TableClosed`; `with_table` rescue behavior is unchanged.
##### Preserve POSIX file modes, owner, and group during `save()` and `close()`. ([#114](https://github.com/tylerbutler/shelf/pull/114))

If Shelf cannot preserve this metadata, the operation returns `FileError` before replacing the original file. Applications must handle this error, including when the process cannot restore the existing owner or group.

ACLs, extended attributes (including security labels), and file flags remain unsupported and can be lost during replacement.
##### Prevent concurrent opens within one VM through hard links and filesystem-supported case or Unicode aliases. ([#112](https://github.com/tylerbutler/shelf/pull/112))

A second open returns `NameConflict`, including during save. Opening now requires reliable device and nonzero inode values; otherwise it returns `FileError`. Use a filesystem that provides these values and trusted directories. Reservations do not provide cross-VM file locks.

Save replaces the file at the original path. Other hard links retain the old file and can then open as separate tables.
##### Reject DETS records that are not two-element key-value tuples on `open()` or `reload()`. ([#110](https://github.com/tylerbutler/shelf/pull/110))

Return `TypeMismatch` before decoding instead of discarding extra fields. A failed open preserves stored records; a failed reload leaves live ETS contents unchanged.

Use native DETS tools to migrate larger records to `#(key, value)` at a new path. Keep required extra fields inside the key or value, and retain the original file until you verify the migrated data.
##### Return `FileError` with native detail for a DETS table-kind mismatch. ([#108](https://github.com/tylerbutler/shelf/pull/108))

Handle an incompatible table kind as `FileError` and reopen with the file's original table kind. No data migration is needed. Decoder validation failures still return `TypeMismatch`.

## v1.1.2 - 2026-11-14

#### Changed

##### Inspect Shelf's dependency versions and declared licences with the reproducible CycloneDX software bill of materials (SBOM) included in Hex packages and available from GitHub Releases.

## v1.1.1 - 2026-11-08

#### Fixed

##### Accept the filesystem root as a base directory.
##### Keep database path reservations exclusive and safe across owner exits.
##### Preserve Unicode database filenames and directories.
##### Reject non-owner and closed-handle writes before changing persistent data.
##### Return WriteThrough storage errors without crashing the owner.
##### Save snapshots without overwriting unrelated temporary files.

#### Performance

##### Reduce peak memory during table reloads.

#### Security

##### Reject database paths that escape the base directory through symbolic links.

## v1.1.0 - 2026-10-18

#### Added

##### Add full names for persistent table types
Use `PersistentSet`, `PersistentBag`, and `PersistentDuplicateBag`. Existing
`PSet`, `PBag`, and `PDuplicateBag` names remain supported as library type aliases.
##### Require Gleam 1.14 or later
Upgrade to Gleam 1.14 or later to use this release.

#### Fixed

##### Release scoped tables after a failed final save
`with_table` releases remaining table resources when close fails and preserves
callback-error precedence. Explicit `close` still supports retrying a failed
save. Save recovery no longer leaves an extra DETS open reference.

## v1.0.1 - 2026-05-02


#### Changed

##### Use named arguments consistently in documentation examples (#62)

README examples, website guides, and public source docs now show the same named-argument call style for table operations so generated package docs match the recommended usage.

## v1.0.0 - 2026-04-11


#### Breaking

##### ETS tables no longer use named_table

Multiple tables with the same name can now coexist since ETS tables use anonymous references. The NameConflict error now only applies to DETS file path conflicts.

##### open(), with_table(), and config() now require a base_directory parameter

All table-opening functions now take a base_directory argument that restricts where DETS files can be created. Update calls from e.g. set.open(name: "t", path: "data/t.dets", ...) to set.open(name: "t", path: "t.dets", base_directory: "data", ...).

##### Require decoders on open for runtime type safety

All `open` and `open_config` functions now require `key` and `value` decoder arguments. When a table is opened, every entry loaded from the DETS file on disk is validated through these decoders before being inserted into ETS. Entries that fail validation cause the open to fail with `TypeMismatch`.

This catches type mismatches at the persistence boundary — for example, if application code changes the value type from `String` to `Int` but the DETS file still contains old `String` values, the mismatch is caught immediately on open rather than causing runtime errors later.

**Before:**
```gleam
let assert Ok(table) = set.open(name: "cache", path: "data/cache.dets")
```

**After:**
```gleam
import gleam/dynamic/decode

let assert Ok(table) =
  set.open(name: "cache", path: "data/cache.dets",
    key: decode.string, value: decode.int)
```

The `open_config` variant accepts a `Config` for additional options like write mode:
```gleam
let config =
  shelf.config(name: "cache", path: "data/cache.dets",
    base_directory: "/app/data")
  |> shelf.write_mode(shelf.WriteThrough)
let assert Ok(table) =
  set.open_config(config: config, key: decode.string, value: decode.int)
```


#### Added

##### Add InvalidPath error variant

New ShelfError variant returned when a DETS file path escapes the base directory, contains null bytes, or is otherwise unsafe.

##### Add NotOwner error variant to ShelfError

Non-owner processes that attempt writes or lifecycle operations now
receive a clear NotOwner error instead of the misleading TableClosed.
Reads (lookup, member, to_list, fold, size) continue to work from
any process.


#### Changed

##### NameConflict error docs clarified as DETS file conflict, not table name conflict


#### Fixed

##### Fix atom exhaustion vulnerability

ETS tables now use anonymous references instead of named tables, and DETS atoms are bounded via a hash-based pool (65K max). Dynamic table creation no longer risks crashing the VM.

##### Fix delete_object documentation for set tables

The docs incorrectly stated that the value parameter is "ignored" for set tables. In reality, delete_object performs an atomic Compare-and-Delete — the entry is only deleted if both key and value match.

##### Fix data loss risk on save

save() now uses an atomic strategy: data is written to a temporary file first, then atomically renamed over the original. A crash mid-save no longer risks leaving the DETS file empty or corrupted.

##### Fix resource leak when opening tables with invalid DETS data

If decoder validation failed during `open` or `open_config`, the DETS file handle was left open. Both ETS and DETS resources are now properly cleaned up on any open failure.

##### Fix with_table leaking table handle on callback panic

`with_table` now wraps the callback in a rescue handler. If the callback panics, the table is still properly closed and an `ErlangError` is returned instead of crashing the caller.

##### Fix close leak and size returning undefined for empty tables

`close` previously ignored its own save error, silently leaking the DETS handle. `size` returned `undefined` instead of `0` for empty tables. ETS tables are now created as `protected` instead of `public` to prevent external mutation.

##### Cleanly close DETS files if the owning process crashes

Added process monitors to ensure file descriptors do not leak if the owner goes down.

##### Prevent VM crashes due to atom table exhaustion during saves

Removed dynamic atom generation during `save/2` temporary DETS creation.

##### Correctly classify non-owner ETS write errors

Previously all ETS badarg errors were mapped to TableClosed, making
ownership violations indistinguishable from closed tables. The FFI
now checks ets:info(Ets, owner) to return the appropriate error.

##### close() now preserves state for retryable save failures while still returning TableClosed consistently and releasing resources for terminal close errors

##### WriteThrough mode now writes DETS before ETS, preventing inconsistency when DETS operations fail; update_counter rolls back ETS on DETS failure

##### reload() no longer partially loads data on decode failure; original ETS data is preserved on error using a scratch table swap

##### with_table now preserves panic crash detail instead of returning generic 'Callback panicked'; cleanup/3 no longer swallows all errors; with_table extracted to shared helper eliminating duplication across set/bag/duplicate_bag

##### DETS atom registry now owned by a dedicated long-lived process (survives caller death); collision attempts capped at 100 to keep atom creation bounded


#### Performance

##### Streaming DETS loader reduces peak memory from ~3x to ~1x

Opening tables with existing DETS data now uses dets:foldl to validate and insert entries one at a time, instead of materializing the entire DETS contents into a Gleam list first. This significantly reduces memory pressure for large tables.

##### Streaming DETS loader reduces peak memory from ~3x to ~1x

Replace the bulk validate_and_load approach (materializes all DETS entries into a Gleam list before decoding) with stream_validate_and_load backed by dets:foldl in the FFI. Entries are decoded and inserted into ETS one at a time, avoiding the intermediate list allocation.

##### Reduce table lock contention during concurrent operations

Added `{read_concurrency, true}` and `{write_concurrency, true}` flags to internal registry and user ETS tables.

##### Increase initial table loading speed by batching FFI inserts

`open_no_load/3` batch processes 5,000 entries at a time via `dets:foldl` directly into ETS rather than row-by-row boundary crossing.


#### Security

##### Add path traversal protection for DETS file paths

All open functions now require a base_directory parameter. DETS file paths are validated to ensure they resolve within the base directory. Paths containing ".." traversal or null bytes are rejected with the new InvalidPath error.

##### Prevent atom exhaustion from user-provided table names

ETS table creation no longer converts user-provided `Config.name` values to atoms. Previously, each distinct name created a permanent atom via `binary_to_atom`, which could exhaust the VM atom table in dynamic or multi-tenant workloads. The `name` field is now a diagnostic label only.

## v0.1.0 - 2026-03-08

Initial release.
