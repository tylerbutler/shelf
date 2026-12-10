import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/atom
import shelf
import shelf/set
import shelf_examples/safe_resource
import shelf_examples/schema_migration
import simplifile

pub fn main() -> Nil {
  user_decoder_test()
  migration_value_decoder_test()
}

fn user_decoder_test() -> Nil {
  let decoder = safe_resource.user_decoder()
  let user = atom.create("user") |> atom.to_dynamic
  let legacy = atom.create("legacy_user") |> atom.to_dynamic
  let name = dynamic.string("Alice")
  let score = dynamic.int(42)

  assert decode.run(dynamic.array([user, name, score]), decoder)
    == Ok(safe_resource.User("Alice", 42))
  let assert Error(_) =
    decode.run(dynamic.array([legacy, name, score]), decoder)
  let assert Error(_) =
    decode.run(dynamic.array([user, name, score, dynamic.bool(True)]), decoder)
  Nil
}

fn migration_value_decoder_test() -> Nil {
  // The issue worker permits temporary files only in its scratch directory.
  let base = case simplifile.is_directory("/tmp/gh-aw/agent") {
    Ok(True) -> "/tmp/gh-aw/agent"
    _ -> {
      let assert Ok(cwd) = simplifile.current_directory()
      cwd <> "/build"
    }
  }
  let directory = base <> "/shelf-schema-migration-test"
  let assert Ok(Nil) = simplifile.create_directory(directory)
  let decoder = schema_migration.new_value_decoder()
  let pair = #("u-1", 100)
  let oversized =
    dynamic.array([
      dynamic.string("u-1"),
      dynamic.int(100),
      dynamic.string("extra"),
    ])

  let assert Ok(Nil) = {
    use table <- with_session(directory, "valid.dets", decoder)
    set.insert(table, "alice", pair)
  }
  let round_trip = {
    use table <- with_session(directory, "valid.dets", decoder)
    set.lookup(table, "alice")
  }

  let assert Ok(Nil) = {
    use table <- with_session(directory, "oversized.dets", decode.dynamic)
    set.insert(table, "alice", oversized)
  }
  let rejected =
    with_session(directory, "oversized.dets", decoder, fn(_) { Ok(Nil) })
  let persisted = {
    use table <- with_session(directory, "oversized.dets", decode.dynamic)
    set.to_list(table)
  }

  let assert Ok(Nil) = simplifile.delete(directory)
  assert round_trip == Ok(pair)
  let assert Error(shelf.TypeMismatch([_])) = rejected
  assert persisted == Ok([#("alice", oversized)])
  Nil
}

fn with_session(
  directory: String,
  path: String,
  decoder: decode.Decoder(value),
  run: fn(set.PersistentSet(String, value)) -> Result(result, shelf.ShelfError),
) -> Result(result, shelf.ShelfError) {
  set.with_table(
    name: "schema_migration_test",
    path: path,
    base_directory: directory,
    key: decode.string,
    value: decoder,
    fun: run,
  )
}
