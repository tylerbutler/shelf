//// Persistent ETS tables backed by DETS.
////
//// shelf combines ETS (fast, in-memory) with DETS (persistent, on-disk)
//// to give you microsecond reads with durable storage. The classic
//// Erlang persistence pattern, wrapped in a type-safe Gleam API.
////
//// ## Quick Start
////
//// ```gleam
//// import gleam/dynamic/decode
//// import shelf
//// import shelf/set
////
//// let assert Ok(table) =
////   set.open(name: "cache", path: "data/cache.dets",
////     base_directory: "/app/storage",
////     key: decode.string, value: decode.string)
//// let assert Ok(Nil) = set.insert(into: table, key: "key", value: "value")
//// let assert Ok("value") = set.lookup(from: table, key: "key")
//// let assert Ok(Nil) = set.save(table)   // persist to disk
//// let assert Ok(Nil) = set.close(table)
//// ```
////
//// ## Write Modes
////
//// - `WriteBack` (default) — writes go to ETS only; call `save()` to persist
//// - `WriteThrough` — every write goes to both ETS and DETS immediately
////
//// ## Table Types
////
//// - `shelf/set` — unique keys, one value per key
//// - `shelf/bag` — multiple distinct values per key
//// - `shelf/duplicate_bag` — multiple values per key (duplicates allowed)
////
//// ## Decoder round trips
////
//// Shelf stores native Gleam values, not JSON or another encoded format.
//// For each key and value you insert, decoding its stored representation
//// must return that same value without changes.
//// Loading uses the decoder's output. A decoder that changes a value can
//// change it again on the next reload or open. A JSON decoder can reject
//// the native value that shelf saved. Use a separate schema migration
//// to change stored values.
////
//// On the BEAM, a record is a tuple with its constructor tag at index 0.
//// This decoder checks the whole tuple, so it rejects a different tag or
//// an extra field instead of silently rewriting the record on close:
////
//// ```gleam
//// import gleam/dynamic
//// import gleam/dynamic/decode
//// import gleam/erlang/atom
////
//// pub type User {
////   User(name: String, score: Int)
//// }
////
//// pub fn user_decoder() -> decode.Decoder(User) {
////   let tag = atom.to_dynamic(atom.create("user"))
////   use name <- decode.field(1, decode.string)
////   use score <- decode.field(2, decode.int)
////   use stored <- decode.then(decode.dynamic)
////   let user = User(name, score)
////   let tuple = dynamic.array([tag, dynamic.string(name), dynamic.int(score)])
////   case stored == tuple {
////     True -> decode.success(user)
////     False -> decode.failure(user, "User(name: String, score: Int)")
////   }
//// }
//// ```
////
//// For a type with multiple constructors, decode the tag and reconstruct
//// the same constructor. Test the round-trip rule for each constructor.
//// Shelf does not run decoders on writes or enforce this rule at runtime.
////
//// ## Security
////
//// All DETS file paths are validated against a required base directory.
//// Paths that escape the resolved base directory (via `..` or symbolic
//// links) or contain null bytes are rejected with `InvalidPath`. Paths
//// are canonicalized and Unicode filenames are preserved.
//// The base directory and its contents must be trusted: validation does
//// not protect against concurrent external symlink/path replacement.
//// Within one VM, shelf reserves both the canonical path and filesystem
//// identity, including hard links and filesystem-supported case or Unicode
//// aliases. These reservations do not lock files against other VMs.
//// Opening requires a reliable device/inode identity; if the filesystem
//// does not provide one, shelf returns `FileError` without loading entries
//// or returning a table handle.
////
//// ## Limitations
////
//// - DETS has a 2 GB maximum file size
//// - No ordered set (DETS doesn't support it)
//// - DETS performs disk I/O — `save()` has real latency
//// - On open, shelf reads DETS entries in chunks with `dets:select/3`,
////   validates them, and inserts batches of 5,000 into ETS without
////   building a list of the full table.
////
//// ## Process Ownership
////
//// ETS tables are owned by the process that calls `open()`. If that process
//// exits or crashes, the ETS table is automatically deleted and any unsaved
//// data is lost. The DETS file on disk is preserved — the next `open()` call
//// reloads it. In long-running applications, ensure the owning process is
//// supervised.
////
//// **Reads** (`lookup`, `member`, `to_list`, `fold`, `size`) work from any
//// process.
////
//// **Writes** are owner-only by default (`Protected`). Use
//// `access_mode(Public)` with `open_config` or `with_table_config` to allow
//// other processes to write.
//// Public WriteThrough operations are serialized by default; see
//// `WriteThroughConcurrency` for the caller-managed opt-out.
////
//// **Lifecycle** (`save`, `reload`, `sync`, `close`) remains owner-only.
//// Non-owner attempts return `Error(NotOwner)`. With Public WriteBack,
//// stop writers before saving, reloading, or closing.
////
//// ## Errors
////
//// Table operations return `Result` with `ShelfError` for failures.
//// `with_table_config` maps scope failures to your application's error type.

