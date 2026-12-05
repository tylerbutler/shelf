import gleam/dynamic/decode

@external(erlang, "registry_startup_test_ffi", "run")
fn run(decoder: decode.Decoder(String)) -> Nil

pub fn interrupted_registry_startup_test() -> Nil {
  run(decode.string)
}
