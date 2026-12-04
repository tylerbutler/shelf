/// Internal module — not part of the public API.
///
/// Holds the raw ETS and DETS references and shared logic used by
/// shelf table types.
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode.{type Decoder}
import gleam/result
import gleam/string
import shelf.{type AccessMode, type Config, type ShelfError}

/// Raw ETS table reference (Erlang tid).
@internal
pub type EtsReference

/// Raw DETS table reference (a unique Erlang term for this lifetime).
@internal
pub type DetsReference

/// Guardian PID — waits for native DETS cleanup on owner exit, then releases
/// this lifetime's path reservation.
@internal
pub type GuardianReference

/// The first two constructors preserve the write-mode atoms in live handles
/// opened by older releases. Only coordinated tables need an extra process.
@internal
pub type WriteStrategy {
  WriteBack
  WriteThrough
  SerializedWriteThrough(WriteGate)
}

@internal
pub type WriteGate

@internal
pub type GateOperation {
  Write
  Lifecycle
  Sync
}

/// Native ETS/DETS kinds, represented by the atoms set, bag, duplicate_bag.
@internal
pub type TableKind {
  Set
  Bag
  DuplicateBag
}

// ── Shared helpers ──────────────────────────────────────────────────────

/// Compose key and value decoders into a tuple entry decoder.
@internal
pub fn build_entry_decoder(
  key_decoder: Decoder(k),
  value_decoder: Decoder(v),
) -> Decoder(#(k, v)) {
  use key <- decode.field(0, key_decoder)
  use value <- decode.field(1, value_decoder)
  decode.success(#(key, value))
}

/// Stream DETS entries through the decoder and insert into ETS one at a time.
///
/// Uses `dets:foldl` in the FFI to avoid materializing all entries into memory.
/// Peak memory is ~1x (just the ETS table) instead of ~3x with the bulk approach.
/// Any entry that fails decoding causes the load to fail with `TypeMismatch`.
@internal
pub fn stream_validate_and_load(
  ets: EtsReference,
  dets: DetsReference,
  entry_decoder: Decoder(#(k, v)),
) -> Result(Nil, ShelfError) {
  let decoder_fn = fn(entry: Dynamic) -> Result(
    #(k, v),
    List(decode.DecodeError),
  ) {
    decode.run(entry, entry_decoder)
  }
  ffi_dets_fold_into_ets_strict(dets, ets, decoder_fn)
}

@external(erlang, "shelf_ffi", "dets_fold_into_ets_strict")
fn ffi_dets_fold_into_ets_strict(
  dets: DetsReference,
  ets: EtsReference,
  decoder_fn: fn(Dynamic) -> Result(#(k, v), List(decode.DecodeError)),
) -> Result(Nil, ShelfError)

// ── Generic table operations ────────────────────────────────────────────
// These eliminate duplication between set, bag, and duplicate_bag modules.

/// Generic open: validate path, create ETS+DETS, stream-load entries.
@internal
pub fn generic_open(
  config: Config,
  table_type: TableKind,
  key_decoder: Decoder(k),
  value_decoder: Decoder(v),
) -> Result(
  #(
    EtsReference,
    DetsReference,
    GuardianReference,
    WriteStrategy,
    Decoder(#(k, v)),
  ),
  ShelfError,
) {
  let name = shelf.get_name(config)
  let path = shelf.get_path(config)
  let base_directory = shelf.get_base_directory(config)
  let opened = {
    use resolved_path <- result.try(shelf.validate_path(path, base_directory))
    use references <- result.try(ffi_open_no_load(
      name,
      resolved_path,
      table_type,
      shelf.get_access_mode(config),
    ))
    let ets = references.0
    let dets = references.1
    let guardian = references.2
    let entry_decoder = build_entry_decoder(key_decoder, value_decoder)
    let loaded = {
      use Nil <- result.try(stream_validate_and_load(ets, dets, entry_decoder))
      write_strategy(config, guardian)
    }
    case loaded {
      Ok(strategy) -> Ok(#(ets, dets, guardian, strategy, entry_decoder))
      Error(error) -> {
        let _ = cleanup(ets, dets, guardian)
        Error(error)
      }
    }
  }
  result.map_error(opened, fn(error) {
    let prefix = "Table " <> string.inspect(name) <> ": "
    case error {
      shelf.InvalidPath(detail) -> shelf.InvalidPath(prefix <> detail)
      shelf.FileError(detail) -> shelf.FileError(prefix <> detail)
      shelf.ErlangError(detail) -> shelf.ErlangError(prefix <> detail)
      shelf.NotFound
      | shelf.KeyAlreadyPresent
      | shelf.TableClosed
      | shelf.NotOwner
      | shelf.NameConflict
      | shelf.FileSizeLimitExceeded
      | shelf.TypeMismatch(_) -> error
    }
  })
}

fn write_strategy(
  config: Config,
  guardian: GuardianReference,
) -> Result(WriteStrategy, ShelfError) {
  case
    shelf.get_write_mode(config),
    shelf.get_access_mode(config),
    shelf.get_write_through_concurrency(config)
  {
    shelf.WriteBack, _, _ -> Ok(WriteBack)
    shelf.WriteThrough, shelf.Public, shelf.Serialized ->
      new_write_gate(guardian) |> result.map(SerializedWriteThrough)
    shelf.WriteThrough, shelf.Protected, _
    | shelf.WriteThrough, shelf.Public, shelf.CallerManaged
    -> Ok(WriteThrough)
  }
}

/// Generic insert with write-through support.
/// In WriteThrough mode, DETS is written first so a DETS failure
/// never leaves ETS in a divergent state.
@internal
pub fn generic_insert(
  ets: EtsReference,
  dets: DetsReference,
  strategy: WriteStrategy,
  key: k,
  value: v,
) -> Result(Nil, ShelfError) {
  case strategy {
    WriteBack -> insert(ets, dets, #(key, value))
    WriteThrough | SerializedWriteThrough(_) -> {
      use <- with_access(ets, strategy, Write)
      use _ <- result.try(dets_insert(ets, dets, #(key, value)))
      insert(ets, dets, #(key, value))
    }
  }
}

/// Generic insert_list with write-through support.
@internal
pub fn generic_insert_list(
  ets: EtsReference,
  dets: DetsReference,
  strategy: WriteStrategy,
  entries: List(#(k, v)),
) -> Result(Nil, ShelfError) {
  case strategy {
    WriteBack -> insert_list(ets, dets, entries)
    WriteThrough | SerializedWriteThrough(_) -> {
      use <- with_access(ets, strategy, Write)
      use _ <- result.try(dets_insert_list(ets, dets, entries))
      insert_list(ets, dets, entries)
    }
  }
}

/// Generic delete_key with write-through support.
@internal
pub fn generic_delete_key(
  ets: EtsReference,
  dets: DetsReference,
  strategy: WriteStrategy,
  key: k,
) -> Result(Nil, ShelfError) {
  case strategy {
    WriteBack -> delete_key(ets, key)
    WriteThrough | SerializedWriteThrough(_) -> {
      use <- with_access(ets, strategy, Write)
      use _ <- result.try(dets_delete_key(ets, dets, key))
      delete_key(ets, key)
    }
  }
}

/// Generic delete_object with write-through support.
@internal
pub fn generic_delete_object(
  ets: EtsReference,
  dets: DetsReference,
  strategy: WriteStrategy,
  key: k,
  value: v,
) -> Result(Nil, ShelfError) {
  case strategy {
    WriteBack -> delete_object(ets, key, value)
    WriteThrough | SerializedWriteThrough(_) -> {
      use <- with_access(ets, strategy, Write)
      use _ <- result.try(dets_delete_object(ets, dets, key, value))
      delete_object(ets, key, value)
    }
  }
}

/// Generic delete_all with write-through support.
@internal
pub fn generic_delete_all(
  ets: EtsReference,
  dets: DetsReference,
  strategy: WriteStrategy,
) -> Result(Nil, ShelfError) {
  case strategy {
    WriteBack -> delete_all(ets)
    WriteThrough | SerializedWriteThrough(_) -> {
      use <- with_access(ets, strategy, Write)
      use _ <- result.try(dets_delete_all(ets, dets))
      delete_all(ets)
    }
  }
}

/// Generic reload: validate DETS in scratch, then clear and fill live ETS.
/// Validation failure leaves live ETS untouched. Concurrent readers can see
/// empty or partially reloaded contents during the transfer.
@internal
pub fn generic_reload(
  ets: EtsReference,
  dets: DetsReference,
  entry_decoder: Decoder(#(k, v)),
) -> Result(Nil, ShelfError) {
  let decoder_fn = fn(entry: Dynamic) -> Result(
    #(k, v),
    List(decode.DecodeError),
  ) {
    decode.run(entry, entry_decoder)
  }
  ffi_reload_atomic(ets, dets, decoder_fn)
}

@external(erlang, "shelf_ffi", "reload_atomic")
fn ffi_reload_atomic(
  ets: EtsReference,
  dets: DetsReference,
  decoder_fn: fn(Dynamic) -> Result(#(k, v), List(decode.DecodeError)),
) -> Result(Nil, ShelfError)

/// Keep the four-argument export for already-compiled table wrappers.
@internal
pub fn generic_with_table(
  open_fn: fn() -> Result(table, ShelfError),
  close_fn: fn(table) -> Result(Nil, ShelfError),
  cleanup_fn: fn(table) -> Result(Nil, ShelfError),
  fun: fn(table) -> Result(a, ShelfError),
) -> Result(a, ShelfError) {
  mapped_with_table(
    open_fn,
    fn(table) { cleanup_on_error(close_fn(table), fn() { cleanup_fn(table) }) },
    fn(error) { error },
    fun,
  )
}

fn cleanup_on_error(
  outcome: Result(a, ShelfError),
  force_cleanup: fn() -> Result(Nil, ShelfError),
) -> Result(a, ShelfError) {
  case outcome {
    Ok(_) -> outcome
    Error(_) -> {
      let _ = force_cleanup()
      outcome
    }
  }
}

/// A scope cannot return a retryable handle. Hold its lifecycle ticket
/// through both the final save and any forced teardown.
@internal
pub fn scoped_close(
  ets: EtsReference,
  dets: DetsReference,
  guardian: GuardianReference,
  strategy: WriteStrategy,
) -> Result(Nil, ShelfError) {
  let force_cleanup = fn() { cleanup(ets, dets, guardian) }
  let admission = {
    use <- with_access(ets, strategy, Lifecycle)
    Ok(cleanup_on_error(close(ets, dets, guardian), force_cleanup))
  }
  // Only an admission error needs the ungated fallback. Cleanup checks the
  // original ETS owner/lifetime before touching DETS.
  cleanup_on_error(admission, force_cleanup) |> result.flatten
}

/// Run the callback with panic rescue, then finalize the scope before
/// calling the user's error mapper. Callback failures take precedence.
@internal
pub fn mapped_with_table(
  open_fn: fn() -> Result(table, ShelfError),
  scoped_close_fn: fn(table) -> Result(Nil, ShelfError),
  map_error: fn(ShelfError) -> error,
  fun: fn(table) -> Result(a, error),
) -> Result(a, error) {
  use table <- result.try(open_fn() |> result.map_error(map_error))
  let callback_result = rescue(fn() { fun(table) })
  let close_result = scoped_close_fn(table)
  case callback_result {
    Error(crash_detail) -> Error(map_error(shelf.ErlangError(crash_detail)))
    Ok(Error(error)) -> Error(error)
    Ok(Ok(value)) ->
      close_result
      |> result.map(fn(_) { value })
      |> result.map_error(map_error)
  }
}

@external(erlang, "shelf_rescue_ffi", "rescue")
@internal
pub fn rescue(fun: fn() -> a) -> Result(a, String)

/// Generic fold with key-value destructuring.
@internal
pub fn generic_fold(
  ets: EtsReference,
  initial: acc,
  fun: fn(acc, k, v) -> acc,
) -> Result(acc, ShelfError) {
  let wrapper = fn(entry: #(k, v), acc: acc) -> acc {
    fun(acc, entry.0, entry.1)
  }
  fold(ets, wrapper, initial)
}

// ── Shared FFI bindings ─────────────────────────────────────────────────

@external(erlang, "shelf_ffi", "open_no_load")
@internal
pub fn open_no_load(
  name: String,
  path: String,
  table_type: TableKind,
) -> Result(#(EtsReference, DetsReference, GuardianReference), ShelfError)

@external(erlang, "shelf_ffi", "open_no_load")
fn ffi_open_no_load(
  name: String,
  path: String,
  table_type: TableKind,
  access_mode: AccessMode,
) -> Result(#(EtsReference, DetsReference, GuardianReference), ShelfError)

@external(erlang, "shelf_ffi", "new_write_gate")
fn new_write_gate(guardian: GuardianReference) -> Result(WriteGate, ShelfError)

@external(erlang, "shelf_ffi", "with_write_gate")
fn with_write_gate(
  ets: EtsReference,
  gate: WriteGate,
  operation: GateOperation,
  fun: fn() -> Result(a, ShelfError),
) -> Result(a, ShelfError)

@internal
pub fn with_access(
  ets: EtsReference,
  strategy: WriteStrategy,
  operation: GateOperation,
  fun: fn() -> Result(a, ShelfError),
) -> Result(a, ShelfError) {
  case strategy {
    SerializedWriteThrough(gate) -> with_write_gate(ets, gate, operation, fun)
    WriteBack | WriteThrough -> fun()
  }
}

@external(erlang, "shelf_ffi", "cleanup")
@internal
pub fn cleanup(
  ets: EtsReference,
  dets: DetsReference,
  guardian: GuardianReference,
) -> Result(Nil, ShelfError)

@external(erlang, "shelf_ffi", "close")
@internal
pub fn close(
  ets: EtsReference,
  dets: DetsReference,
  guardian: GuardianReference,
) -> Result(Nil, ShelfError)

@external(erlang, "shelf_ffi", "insert")
@internal
pub fn insert(
  ets: EtsReference,
  dets: DetsReference,
  object: #(k, v),
) -> Result(Nil, ShelfError)

@external(erlang, "shelf_ffi", "insert_list")
@internal
pub fn insert_list(
  ets: EtsReference,
  dets: DetsReference,
  objects: List(#(k, v)),
) -> Result(Nil, ShelfError)

@external(erlang, "shelf_ffi", "member")
@internal
pub fn member(ets: EtsReference, key: k) -> Result(Bool, ShelfError)

@external(erlang, "shelf_ffi", "to_list")
@internal
pub fn to_list(ets: EtsReference) -> Result(List(#(k, v)), ShelfError)

@external(erlang, "shelf_ffi", "fold")
@internal
pub fn fold(
  ets: EtsReference,
  fun: fn(#(k, v), acc) -> acc,
  acc: acc,
) -> Result(acc, ShelfError)

@external(erlang, "shelf_ffi", "size")
@internal
pub fn size(ets: EtsReference) -> Result(Int, ShelfError)

@external(erlang, "shelf_ffi", "delete_key")
@internal
pub fn delete_key(ets: EtsReference, key: k) -> Result(Nil, ShelfError)

@external(erlang, "shelf_ffi", "delete_object")
@internal
pub fn delete_object(
  ets: EtsReference,
  key: k,
  value: v,
) -> Result(Nil, ShelfError)

@external(erlang, "shelf_ffi", "delete_all")
@internal
pub fn delete_all(ets: EtsReference) -> Result(Nil, ShelfError)

@external(erlang, "shelf_ffi", "save")
@internal
pub fn save(ets: EtsReference, dets: DetsReference) -> Result(Nil, ShelfError)

@external(erlang, "shelf_ffi", "sync_dets")
@internal
pub fn sync_dets(
  ets: EtsReference,
  dets: DetsReference,
) -> Result(Nil, ShelfError)

// ── Targeted DETS operations (for WriteThrough mode) ────────────────────

@external(erlang, "shelf_ffi", "validate_write_access")
@internal
pub fn validate_write_access(ets: EtsReference) -> Result(Nil, ShelfError)

@external(erlang, "shelf_ffi", "dets_insert")
@internal
pub fn dets_insert(
  ets: EtsReference,
  dets: DetsReference,
  object: #(k, v),
) -> Result(Nil, ShelfError)

@external(erlang, "shelf_ffi", "dets_insert_new")
@internal
pub fn dets_insert_new(
  ets: EtsReference,
  dets: DetsReference,
  object: #(k, v),
) -> Result(Nil, ShelfError)

@external(erlang, "shelf_ffi", "dets_insert_list")
@internal
pub fn dets_insert_list(
  ets: EtsReference,
  dets: DetsReference,
  objects: List(#(k, v)),
) -> Result(Nil, ShelfError)

@external(erlang, "shelf_ffi", "dets_delete_key")
@internal
pub fn dets_delete_key(
  ets: EtsReference,
  dets: DetsReference,
  key: k,
) -> Result(Nil, ShelfError)

@external(erlang, "shelf_ffi", "dets_delete_object")
@internal
pub fn dets_delete_object(
  ets: EtsReference,
  dets: DetsReference,
  key: k,
  value: v,
) -> Result(Nil, ShelfError)

@external(erlang, "shelf_ffi", "dets_delete_all")
@internal
pub fn dets_delete_all(
  ets: EtsReference,
  dets: DetsReference,
) -> Result(Nil, ShelfError)
