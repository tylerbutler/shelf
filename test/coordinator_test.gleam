import gleam/erlang/process.{type Pid}
import gleam/string
import shelf.{type ShelfError}
import shelf/internal.{
  type EtsReference, type GateOperation, Lifecycle, Sync, Write,
}

@external(erlang, "shelf_ffi", "new_write_gate")
fn new_gate(guardian: Pid) -> Result(Pid, ShelfError)

@external(erlang, "shelf_ffi", "with_write_gate")
fn with_gate(
  ets: EtsReference,
  gate: Pid,
  operation: GateOperation,
  fun: fn() -> Result(a, ShelfError),
) -> Result(a, ShelfError)

@external(erlang, "coordinator_test_ffi", "with_ets")
fn with_ets(fun: fn(EtsReference) -> a) -> a

@external(erlang, "storage_safety_test_ffi", "in_other_process")
fn in_other_process(fun: fn() -> a) -> a

type Admit =
  fn(fn() -> Result(Nil, ShelfError)) -> Result(Nil, ShelfError)

@external(erlang, "coordinator_test_ffi", "assert_fifo")
fn assert_fifo(gate: Pid, admit: Admit) -> Nil

pub fn contenders_enter_in_request_order_test() -> Nil {
  use ets <- with_ets()
  let assert Ok(gate) = new_gate(process.self())
  assert_fifo(gate, fn(fun) { with_gate(ets, gate, Write, fun) })
}

pub fn only_sync_may_reenter_test() -> Nil {
  use ets <- with_ets()
  let owner = process.self()
  let assert Ok(gate) = new_gate(owner)
  let assert Ok(42) =
    with_gate(ets, gate, Lifecycle, fn() {
      assert process.self() == owner
      let assert Error(shelf.ErlangError(_)) =
        with_gate(ets, gate, Write, fn() { panic as "nested write ran" })
      let assert Ok(Nil) = with_gate(ets, gate, Sync, fn() { Ok(Nil) })
      let assert Error(shelf.ErlangError(_)) =
        with_gate(ets, gate, Lifecycle, fn() { panic as "nested lifecycle ran" })
      Ok(42)
    })
  Nil
}

pub fn non_owner_lifecycle_is_denied_before_the_queue_test() -> Nil {
  use ets <- with_ets()
  let assert Ok(gate) = new_gate(process.self())
  let assert Ok(Nil) =
    with_gate(ets, gate, Write, fn() {
      in_other_process(fn() {
        let rejected = fn() { panic as "non-owner callback ran" }
        assert with_gate(ets, gate, Lifecycle, rejected)
          == Error(shelf.NotOwner)
        assert with_gate(ets, gate, Sync, rejected) == Error(shelf.NotOwner)
        Ok(Nil)
      })
    })
  Nil
}

pub fn gate_startup_failure_is_a_typed_error_test() -> Nil {
  let gone = in_other_process(process.self)
  let assert Error(shelf.ErlangError(_)) = new_gate(gone)
  Nil
}

type Transition {
  Protect
  DeleteEts
  KillGate
  Close
  LoseGuardian
}

@external(erlang, "coordinator_test_ffi", "queued_result")
fn queued_result(
  ets: EtsReference,
  transition: Transition,
) -> Result(Nil, ShelfError)

pub fn queued_writer_rechecks_ets_access_test() -> Nil {
  use ets <- with_ets()
  assert queued_result(ets, Protect) == Error(shelf.NotOwner)
}

pub fn queued_writer_rechecks_ets_lifetime_test() -> Nil {
  use ets <- with_ets()
  assert queued_result(ets, DeleteEts) == Error(shelf.TableClosed)
}

pub fn close_succeeds_and_rejects_queued_writer_test() -> Nil {
  use ets <- with_ets()
  assert queued_result(ets, Close) == Error(shelf.TableClosed)
}

pub fn gate_loss_rejects_queued_writer_on_live_ets_test() -> Nil {
  use ets <- with_ets()
  let assert Error(shelf.ErlangError(_)) = queued_result(ets, KillGate)
  let assert Error(shelf.ErlangError(_)) = queued_result(ets, LoseGuardian)
  Nil
}

@external(erlang, "coordinator_test_ffi", "counter_without_value")
fn counter_without_value(ets: EtsReference) -> Result(Int, ShelfError)

pub fn counter_reports_original_badarg_cause_test() -> Nil {
  use ets <- with_ets()
  let assert Error(shelf.ErlangError(detail)) = counter_without_value(ets)
  assert string.contains(detail, "position")
}

// Call the export an already-compiled wrapper uses, not the current Gleam API.
@external(erlang, "shelf@internal", "generic_with_table")
fn released_scope(
  open: fn() -> Result(table, ShelfError),
  close: fn(table) -> Result(Nil, ShelfError),
  cleanup: fn(table) -> Result(Nil, ShelfError),
  fun: fn(table) -> Result(a, ShelfError),
) -> Result(a, ShelfError)

pub fn released_scope_abi_and_callback_semantics_test() -> Nil {
  let open = fn() { Ok(42) }
  let unexpected = fn(_) { panic as "unexpected scope callback" }
  assert released_scope(
      fn() { Error(shelf.NameConflict) },
      unexpected,
      unexpected,
      unexpected,
    )
    == Error(shelf.NameConflict)
  assert released_scope(open, fn(_) { Ok(Nil) }, unexpected, fn(table) {
      Ok(table + 1)
    })
    == Ok(43)

  let events = process.new_subject()
  let close = fn(table) {
    process.send(events, #("close", table))
    Error(shelf.TableClosed)
  }
  let cleanup = fn(table) {
    process.send(events, #("cleanup", table))
    Error(shelf.NotOwner)
  }
  let run = fn(callback) {
    let result =
      released_scope(open, close, cleanup, fn(table) {
        process.send(events, #("callback", table))
        callback()
      })
    assert process.receive(events, 0) == Ok(#("callback", 42))
    assert process.receive(events, 0) == Ok(#("close", 42))
    assert process.receive(events, 0) == Ok(#("cleanup", 42))
    assert process.receive(events, 0) == Error(Nil)
    result
  }
  assert run(fn() { Ok(Nil) }) == Error(shelf.TableClosed)
  assert run(fn() { Error(shelf.NotFound) }) == Error(shelf.NotFound)
  let assert Error(shelf.ErlangError(detail)) =
    run(fn() { panic as "old callback" })
  assert string.contains(detail, "old callback")
}