import gleam/dynamic/decode
import gleam/string

/// A failure returned by shelf table and storage operations.
pub type ShelfError {
  /// No value found for the given key
  NotFound
  /// Key already exists (for insert_new)
  KeyAlreadyPresent
  /// Table has been closed or doesn't exist
  TableClosed
  /// The calling process does not have permission for this operation.
  ///
  /// Protected tables require the owner for writes. Lifecycle operations
  /// require the owner even for Public tables. Reads work from any process.
  NotOwner
  /// A storage file could not be found, created, opened, or removed,
  /// or its filesystem identity could not be established.
  /// The message includes the native error detail.
  FileError(String)
  /// Another live shelf table reserves this canonical path or filesystem
  /// identity, even in the same process or while saving.
  /// Not related to the table name.
  NameConflict
  /// The DETS file path is invalid (escapes base directory, contains
  /// null bytes, or is otherwise unsafe)
  InvalidPath(String)
  /// DETS file exceeds the 2 GB limit
  FileSizeLimitExceeded
  /// Data loaded from DETS did not match the expected types.
  ///
  /// Returned when opening a table whose DETS file contains entries that
  /// fail to decode with the provided key/value decoders. The list of
  /// `DecodeError`s describes which fields failed and why.
  /// A different DETS table kind returns `FileError`, not `TypeMismatch`.
  TypeMismatch(List(decode.DecodeError))
  /// Erlang-level error (catch-all)
  ErlangError(String)
}

/// Controls when writes are persisted to disk.
pub type WriteMode {
  /// Writes go to ETS only. Call `save()` to persist.
  ///
  /// Best for high-throughput writes where you control the save schedule.
  /// Data written since the last `save()` is lost on crash.
  WriteBack
  /// Every write goes to both ETS and DETS immediately.
  ///
  /// A successful write has reached DETS, which can still buffer it.
  /// Counters update ETS first and roll back if DETS fails.
  /// Call `sync()` after critical writes; this mode alone does not
  /// guarantee survival of a VM or OS crash. Reads still come from ETS.
  WriteThrough
}

/// Controls which processes can write to a table.
pub type AccessMode {
  /// Any process can read; only the owner can write (default).
  Protected
  /// Any process can read and write. Lifecycle operations remain owner-only.
  Public
}

/// Controls coordination for Public WriteThrough tables.
///
/// Has no effect on Protected or WriteBack tables. Reads always use ETS
/// directly. Neither option provides reader transactions or crash-atomic
/// updates across ETS and DETS.
pub type WriteThroughConcurrency {
  /// Serialize complete writes and owner lifecycle operations per table
  /// (default). This prevents concurrent writers from updating ETS and DETS
  /// in different orders. Readers do not join the queue.
  /// Reload decoders must not modify the table or wait on another writer.
  Serialized
  /// Skip Shelf's queue. The application must serialize mutations and
  /// lifecycle operations, or ETS and DETS can disagree. Native ETS atomicity
  /// alone does not protect compound WriteThrough operations.
  CallerManaged
}

/// Configuration for opening a persistent table.
pub opaque type Config {
  Config(
    /// Diagnostic label for the table (not used as an ETS table name)
    name: String,
    /// File path for the DETS backing store (relative to base_directory)
    path: String,
    /// Base directory that all DETS paths are resolved against
    base_directory: String,
    /// When to persist writes to disk
    write_mode: WriteMode,
    access_mode: AccessMode,
    write_through_concurrency: WriteThroughConcurrency,
  )
}

/// Create a config with defaults (WriteBack, Protected, Serialized).
///
/// The `name` is a diagnostic label for the table — it is not used as an
/// ETS table name and does not need to be unique. Multiple tables can
/// share the same name as long as they use different DETS file paths.
/// On an open failure, shelf includes this label in the message of
/// `InvalidPath`, `FileError`, and `ErlangError`. Other error variants
/// remain unchanged.
///
/// The `base_directory` restricts DETS file paths to prevent directory
/// traversal attacks. The `path` is resolved relative to `base_directory`.
///
/// ```gleam
/// let config = shelf.config(name: "users", path: "users.dets",
///   base_directory: "/app/data")
/// ```
///
pub fn config(
  name name: String,
  path path: String,
  base_directory base_directory: String,
) -> Config {
  Config(
    name:,
    path:,
    base_directory:,
    write_mode: WriteBack,
    access_mode: Protected,
    write_through_concurrency: Serialized,
  )
}

