import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/atom
import shelf_examples/safe_resource

pub fn main() -> Nil {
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
