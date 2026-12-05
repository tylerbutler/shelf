//// Persistent set tables — one value per key.
////
//// A set table backed by ETS (for fast reads and writes) and DETS
//// (for persistence). On open, existing data is loaded from disk
//// into memory and validated against the provided decoders. On close,
//// data is saved back to disk.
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
//// import shelf/set
////
//// let assert Ok(table) =
////   set.open(name: "users", path: "users.dets",
////     base_directory: "/app/data",
////     key: decode.string, value: decode.int)
//// let assert Ok(Nil) = set.insert(into: table, key: "alice", value: 42)
//// let assert Ok(42) = set.lookup(from: table, key: "alice")
//// let assert Ok(Nil) = set.save(table)    // persist to disk
//// let assert Ok(Nil) = set.close(table)   // auto-saves on close
//// ```
////

import gleam/dynamic/decode.{type Decoder}
import gleam/result
import shelf.{type Config, type ShelfError}
import shelf/internal.{
  type DetsReference, type EtsReference, type GuardianReference,
}

/// An open persistent set table with typed keys and values.
///
/// Reads always go to ETS (fast). Writes go to ETS immediately
/// and to DETS according to the configured write mode.
///
/// The table stores decoders used to validate data loaded from DETS,
/// ensuring type safety at the persistence boundary.
pub opaque type PersistentSet(k, v) {
  PersistentSet(
    ets: EtsReference,
    dets: DetsReference,
    guardian: GuardianReference,
    strategy: internal.WriteStrategy,
    entry_decoder: Decoder(#(k, v)),
  )
}

/// Compatibility alias for `PersistentSet`.
pub type PSet(k, v) =
  PersistentSet(k, v)

// ── Lifecycle ───────────────────────────────────────────────────────────

/// Open a persistent set table with full configuration.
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
///   shelf.config(name: "cache", path: "cache.dets",
///     base_directory: "/app/data")
///   |> shelf.write_mode(shelf.WriteThrough)
/// let assert Ok(table) =
///   set.open_config(config, key: decode.string, value: decode.int)
/// ```
///
pub fn open_config(
  config config: Config,
  key key_decoder: Decoder(k),
  value value_decoder: Decoder(v),
) -> Result(PersistentSet(k, v), ShelfError) {
  use result <- result.try(internal.generic_open(
    config,
    internal.Set,
    key_decoder,
    value_decoder,
  ))
  Ok(PersistentSet(
    ets: result.0,
    dets: result.1,
    guardian: result.2,
    strategy: result.3,
    entry_decoder: result.4,
  ))
}

/// Open a persistent set table with defaults (WriteBack mode).
///
/// ```gleam
/// let assert Ok(table) =
///   set.open(name: "users", path: "users.dets",
///     base_directory: "/app/data",
///     key: decode.string, value: decode.int)
/// ```
///
pub fn open(
  name name: String,
  path path: String,
  base_directory base_directory: String,
  key key_decoder: Decoder(k),
  value value_decoder: Decoder(v),
) -> Result(PersistentSet(k, v), ShelfError) {
  open_config(
    config: shelf.config(name:, path:, base_directory:),
    key: key_decoder,
    value: value_decoder,
  )
}

/// Close the table, saving all data to disk.
///
/// Performs a final snapshot of ETS to DETS, closes the DETS file,
/// and deletes the ETS table.
///
/// On `Ok(Nil)`, the handle must not be used again. If the final save
/// fails with a retryable persistence error, `close()` returns
/// `Error(...)` and leaves the table open so the caller can retry.
/// If close fails terminally, shelf still releases resources and future
/// operations on the handle return `Error(TableClosed)`.
///
pub fn close(table: PersistentSet(k, v)) -> Result(Nil, ShelfError) {
  use <- internal.with_access(table.ets, table.strategy, internal.Lifecycle)
  internal.close(table.ets, table.dets, table.guardian)
}

/// Use a table within a callback, ensuring it is closed afterward.
///
/// The table is opened before the callback and closed after it returns
/// (even if it returns an error). Data is auto-saved on close; if the
/// final save fails, `with_table` force-cleans the table to release
/// resources. If the callback succeeded, the close error is returned;
/// if both the callback and close fail, the callback error is preserved.
///
/// ```gleam
/// use table <- set.with_table("cache", "cache.dets",
///   base_directory: "/app/data",
///   key: decode.string, value: decode.string)
/// set.insert(into: table, key: "key", value: "value")
/// ```
///
pub fn with_table(
  name name: String,
  path path: String,
  base_directory base_directory: String,
  key key_decoder: Decoder(k),
  value value_decoder: Decoder(v),
  fun fun: fn(PersistentSet(k, v)) -> Result(a, ShelfError),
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
/// use table <- set.with_table_config(
///   config,
///   key: decode.string,
///   value: decode.int,
///   map_error: StorageError,
/// )
/// set.insert(table, "hits", 1) |> result.map_error(StorageError)
/// ```
///
pub fn with_table_config(
  config config: Config,
  key key_decoder: Decoder(k),
  value value_decoder: Decoder(v),
  map_error map_error: fn(ShelfError) -> error,
  fun fun: fn(PersistentSet(k, v)) -> Result(a, error),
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

// ── Read (always from ETS — fast) ───────────────────────────────────────

/// Look up the value for a key.
///
/// Reads from ETS — consistent microsecond latency regardless of
/// table size or whether the data has been saved to disk.
///
/// Returns `Error(NotFound)` if the key does not exist.
///
pub fn lookup(
  from table: PersistentSet(k, v),
  key key: k,
) -> Result(v, ShelfError) {
  ffi_lookup_set(table.ets, key)
}

/// Check if a key exists without returning the value.
///
pub fn member(
  of table: PersistentSet(k, v),
  key key: k,
) -> Result(Bool, ShelfError) {
  internal.member(table.ets, key)
}

/// Return all key-value pairs as a list.
///
/// **Warning**: loads entire table into memory.
///
pub fn to_list(
  from table: PersistentSet(k, v),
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
  over table: PersistentSet(k, v),
  from initial: acc,
  with fun: fn(acc, k, v) -> acc,
) -> Result(acc, ShelfError) {
  internal.generic_fold(table.ets, initial, fun)
}

/// Return the number of entries in the table.
///
pub fn size(of table: PersistentSet(k, v)) -> Result(Int, ShelfError) {
  internal.size(table.ets)
}

// ── Write ───────────────────────────────────────────────────────────────

/// Insert a key-value pair. Overwrites if key exists.
///
/// In WriteBack mode, only ETS is updated — call `save()` to persist.
/// In WriteThrough mode, both ETS and DETS are updated.
///
pub fn insert(
  into table: PersistentSet(k, v),
  key key: k,
  value value: v,
) -> Result(Nil, ShelfError) {
  internal.generic_insert(table.ets, table.dets, table.strategy, key, value)
}

/// Insert multiple key-value pairs at once.
///
pub fn insert_list(
  into table: PersistentSet(k, v),
  entries entries: List(#(k, v)),
) -> Result(Nil, ShelfError) {
  internal.generic_insert_list(table.ets, table.dets, table.strategy, entries)
}

/// Insert a key-value pair only if the key does not already exist.
///
/// Returns `Error(KeyAlreadyPresent)` if the key exists.
///
/// In WriteThrough mode, uniqueness is checked in ETS first, then DETS
/// is written, then ETS. Public WriteThrough tables serialize this whole
/// operation unless CallerManaged coordination is selected.
///
pub fn insert_new(
  into table: PersistentSet(k, v),
  key key: k,
  value value: v,
) -> Result(Nil, ShelfError) {
  case table.strategy {
    internal.WriteBack -> ffi_insert_new(table.ets, table.dets, #(key, value))
    internal.WriteThrough | internal.SerializedWriteThrough(_) -> {
      use <- internal.with_access(table.ets, table.strategy, internal.Write)
      use Nil <- result.try(internal.validate_write_access(table.ets))
      use exists <- result.try(internal.member(table.ets, key))
      case exists {
        True -> Error(shelf.KeyAlreadyPresent)
        False -> {
          use _ <- result.try(
            internal.dets_insert(table.ets, table.dets, #(key, value)),
          )
          internal.insert(table.ets, table.dets, #(key, value))
        }
      }
    }
  }
}

// ── Delete ──────────────────────────────────────────────────────────────

/// Delete the entry with the given key.
///
/// This operation is idempotent and returns `Ok(Nil)` if the key is absent.
///
pub fn delete_key(
  from table: PersistentSet(k, v),
  key key: k,
) -> Result(Nil, ShelfError) {
  internal.generic_delete_key(table.ets, table.dets, table.strategy, key)
}

/// Atomic Compare-and-Delete: delete the entry only if both key and value match.
///
/// Unlike `delete_key`, which removes the entry regardless of its value,
/// this function checks the full `#(key, value)` tuple. If the stored
/// value doesn't match, nothing is deleted — useful for optimistic
/// concurrency patterns where you want to avoid clobbering a concurrent
/// update.
///
/// This operation is idempotent and returns `Ok(Nil)` if the pair is absent.
///
pub fn delete_object(
  from table: PersistentSet(k, v),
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
pub fn delete_all(from table: PersistentSet(k, v)) -> Result(Nil, ShelfError) {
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
/// ```gleam
/// // After a batch of writes...
/// let assert Ok(Nil) = set.save(table)
/// ```
///
pub fn save(table: PersistentSet(k, v)) -> Result(Nil, ShelfError) {
  use <- internal.with_access(table.ets, table.strategy, internal.Lifecycle)
  internal.save(table.ets, table.dets)
}

/// Discard unsaved ETS changes and reload from DETS.
///
/// Validates all DETS entries in a scratch table through the stored decoders.
/// Validation failure leaves the live ETS table untouched. On success, clears
/// the live table and fills it in selection batches. This is not transactional:
/// concurrent readers can see empty or partially reloaded contents.
///
/// Normally used in WriteBack mode. In WriteThrough mode this can also
/// restore ETS after an interrupted compound write.
/// On a serialized Public table, a decoder may read or sync the table, but
/// must not change it or wait for another process to write to it.
///
pub fn reload(table: PersistentSet(k, v)) -> Result(Nil, ShelfError) {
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
pub fn sync(table: PersistentSet(k, v)) -> Result(Nil, ShelfError) {
  use <- internal.with_access(table.ets, table.strategy, internal.Sync)
  internal.sync_dets(table.ets, table.dets)
}

// ── Counters ────────────────────────────────────────────────────────────

/// Atomically increment an integer value by the given amount.
///
/// The value associated with the key must be an integer. Returns the
/// new value after incrementing. The increment can be negative.
///
/// ```gleam
/// let assert Ok(Nil) = set.insert(into: table, key: "hits", value: 0)
/// let assert Ok(1) = set.update_counter(in: table, key: "hits", increment: 1)
/// let assert Ok(3) = set.update_counter(in: table, key: "hits", increment: 2)
/// ```
///
/// In WriteThrough mode, the ETS atomic increment happens first, then DETS
/// is updated. A reader can see the new value before a failed DETS write
/// rolls it back.
pub fn update_counter(
  in table: PersistentSet(k, Int),
  key key: k,
  increment amount: Int,
) -> Result(Int, ShelfError) {
  case table.strategy {
    internal.WriteBack -> ffi_update_counter(table.ets, key, amount)
    internal.WriteThrough | internal.SerializedWriteThrough(_) -> {
      use <- internal.with_access(table.ets, table.strategy, internal.Write)
      use new_value <- result.try(ffi_update_counter(table.ets, key, amount))
      case internal.dets_insert(table.ets, table.dets, #(key, new_value)) {
        Ok(Nil) -> Ok(new_value)
        Error(e) -> {
          // Undo ETS change to maintain consistency
          let _ = ffi_update_counter(table.ets, key, -amount)
          Error(e)
        }
      }
    }
  }
}

// ── FFI bindings (set-specific) ─────────────────────────────────────────

@external(erlang, "shelf_ffi", "lookup_set")
fn ffi_lookup_set(ets: EtsReference, key: k) -> Result(v, ShelfError)

@external(erlang, "shelf_ffi", "insert_new")
fn ffi_insert_new(
  ets: EtsReference,
  dets: DetsReference,
  object: #(k, v),
) -> Result(Nil, ShelfError)

@external(erlang, "shelf_ffi", "update_counter")
fn ffi_update_counter(
  ets: EtsReference,
  key: k,
  increment: Int,
) -> Result(Int, ShelfError)
