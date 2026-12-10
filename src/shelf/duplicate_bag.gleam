//// Persistent duplicate bag tables — multiple values per key, duplicates allowed.
////
//// A duplicate bag table backed by ETS (for fast reads and writes) and DETS
//// (for persistence). Multiple values can be stored per key, and identical
//// key-value pairs are preserved (unlike bag tables which deduplicate).
////
//// **Ownership**: The process that calls `open()` owns the table. Reads
//// work from any process. Writes are owner-only unless configured Public.
//// Lifecycle operations (`save`, `reload`, `sync`, `close`) remain owner-only
//// and return `Error(NotOwner)` from other processes. See `shelf.AccessMode`
//// and `shelf.WriteThroughConcurrency`.
////
//// ## Example
////
//// ```gleam
//// import gleam/dynamic/decode
//// import shelf/duplicate_bag
////
//// let assert Ok(table) =
////   duplicate_bag.open(name: "events", path: "data/events.dets",
////     base_directory: "/app/data",
////     key: decode.string, value: decode.string)
//// let assert Ok(Nil) = duplicate_bag.insert(into: table, key: "click", value: "btn_1")
//// let assert Ok(Nil) = duplicate_bag.insert(into: table, key: "click", value: "btn_1")
//// let assert Ok(["btn_1", "btn_1"]) = duplicate_bag.lookup(from: table, key: "click")
//// // values contains "btn_1" twice (order is unspecified)
//// let assert Ok(Nil) = duplicate_bag.close(table)
//// ```
////

import gleam/dynamic/decode.{type Decoder}
import gleam/result
import shelf.{type Config, type ShelfError}
import shelf/internal.{
  type DetsReference, type EtsReference, type GuardianReference,
}

