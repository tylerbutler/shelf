---
title: Troubleshooting
description: Common shelf errors and operational symptoms, with pointers to the relevant docs and source.
---

This page collects the questions that come up most often when integrating
shelf. Each entry starts from a symptom, explains its cause, and points to
the fix. The [error reference](#error-reference) at the end lists every
error variant.

When an open fails with `InvalidPath`, `FileError`, or `ErlangError`, the
message includes the table's `name` and the original reason. For example,
`Table "accounts": File not found` identifies which table failed to open.
Other error variants do not include the name.

## I'm getting `NameConflict` on `open()` — why?

`Error(NameConflict)` is returned when you try to open a DETS file that is
already reserved by another live shelf table in the same VM, even in
the same process or during save. shelf reserves both canonical paths
and filesystem identities and uses a unique Erlang term for each DETS lifetime.
This includes symbolic links within the base, hard links, and case or Unicode
aliases that your filesystem treats as the same file.

What to check:

- Are you calling `open()` twice at the same path without closing in
  between? Use `with_table` for short-lived tables.
- Did a previous owner crash? The `NameConflict` should normally clear
  after native DETS finishes closing the dead owner's file. The guardian
  releases the reservation, or a subsequent open reclaims it after
  waiting for that close to finish.
- Are two `set.open` / `bag.open` / `duplicate_bag.open` calls pointing
  at the same path with different table types? Pick one type per file.

## I'm getting `TypeMismatch` after a deploy — what now?

`Error(TypeMismatch(decode_errors))` means the decoders you passed to
`open()` rejected at least one entry already on disk. This usually
happens when the key or value type changed between application versions.

You have three realistic options:

1. **Roll back the decoder change** — confirm the data really should
   match the new shape.
2. **Delete the DETS file** — if the data is regenerable (a cache, an
   index), this is the simplest path.
3. **Run a one-time migration** that opens the old DETS file with the
   old decoders, transforms the entries, and writes them back. See
   [Schema Migration](/advanced/schema-migration/) for the full
   procedure.

The `decode_errors` value carried by `TypeMismatch` is the standard
`gleam/dynamic/decode` error list — log it to see exactly which fields
failed.

## My ETS data disappeared after a crash — is the DETS file safe?

The file stays, with everything that reached it. ETS is in-process memory,
so when the owning process exits the ETS table is deleted. The DETS file on
disk is separate and is left intact. The next `open()` call streams it back
into a fresh ETS table. What the file holds depends on your write mode.

To minimise data loss across crashes:

- In **WriteBack** mode, save() is the explicit persistence call —
  schedule it (timer, after every N writes, at clean shutdown).
- In **WriteThrough** mode, successful writes have reached DETS. Counters
  update ETS first: a reader can see an increment that is later rolled
  back if DETS fails. DETS can buffer writes; call `sync()` after critical
  writes.
  A VM crash can lose buffered writes, and Shelf does not guarantee full
  durability across OS crash or power loss. There is no fixed delay
  guarantee for writes to reach physical storage.

See the [Durability story](/advanced/persistence-operations/#durability-story)
for exactly which calls advance data past which layer.

## Can I share a table across processes?

Yes. Any process can read, and Public tables also allow cross-process writes.

shelf creates ETS tables as `protected` by default, so any process in the same node
can call read operations (`lookup`, `member`, `size`, `to_list`, `fold`)
on a table handle the owner gives them. Configure
`shelf.access_mode(shelf.Public)` with `open_config` to permit writes from
other processes. Lifecycle operations (`save`, `reload`, `sync`, `close`)
still return `Error(NotOwner)` from any process that isn't the owner.

The standard pattern is to run a single supervised actor that owns the
table and forwards mutation requests; readers consume the handle directly
without going through the actor. Public WriteThrough also supports
[serialized or caller-managed coordination](/guides/write-modes/#public-writethrough-coordination). See
[Process Ownership](/advanced/limitations/#process-ownership).

## Why is my first `open()` slow on a large table?

The DETS → ETS load decodes each entry on disk and inserts the decoded
entries into ETS in batches. With a similar cost per entry, decode work
scales with the number of entries. Insert work can grow faster than that
for a `bag`: ETS checks for duplicate key-value pairs, so many distinct
values under one key can make loading slower than the same number of
entries spread across many keys. See [Open cost for large key groups](/guides/bag-tables/#open-cost-for-large-key-groups).

Batch loading avoids a full-table list, but memory use still depends on
entry size, ETS storage, and decoder work. Reload also keeps a scratch
table until the transfer completes. See [Memory cost on open and reload](/advanced/persistence-operations/#memory-cost-on-open-and-reload).

Mitigations:

- Open large tables once at process start, not on demand.
- Keep tables narrow: prefer multiple smaller tables over one giant one
  if your access patterns allow.

## What does `Error(InvalidPath)` mean?

shelf validates every DETS file path against the `base_directory` you
pass to `open()` / `config()` to prevent path traversal. After resolving
symbolic links (including an existing leaf), paths that escape the resolved
base are rejected with `Error(InvalidPath(reason))`. Null bytes, link loops,
and filesystem resolution errors are also rejected. In-base aliases are
allowed, Unicode names are preserved, and `/` is a valid base.

Pick a base directory and contents you control. Validation does not protect
against concurrent external directory/symlink replacement between validation
and I/O. Identity reservations detect hard-link collisions within one VM,
but do not check whether a hard link points outside the base. Missing
components can pass validation, but opening still requires existing parent
directories.

## Why does `FileError` mention filesystem identity?

shelf requires reliable device and nonzero inode values before loading entries
or returning a table handle.
If your filesystem cannot provide these values, use a filesystem that can.
shelf does not fall back to path strings or case conversion, which could
allow two tables to write to the same file.

## What is `FileSizeLimitExceeded`?

DETS files are capped at **2 GB** per table — this is a DETS limit, not a
shelf one. If you hit it, partition data across multiple tables or move
to Mnesia / a real database.

## Error reference

Every shelf operation returns `Result(value, ShelfError)`. When an error is not covered above, find its cause here:

| Error | Cause |
|-------|-------|
| `NotFound` | Key doesn't exist (from `lookup`) |
| `KeyAlreadyPresent` | Key exists (from `insert_new`, set tables only) |
| `TableClosed` | Table has been closed or doesn't exist |
| `NotOwner` | The calling process is not the table owner (see [Process Ownership](/advanced/limitations/#process-ownership)) |
| `NameConflict` | A DETS file at this path is already open by another shelf table |
| `InvalidPath(String)` | File path escapes the base directory or contains unsafe characters |
| `FileError(String)` | DETS file couldn't be found, created, or opened |
| `FileSizeLimitExceeded` | DETS file exceeds the 2 GB limit |
| `TypeMismatch(List(DecodeError))` | Data loaded from DETS failed decoder validation |
| `ErlangError(String)` | Catch-all for unexpected Erlang-level errors |