/// Set the write mode on a config.
///
/// ```gleam
/// let config =
///   shelf.config(name: "users", path: "users.dets",
///     base_directory: "/app/data")
///   |> shelf.write_mode(shelf.WriteThrough)
/// ```
///
pub fn write_mode(config config: Config, mode mode: WriteMode) -> Config {
  Config(..config, write_mode: mode)
}

/// Set which processes may write. Defaults to Protected.
///
/// ```gleam
/// let config =
///   shelf.config("shared", "shared.dets", base_directory: "/app/data")
///   |> shelf.access_mode(shelf.Public)
///   |> shelf.write_mode(shelf.WriteThrough)
/// ```
pub fn access_mode(config config: Config, mode mode: AccessMode) -> Config {
  Config(..config, access_mode: mode)
}

/// Set coordination for Public WriteThrough tables. Defaults to Serialized.
///
/// Choose CallerManaged only when the application coordinates all mutations
/// and lifecycle operations. Has no effect on Protected or WriteBack tables.
pub fn write_through_concurrency(
  config config: Config,
  mode mode: WriteThroughConcurrency,
) -> Config {
  Config(..config, write_through_concurrency: mode)
}

/// Remove one abandoned `.shelf-save-<pid>-<counter>` directory.
///
/// Before calling, confirm that the directory belongs to an interrupted
/// save and stop all writers that can access its parent directory, including
/// other VMs and hosts. A directory name, PID, or age does not prove that a
/// save has stopped. This function does not detect writers or lock them out.
///
/// Resolves `directory` against `base_directory` and checks all entries
/// before deleting any. Rejects symbolic links, nested directories, and
/// unknown files. Removes only regular snapshot, DETS sidecar, and recognized
/// file_sorter temporary files, then removes the empty directory.
/// It does not scan siblings or restore an interrupted snapshot.
///
/// Requires trusted directories with no concurrent path replacement.
/// A filesystem error can occur after some files have been removed; correct
/// the cause and retry the same directory. The error includes the failing
/// path and operation. The committed database remains unchanged.
///
/// ```gleam
/// shelf.cleanup_snapshot(
///   directory: ".shelf-save-86491-18",
///   base_directory: "/app/data",
/// )
/// ```
pub fn cleanup_snapshot(
  directory directory: String,
  base_directory base_directory: String,
) -> Result(Nil, ShelfError) {
  case
    string.contains(directory, "\u{0}")
    || string.contains(base_directory, "\u{0}")
  {
    True -> Error(InvalidPath("Path contains null bytes"))
    False -> ffi_cleanup_snapshot(directory, base_directory)
  }
}

@external(erlang, "shelf_ffi", "cleanup_snapshot")
fn ffi_cleanup_snapshot(
  directory: String,
  base_directory: String,
) -> Result(Nil, ShelfError)

// ── Internal accessors ──────────────────────────────────────────────────
// These allow sibling modules to read opaque Config fields.

@internal
pub fn get_name(config: Config) -> String {
  config.name
}

@internal
pub fn get_path(config: Config) -> String {
  config.path
}

@internal
pub fn get_base_directory(config: Config) -> String {
  config.base_directory
}

@internal
pub fn get_write_mode(config: Config) -> WriteMode {
  config.write_mode
}

@internal
pub fn get_access_mode(config: Config) -> AccessMode {
  config.access_mode
}

@internal
pub fn get_write_through_concurrency(
  config: Config,
) -> WriteThroughConcurrency {
  config.write_through_concurrency
}

/// Validate that a path is safe and resolve it against the base directory.
///
/// Rejects paths containing null bytes or that escape the base directory
/// via `..` traversal or symbolic links, including an existing leaf link.
/// Returns a canonical absolute Unicode path; `/` is a valid base.
/// Missing components are allowed, but opening requires existing parent
/// directories. Link loops and filesystem resolution errors are rejected.
/// Requires trusted directories; concurrent external path replacement is
/// not prevented.
@internal
pub fn validate_path(
  path: String,
  base_directory: String,
) -> Result(String, ShelfError) {
  case string.contains(path, "\u{0}") {
    True -> Error(InvalidPath("Path contains null bytes"))
    False ->
      case string.contains(base_directory, "\u{0}") {
        True -> Error(InvalidPath("Base directory contains null bytes"))
        False -> ffi_validate_path(path, base_directory)
      }
  }
}

@external(erlang, "shelf_ffi", "validate_path")
fn ffi_validate_path(
  path: String,
  base_directory: String,
) -> Result(String, ShelfError)