/// An open persistent duplicate bag table with typed keys and values.
///
/// Reads use in-memory ETS. Writes update ETS and use DETS according to
/// the configured write mode.
///
/// The table stores the decoders that validate entries loaded from DETS.
pub opaque type PersistentDuplicateBag(k, v) {
  PersistentDuplicateBag(
    ets: EtsReference,
    dets: DetsReference,
    guardian: GuardianReference,
    strategy: internal.WriteStrategy,
    entry_decoder: Decoder(#(k, v)),
  )
}

/// Compatibility alias for `PersistentDuplicateBag`.
pub type PDuplicateBag(k, v) =
  PersistentDuplicateBag(k, v)

// ── Lifecycle ───────────────────────────────────────────────────────────

/// Open a persistent duplicate bag table with full configuration.
///
/// If the DETS file exists, its contents are loaded into a fresh ETS
/// table after validating each entry through the provided decoders.
/// If no file exists, both tables start empty.
///
/// The DETS file path is validated against the configured base directory.
///
/// Decoders must return the original key or value from its native stored
/// representation without changing it.
/// See the `shelf` module documentation for a custom-record example.
///
/// ```gleam
/// let config =
///   shelf.config(name: "events", path: "events.dets",
///     base_directory: "/app/data")
///   |> shelf.write_mode(shelf.WriteThrough)
/// let assert Ok(table) =
///   duplicate_bag.open_config(config,
///     key: decode.string, value: decode.string)
/// ```
///
pub fn open_config(
  config config: Config,
  key key_decoder: Decoder(k),
  value value_decoder: Decoder(v),
) -> Result(PersistentDuplicateBag(k, v), ShelfError) {
  use result <- result.try(internal.generic_open(
    config,
    internal.DuplicateBag,
    key_decoder,
    value_decoder,
  ))
  Ok(PersistentDuplicateBag(
    ets: result.0,
    dets: result.1,
    guardian: result.2,
    strategy: result.3,
    entry_decoder: result.4,
  ))
}

/// Open a persistent duplicate bag table with defaults (WriteBack mode).
///
/// ```gleam
/// let assert Ok(table) =
///   duplicate_bag.open(name: "events", path: "events.dets",
///     base_directory: "/app/data",
///     key: decode.string, value: decode.string)
/// ```
///
pub fn open(
  name name: String,
  path path: String,
  base_directory base_directory: String,
  key key_decoder: Decoder(k),
  value value_decoder: Decoder(v),
) -> Result(PersistentDuplicateBag(k, v), ShelfError) {
  open_config(
    config: shelf.config(name:, path:, base_directory:),
    key: key_decoder,
    value: value_decoder,
  )
}

/// Close the table, saving all data to disk. Only the owner can close it.
///
/// Shelf saves a final snapshot of ETS to DETS, closes the DETS file,
/// deletes the ETS table, and releases the path reservation.
///
/// On `Ok(Nil)`, the handle must not be used again. If the final save
/// fails with a retryable persistence error, `close()` returns
/// `Error(...)` and leaves the table open so the caller can retry.
/// If close fails terminally, shelf still releases resources and future
/// operations on the handle return `Error(TableClosed)`.
///
pub fn close(table: PersistentDuplicateBag(k, v)) -> Result(Nil, ShelfError) {
  use <- internal.with_access(table.ets, table.strategy, internal.Lifecycle)
  internal.close(table.ets, table.dets, table.guardian)
}

/// Use a table within a callback, ensuring it is closed afterward.
///
/// If the final save fails during close, `with_table` force-cleans the
/// table to release resources. If the callback succeeded, the close
/// error is returned; if both the callback and close fail, the callback
/// error is preserved.
///
/// ```gleam
/// use table <- duplicate_bag.with_table("events", "events.dets",
///   base_directory: "/app/data",
///   key: decode.string, value: decode.string)
/// duplicate_bag.insert(into: table, key: "click", value: "btn_1")
/// ```
///
pub fn with_table(
  name name: String,
  path path: String,
  base_directory base_directory: String,
  key key_decoder: Decoder(k),
  value value_decoder: Decoder(v),
  fun fun: fn(PersistentDuplicateBag(k, v)) -> Result(a, ShelfError),
) -> Result(a, ShelfError) {
  with_table_config(
    config: shelf.config(name:, path:, base_directory:),
    key: key_decoder,
    value: value_decoder,
    map_error: fn(error) { error },
    fun:,
  )
}

/// Use a configured table within a callback, then save and close it.
///
/// Supports both write modes. `map_error` converts open errors, final close
/// errors, and rescued callback panics into your application's error type.
/// Map errors from table operations inside the callback yourself.
///
/// For Public WriteBack or caller-managed Public WriteThrough, stop new
/// writes and wait for active writers before the callback returns. With
/// serialized Public WriteThrough, writes queued after close get `TableClosed`.
///
/// A callback error takes precedence over a close error. On a failed final
/// save, the table is released and unsaved changes are lost, as with
/// `with_table`. The error mapper runs after cleanup for callback and close
/// failures.
///
/// ```gleam
/// use table <- duplicate_bag.with_table_config(
///   config,
///   key: decode.string,
///   value: decode.string,
///   map_error: StorageError,
/// )
/// duplicate_bag.insert(table, "event", "click")
/// |> result.map_error(StorageError)
/// ```
///
pub fn with_table_config(
  config config: Config,
  key key_decoder: Decoder(k),
  value value_decoder: Decoder(v),
  map_error map_error: fn(ShelfError) -> error,
  fun fun: fn(PersistentDuplicateBag(k, v)) -> Result(a, error),
) -> Result(a, error) {
  internal.mapped_with_table(
    fn() { open_config(config, key: key_decoder, value: value_decoder) },
    fn(table) {
      internal.scoped_close(
        table.ets,
        table.dets,
        table.guardian,
        table.strategy,
      )
    },
    map_error,
    fun,
  )
}

// ── Read ────────────────────────────────────────────────────────────────

/// Look up all values for a key.
///
/// Reads from ETS without disk I/O. Lookups have low latency, but the
/// time to collect the values depends on how many match the key.
///
/// Returns `Error(NotFound)` if the key does not exist.
///
pub fn lookup(
  from table: PersistentDuplicateBag(k, v),
  key key: k,
) -> Result(List(v), ShelfError) {
  ffi_lookup_bag(table.ets, key)
}

/// Check if a key exists without returning the values.
///
pub fn member(
  of table: PersistentDuplicateBag(k, v),
  key key: k,
) -> Result(Bool, ShelfError) {
  internal.member(table.ets, key)
}

/// Return all key-value pairs as a list.
///
/// **Warning**: loads entire table into memory.
///
pub fn to_list(
  from table: PersistentDuplicateBag(k, v),
) -> Result(List(#(k, v)), ShelfError) {
  internal.to_list(table.ets)
}

/// Fold over all entries. Order is unspecified.
///
/// Returns `Error(TableClosed)` if the ETS table is closed or deleted.
/// Callback exceptions, including panics and failed assertions, propagate
/// with their original Erlang class, reason, and stack trace. This also applies
/// if the callback closes the table before it raises.
///
pub fn fold(
  over table: PersistentDuplicateBag(k, v),
  from initial: acc,
  with fun: fn(acc, k, v) -> acc,
) -> Result(acc, ShelfError) {
  internal.generic_fold(table.ets, initial, fun)
}

/// Return the number of entries in the table.
///
pub fn size(of table: PersistentDuplicateBag(k, v)) -> Result(Int, ShelfError) {
  internal.size(table.ets)
}

// ── Write ───────────────────────────────────────────────────────────────

/// Insert a key-value pair. Duplicates are preserved.
///
/// In `WriteBack` mode, this updates ETS only. Call `save()` to persist
/// the changes before close. In `WriteThrough` mode, this writes to DETS
/// first, then updates ETS.
///
pub fn insert(
  into table: PersistentDuplicateBag(k, v),
  key key: k,
  value value: v,
) -> Result(Nil, ShelfError) {
  internal.generic_insert(table.ets, table.dets, table.strategy, key, value)
}

/// Insert multiple key-value pairs.
///
pub fn insert_list(
  into table: PersistentDuplicateBag(k, v),
  entries entries: List(#(k, v)),
) -> Result(Nil, ShelfError) {
  internal.generic_insert_list(table.ets, table.dets, table.strategy, entries)
}

// ── Delete ──────────────────────────────────────────────────────────────

/// Delete all values for the given key.
///
/// This operation is idempotent and returns `Ok(Nil)` if the key is absent.
///
pub fn delete_key(
  from table: PersistentDuplicateBag(k, v),
  key key: k,
) -> Result(Nil, ShelfError) {
  internal.generic_delete_key(table.ets, table.dets, table.strategy, key)
}

/// Delete all occurrences of a specific key-value pair.
///
/// Removes all exact matches, including duplicates. Other values for
/// the same key remain.
///
/// This operation is idempotent and returns `Ok(Nil)` if the pair is absent.
///
pub fn delete_object(
  from table: PersistentDuplicateBag(k, v),
  key key: k,
  value value: v,
) -> Result(Nil, ShelfError) {
  internal.generic_delete_object(
    table.ets,
    table.dets,
    table.strategy,
    key,
    value,
  )
}

/// Delete all entries from the table.
///
/// The table remains open and usable after this call — only the data
/// is removed. To release the table entirely, use `close`.
///
/// This operation is idempotent and returns `Ok(Nil)` if the table is empty.
///
pub fn delete_all(
  from table: PersistentDuplicateBag(k, v),
) -> Result(Nil, ShelfError) {
  internal.generic_delete_all(table.ets, table.dets, table.strategy)
}

// ── Persistence ─────────────────────────────────────────────────────────

/// Snapshot the current ETS contents to DETS.
///
/// Uses an atomic save strategy: data is written to a temporary file
/// first, then atomically renamed over the original DETS file. This
/// prevents data loss if the process is killed mid-save (the original
/// file remains intact until the rename succeeds).
///
/// See the
/// [Durability story](https://shelf.tylerbutler.com/advanced/persistence-operations/#durability-story)
/// for the full layer-by-layer breakdown of which crashes this protects against.
///
pub fn save(table: PersistentDuplicateBag(k, v)) -> Result(Nil, ShelfError) {
  use <- internal.with_access(table.ets, table.strategy, internal.Lifecycle)
  internal.save(table.ets, table.dets)
}

/// Discard unsaved ETS changes and reload from DETS.
///
/// Validates all DETS entries in a scratch table through the stored decoders.
/// Validation failure leaves the live ETS table untouched. On success, clears
/// the live table and fills it one key group at a time to preserve value order
/// and duplicates. Transfer memory depends on the largest key group, not a
/// fixed batch size. This is not transactional: concurrent readers can see
/// empty or partially reloaded contents.
///
/// Normally used in WriteBack mode. In WriteThrough mode this can also
/// restore ETS after an interrupted compound write.
/// On a serialized Public table, a decoder may read or sync the table, but
/// must not change it or wait for another process to write to it.
///
pub fn reload(table: PersistentDuplicateBag(k, v)) -> Result(Nil, ShelfError) {
  use <- internal.with_access(table.ets, table.strategy, internal.Lifecycle)
  internal.generic_reload(table.ets, table.dets, table.entry_decoder)
}

/// Flush pending DETS writes and synchronize dirty file data.
///
/// Calls `dets:sync/1`, which uses `file:sync/1` when saving a dirty
/// disk-backed table. DETS can skip file synchronization if it already
/// marked the table as saved. This does not synchronize the containing
/// directory after file creation or rename. See the
/// [Durability story](https://shelf.tylerbutler.com/advanced/persistence-operations/#durability-story)
/// for what `sync()` does and does not guarantee.
///
pub fn sync(table: PersistentDuplicateBag(k, v)) -> Result(Nil, ShelfError) {
  use <- internal.with_access(table.ets, table.strategy, internal.Sync)
  internal.sync_dets(table.ets, table.dets)
}

// ── FFI bindings (duplicate-bag-specific) ────────────────────────────────

@external(erlang, "shelf_ffi", "lookup_bag")
fn ffi_lookup_bag(ets: EtsReference, key: k) -> Result(List(v), ShelfError)
