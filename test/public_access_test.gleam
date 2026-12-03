import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/order
import gleam/result
import gleam/string
import shelf
import shelf/bag
import shelf/duplicate_bag
import shelf/set
import storage_safety_test
import test_helper

@external(erlang, "storage_safety_test_ffi", "in_other_process")
fn in_other_process(fun: fn() -> a) -> a

@external(erlang, "storage_safety_test_ffi", "with_read_only")
fn with_read_only(table: set.PersistentSet(k, v), fun: fn() -> a) -> a

@external(erlang, "public_access_test_ffi", "assert_waits")
fn assert_waits(table: set.PersistentSet(k, v), fun: fn() -> a) -> a

@external(erlang, "public_access_test_ffi", "after_writer_exit")
fn after_writer_exit(table: set.PersistentSet(k, v), fun: fn() -> a) -> a

@external(erlang, "public_access_test_ffi", "after_writer_exception")
fn after_writer_exception(table: set.PersistentSet(k, v), fun: fn() -> a) -> a

@external(erlang, "public_access_test_ffi", "counter_in_other_process")
fn counter_in_other_process(
  table: set.PersistentSet(k, v),
  key: k,
  increment: Int,
) -> Result(Int, shelf.ShelfError)

@external(erlang, "public_access_test_ffi", "assert_gate_held")
fn assert_gate_held(table: set.PersistentSet(k, v)) -> Nil

@external(erlang, "public_access_test_ffi", "legacy_handle")
fn released_set(
  table: set.PersistentSet(k, v),
  mode: shelf.WriteMode,
) -> set.PersistentSet(k, v)

@external(erlang, "public_access_test_ffi", "legacy_handle")
fn released_bag(
  table: bag.PersistentBag(k, v),
  mode: shelf.WriteMode,
) -> bag.PersistentBag(k, v)

@external(erlang, "public_access_test_ffi", "legacy_handle")
fn released_duplicate_bag(
  table: duplicate_bag.PersistentDuplicateBag(k, v),
  mode: shelf.WriteMode,
) -> duplicate_bag.PersistentDuplicateBag(k, v)

pub fn live_upgrade_preserves_released_table_handles_test() -> Nil {
  use directory <- storage_safety_test.with_directory()
  use mode <- list.each([shelf.WriteBack, shelf.WriteThrough])
  let config = fn(file) {
    shelf.config("upgrade", file, directory) |> shelf.write_mode(mode)
  }
  let assert Ok(table) =
    set.open_config(config("set"), decode.string, decode.int)
  let table = released_set(table, mode)
  let assert Ok(Nil) = set.insert(table, "key", 1)
  let assert Ok(Nil) = set.close(table)

  let assert Ok(table) =
    bag.open_config(config("bag"), decode.string, decode.int)
  let table = released_bag(table, mode)
  let assert Ok(Nil) = bag.insert(table, "key", 1)
  let assert Ok(Nil) = bag.close(table)

  let assert Ok(table) =
    duplicate_bag.open_config(config("duplicates"), decode.string, decode.int)
  let table = released_duplicate_bag(table, mode)
  let assert Ok(Nil) = duplicate_bag.insert(table, "key", 1)
  assert duplicate_bag.close(table) == Ok(Nil)
}

fn configurations(
  fun: fn(String, shelf.Config, shelf.WriteMode) -> Nil,
) -> Nil {
  use directory <- storage_safety_test.with_directory()
  [shelf.WriteBack, shelf.WriteThrough]
  |> list.each(fn(mode) {
    [shelf.Serialized, shelf.CallerManaged]
    |> list.each(fn(concurrency) {
      let config =
        shelf.config("public", "table.dets", base_directory: directory)
        |> shelf.access_mode(shelf.Public)
        |> shelf.write_mode(mode)
        |> shelf.write_through_concurrency(concurrency)
      fun(directory, config, mode)
    })
  })
}

fn verify_set(
  table: set.PersistentSet(String, Int),
  mode: shelf.WriteMode,
  expected: List(#(String, Int)),
) -> Nil {
  verify_entries(table, mode, set.to_list, set.reload, expected)
}

fn verify_entries(
  table: table,
  mode: shelf.WriteMode,
  read: fn(table) -> Result(List(#(String, Int)), shelf.ShelfError),
  reload: fn(table) -> Result(Nil, shelf.ShelfError),
  expected: List(#(String, Int)),
) -> Nil {
  let compare = fn(a: #(String, Int), b: #(String, Int)) {
    string.compare(a.0, b.0) |> order.break_tie(int.compare(a.1, b.1))
  }
  let expected = list.sort(expected, compare)
  let check = fn() {
    let assert Ok(entries) = read(table)
    assert list.sort(entries, compare) == expected
  }
  check()
  case mode {
    shelf.WriteThrough -> {
      let assert Ok(Nil) = reload(table)
      check()
    }
    shelf.WriteBack -> Nil
  }
}

pub fn public_set_mutations_work_from_other_processes_test() -> Nil {
  use _directory, config, mode <- configurations()
  let assert Ok(table) = set.open_config(config, decode.string, decode.int)
  assert in_other_process(fn() { set.insert(table, "key", 1) }) == Ok(Nil)
  verify_set(table, mode, [#("key", 1)])
  assert in_other_process(fn() {
      set.insert_list(table, [#("key", 2), #("other", 3)])
    })
    == Ok(Nil)
  verify_set(table, mode, [#("key", 2), #("other", 3)])
  assert in_other_process(fn() { set.insert_new(table, "key", 99) })
    == Error(shelf.KeyAlreadyPresent)
  assert in_other_process(fn() { set.insert_new(table, "new", 4) }) == Ok(Nil)
  assert in_other_process(fn() { set.update_counter(table, "key", 3) }) == Ok(5)
  verify_set(table, mode, [#("key", 5), #("other", 3), #("new", 4)])
  assert in_other_process(fn() { set.update_counter(table, "missing", 1) })
    == Error(shelf.NotFound)
  assert in_other_process(fn() { set.delete_object(table, "key", 99) })
    == Ok(Nil)
  verify_set(table, mode, [#("key", 5), #("other", 3), #("new", 4)])
  assert in_other_process(fn() { set.delete_object(table, "key", 5) })
    == Ok(Nil)
  assert in_other_process(fn() { set.delete_key(table, "other") }) == Ok(Nil)
  verify_set(table, mode, [#("new", 4)])
  assert in_other_process(fn() { set.delete_all(table) }) == Ok(Nil)
  verify_set(table, mode, [])
  let assert Ok(Nil) = set.close(table)
  Nil
}

pub fn public_bag_mutations_preserve_distinct_values_test() -> Nil {
  use _directory, config, mode <- configurations()
  let assert Ok(table) = bag.open_config(config, decode.string, decode.int)
  let verify = verify_entries(table, mode, bag.to_list, bag.reload, _)
  assert in_other_process(fn() { bag.insert(table, "key", 1) }) == Ok(Nil)
  verify([#("key", 1)])
  assert in_other_process(fn() {
      bag.insert_list(table, [#("key", 1), #("key", 2), #("other", 3)])
    })
    == Ok(Nil)
  verify([#("key", 1), #("key", 2), #("other", 3)])
  assert in_other_process(fn() { bag.delete_object(table, "key", 1) })
    == Ok(Nil)
  verify([#("key", 2), #("other", 3)])
  assert in_other_process(fn() { bag.delete_key(table, "other") }) == Ok(Nil)
  verify([#("key", 2)])
  assert in_other_process(fn() { bag.delete_all(table) }) == Ok(Nil)
  verify([])
  let assert Ok(Nil) = bag.close(table)
  Nil
}

pub fn public_duplicate_bag_mutations_preserve_duplicates_test() -> Nil {
  use _directory, config, mode <- configurations()
  let assert Ok(table) =
    duplicate_bag.open_config(config, decode.string, decode.int)
  let verify = verify_entries(
    table,
    mode,
    duplicate_bag.to_list,
    duplicate_bag.reload,
    _,
  )
  assert in_other_process(fn() { duplicate_bag.insert(table, "key", 1) })
    == Ok(Nil)
  verify([#("key", 1)])
  assert in_other_process(fn() {
      duplicate_bag.insert_list(table, [
        #("key", 1),
        #("key", 2),
        #("other", 3),
      ])
    })
    == Ok(Nil)
  verify([#("key", 1), #("key", 1), #("key", 2), #("other", 3)])
  assert in_other_process(fn() { duplicate_bag.delete_object(table, "key", 1) })
    == Ok(Nil)
  verify([#("key", 2), #("other", 3)])
  assert in_other_process(fn() { duplicate_bag.delete_key(table, "other") })
    == Ok(Nil)
  verify([#("key", 2)])
  assert in_other_process(fn() { duplicate_bag.delete_all(table) }) == Ok(Nil)
  verify([])
  let assert Ok(Nil) = duplicate_bag.close(table)
  Nil
}

pub fn public_lifecycle_operations_remain_owner_only_test() -> Nil {
  use directory, config, _mode <- configurations()
  let assert Ok(table) = set.open_config(config, decode.string, decode.int)
  [set.save, set.reload, set.sync, set.close]
  |> list.each(fn(operation) {
    assert in_other_process(fn() { operation(table) }) == Error(shelf.NotOwner)
  })
  let assert Ok(Nil) = set.close(table)
  test_helper.cleanup(directory <> "/table.dets")
  let assert Ok(table) = bag.open_config(config, decode.string, decode.int)
  [bag.save, bag.reload, bag.sync, bag.close]
  |> list.each(fn(operation) {
    assert in_other_process(fn() { operation(table) }) == Error(shelf.NotOwner)
  })
  let assert Ok(Nil) = bag.close(table)
  test_helper.cleanup(directory <> "/table.dets")
  let assert Ok(table) =
    duplicate_bag.open_config(config, decode.string, decode.int)
  [
    duplicate_bag.save,
    duplicate_bag.reload,
    duplicate_bag.sync,
    duplicate_bag.close,
  ]
  |> list.each(fn(operation) {
    assert in_other_process(fn() { operation(table) }) == Error(shelf.NotOwner)
  })
  let assert Ok(Nil) = duplicate_bag.close(table)
  test_helper.cleanup(directory <> "/table.dets")
}

pub fn configured_scopes_preserve_public_access_and_coordination_test() -> Nil {
  use directory, config, mode <- configurations()
  let assert Ok(closed_set) = {
    use table <- set.with_table_config(
      config,
      decode.string,
      decode.int,
      map_error: fn(error) { error },
    )
    assert in_other_process(fn() { set.insert(table, "key", 1) }) == Ok(Nil)
    assert in_other_process(fn() { set.close(table) }) == Error(shelf.NotOwner)
    case mode {
      shelf.WriteThrough -> {
        let assert Ok(Nil) = case shelf.get_write_through_concurrency(config) {
          shelf.Serialized ->
            assert_waits(table, fn() { set.insert(table, "key", 2) })
          shelf.CallerManaged -> set.insert(table, "key", 2)
        }
        assert set.reload(table) == Ok(Nil)
        assert set.lookup(table, "key") == Ok(2)
      }
      shelf.WriteBack -> Nil
    }
    Ok(table)
  }
  assert set.size(closed_set) == Error(shelf.TableClosed)
  test_helper.cleanup(directory <> "/table.dets")

  let assert Ok(closed_bag) = {
    use table <- bag.with_table_config(
      config,
      decode.string,
      decode.int,
      map_error: fn(error) { error },
    )
    assert in_other_process(fn() { bag.insert(table, "key", 1) }) == Ok(Nil)
    assert in_other_process(fn() { bag.close(table) }) == Error(shelf.NotOwner)
    case mode {
      shelf.WriteThrough -> {
        assert bag.reload(table) == Ok(Nil)
      }
      shelf.WriteBack -> Nil
    }
    assert bag.lookup(table, "key") == Ok([1])
    Ok(table)
  }
  assert bag.size(closed_bag) == Error(shelf.TableClosed)
  test_helper.cleanup(directory <> "/table.dets")

  let assert Ok(closed_duplicate_bag) = {
    use table <- duplicate_bag.with_table_config(
      config,
      decode.string,
      decode.int,
      map_error: fn(error) { error },
    )
    assert in_other_process(fn() {
        duplicate_bag.insert_list(table, [#("key", 1), #("key", 1)])
      })
      == Ok(Nil)
    assert in_other_process(fn() { duplicate_bag.close(table) })
      == Error(shelf.NotOwner)
    case mode {
      shelf.WriteThrough -> {
        assert duplicate_bag.reload(table) == Ok(Nil)
      }
      shelf.WriteBack -> Nil
    }
    assert duplicate_bag.lookup(table, "key") == Ok([1, 1])
    Ok(table)
  }
  assert duplicate_bag.size(closed_duplicate_bag) == Error(shelf.TableClosed)
  test_helper.cleanup(directory <> "/table.dets")
}

fn mutations() -> List(
  fn(set.PersistentSet(String, Int)) -> Result(Nil, shelf.ShelfError),
) {
  [
    fn(table) { set.insert(table, "key", 9) },
    fn(table) { set.insert_list(table, [#("key", 9)]) },
    fn(table) { set.insert_new(table, "new", 9) },
    fn(table) { set.delete_key(table, "key") },
    fn(table) { set.delete_object(table, "key", 1) },
    set.delete_all,
    fn(table) {
      set.update_counter(table, "key", 1) |> result.map(fn(_) { Nil })
    },
  ]
}

pub fn stale_public_handles_cannot_write_to_replacement_test() -> Nil {
  use _directory, config, mode <- configurations()
  let assert Ok(stale) = set.open_config(config, decode.string, decode.int)
  let assert Ok(Nil) = set.close(stale)
  let assert Ok(table) = set.open_config(config, decode.string, decode.int)
  let assert Ok(Nil) = set.insert(table, "key", 1)
  mutations()
  |> list.each(fn(mutate) {
    assert in_other_process(fn() { mutate(stale) }) == Error(shelf.TableClosed)
    verify_set(table, mode, [#("key", 1)])
  })
  let assert Ok(Nil) = set.close(table)
  Nil
}

pub fn public_write_through_failure_preserves_ets_test() -> Nil {
  use directory <- storage_safety_test.with_directory()
  [shelf.Serialized, shelf.CallerManaged]
  |> list.each(fn(concurrency) {
    let config =
      shelf.config("failure", "failure.dets", base_directory: directory)
      |> shelf.access_mode(shelf.Public)
      |> shelf.write_mode(shelf.WriteThrough)
      |> shelf.write_through_concurrency(concurrency)
    let assert Ok(table) = set.open_config(config, decode.string, decode.int)
    let assert Ok(Nil) = set.insert(table, "key", 1)
    mutations()
    |> list.each(fn(mutate) {
      with_read_only(table, fn() {
        let assert Error(_) = in_other_process(fn() { mutate(table) })
        assert set.to_list(table) == Ok([#("key", 1)])
      })
      verify_set(table, shelf.WriteThrough, [#("key", 1)])
    })
    let assert Ok(Nil) = set.close(table)
  })
}

fn parallel(count: Int, fun: fn(Int) -> a) -> List(a) {
  let ready = process.new_subject()
  let results = process.new_subject()
  let workers = int.range(count, 0, [], list.prepend)
  workers
  |> list.each(fn(index) {
    process.spawn(fn() {
      let start = process.new_subject()
      process.send(ready, start)
      let assert Ok(Nil) = process.receive(start, 5000)
      process.send(results, fun(index))
    })
  })
  let starts =
    list.map(workers, fn(_) {
      let assert Ok(start) = process.receive(ready, 5000)
      start
    })
  list.each(starts, fn(start) { process.send(start, Nil) })
  list.map(workers, fn(_) {
    let assert Ok(result) = process.receive(results, 30_000)
    result
  })
}

pub fn public_write_through_serializes_compound_writes_by_default_test() -> Nil {
  use directory <- storage_safety_test.with_directory()
  let config =
    shelf.config("concurrent", "concurrent.dets", base_directory: directory)
    |> shelf.access_mode(shelf.Public)
    |> shelf.write_mode(shelf.WriteThrough)
  let assert Ok(table) = set.open_config(config, decode.string, decode.int)
  let results =
    parallel(6, fn(index) { set.insert_new(table, "winner", index) })
  assert list.length(list.filter(results, result.is_ok)) == 1
  assert list.length(
      list.filter(results, fn(result) {
        result == Error(shelf.KeyAlreadyPresent)
      }),
    )
    == 5
  let assert Ok(winner) = set.lookup(table, "winner")
  verify_set(table, shelf.WriteThrough, [#("winner", winner)])
  let assert Ok(Nil) = set.insert(table, "counter", 0)
  let results =
    parallel(6, fn(_) {
      int.range(8, 0, [], list.prepend)
      |> list.try_each(fn(_) {
        set.update_counter(table, "counter", 1) |> result.map(fn(_) { Nil })
      })
    })
  assert list.all(results, fn(result) { result == Ok(Nil) })
  verify_set(table, shelf.WriteThrough, [#("winner", winner), #("counter", 48)])
  let results = parallel(6, fn(index) { set.insert(table, "shared", index) })
  assert list.all(results, fn(result) { result == Ok(Nil) })
  let assert Ok(shared) = set.lookup(table, "shared")
  verify_set(table, shelf.WriteThrough, [
    #("winner", winner),
    #("counter", 48),
    #("shared", shared),
  ])
  let assert Ok(Nil) = set.close(table)
  Nil
}

pub fn public_write_back_persists_only_when_saved_test() -> Nil {
  use directory <- storage_safety_test.with_directory()
  let config =
    shelf.config("write_back", "write_back.dets", base_directory: directory)
    |> shelf.access_mode(shelf.Public)
  let assert Ok(table) = set.open_config(config, decode.string, decode.int)
  assert in_other_process(fn() { set.insert(table, "unsaved", 1) }) == Ok(Nil)
  let assert Ok(Nil) = set.reload(table)
  assert set.lookup(table, "unsaved") == Error(shelf.NotFound)
  assert in_other_process(fn() { set.insert(table, "saved", 2) }) == Ok(Nil)
  let assert Ok(Nil) = set.save(table)
  let assert Ok(Nil) = set.close(table)
  let assert Ok(table) = set.open_config(config, decode.string, decode.int)
  assert set.lookup(table, "saved") == Ok(2)
  let assert Ok(Nil) = set.close(table)
  Nil
}

pub fn serialized_mutations_and_lifecycle_share_a_recoverable_gate_test() -> Nil {
  use directory <- storage_safety_test.with_directory()
  let config =
    shelf.config("gate", "gate.dets", base_directory: directory)
    |> shelf.access_mode(shelf.Public)
    |> shelf.write_mode(shelf.WriteThrough)
  let assert Ok(table) = set.open_config(config, decode.string, decode.int)
  assert assert_waits(table, fn() { set.insert(table, "key", 1) }) == Ok(Nil)
  assert assert_waits(table, fn() { set.insert_new(table, "new", 2) })
    == Ok(Nil)
  assert assert_waits(table, fn() { set.update_counter(table, "key", 1) })
    == Ok(2)
  [set.save, set.reload, set.sync]
  |> list.each(fn(operation) {
    assert assert_waits(table, fn() { operation(table) }) == Ok(Nil)
  })
  assert after_writer_exit(table, fn() { set.insert(table, "after_exit", 3) })
    == Ok(Nil)
  assert after_writer_exception(table, fn() {
      set.insert(table, "after_exception", 4)
    })
    == Ok(Nil)
  verify_set(table, shelf.WriteThrough, [
    #("key", 2),
    #("new", 2),
    #("after_exit", 3),
    #("after_exception", 4),
  ])
  assert assert_waits(table, fn() { set.close(table) }) == Ok(Nil)
}

pub fn public_non_owner_counter_data_errors_are_not_ownership_errors_test() -> Nil {
  use _directory, config, _mode <- configurations()
  let assert Ok(table) = set.open_config(config, decode.string, decode.string)
  let assert Ok(Nil) = set.insert(table, "key", "not an integer")
  let assert Error(shelf.ErlangError(detail)) =
    counter_in_other_process(table, "key", 1)
  assert string.contains(detail, "not an integer")
  assert counter_in_other_process(table, "missing", 1) == Error(shelf.NotFound)
  assert set.lookup(table, "key") == Ok("not an integer")
  let assert Ok(Nil) = set.close(table)
  assert counter_in_other_process(table, "key", 1) == Error(shelf.TableClosed)
}

pub fn serialized_reload_decoder_can_sync_but_cannot_modify_its_table_test() -> Nil {
  use directory <- storage_safety_test.with_directory()
  let handles: process.Subject(set.PersistentSet(String, Int)) =
    process.new_subject()
  let value_decoder =
    decode.map(decode.int, fn(value) {
      let assert Ok(table) = process.receive(handles, 0)
      assert set.sync(table) == Ok(Nil)
      assert_gate_held(table)
      let assert Error(shelf.ErlangError(_)) = set.insert(table, "key", 2)
      let assert Error(shelf.ErlangError(_)) = set.save(table)
      let assert Error(shelf.ErlangError(_)) = set.close(table)
      let assert Error(shelf.ErlangError(_)) = set.reload(table)
      value
    })
  let config =
    shelf.config("nested", "nested.dets", base_directory: directory)
    |> shelf.access_mode(shelf.Public)
    |> shelf.write_mode(shelf.WriteThrough)
  let assert Ok(table) = set.open_config(config, decode.string, value_decoder)
  let assert Ok(Nil) = set.insert(table, "key", 1)
  process.send(handles, table)
  let assert Ok(Nil) = set.reload(table)
  assert set.lookup(table, "key") == Ok(1)
  process.send(handles, table)
  assert set.reload(table) == Ok(Nil)
  assert set.lookup(table, "key") == Ok(1)
  assert in_other_process(fn() { set.insert(table, "key", 2) }) == Ok(Nil)
  let assert Ok(Nil) = set.close(table)
  Nil
}

@external(erlang, "public_access_test_ffi", "teardown_before_release")
fn teardown_before_release(
  table: set.PersistentSet(k, v),
  start_close: fn() -> Nil,
  start_writer: fn() -> process.Pid,
) -> Bool

@external(erlang, "public_access_test_ffi", "write_gate")
fn write_gate(table: set.PersistentSet(k, v)) -> process.Pid

@external(erlang, "filesystem_alias_test_ffi", "hardlink")
fn hardlink(target: String, alias: String) -> Nil

fn scoped_close_config(directory: String, filename: String) -> shelf.Config {
  shelf.config("scoped close", filename, directory)
  |> shelf.access_mode(shelf.Public)
  |> shelf.write_mode(shelf.WriteThrough)
  |> shelf.write_through_concurrency(shelf.Serialized)
}

// Keep a link to the writable DETS inode, but make the final snapshot's
// metadata read fail with ENOENT. This does not depend on uid or chmod.
fn hide_original(directory: String) -> Nil {
  hardlink(directory <> "/original", directory <> "/saved")
  let assert Ok(Nil) = test_helper.delete_file(directory <> "/original")
  Nil
}

pub fn scoped_close_rejects_queued_writer_after_failed_save_test() -> Nil {
  use directory <- storage_safety_test.with_directory()
  let config = scoped_close_config(directory, "original")
  let ready = process.new_subject()
  let closed = process.new_subject()
  let written = process.new_subject()
  let _owner =
    process.spawn(fn() {
      let result = {
        use table <- set.with_table_config(
          config,
          decode.string,
          decode.int,
          fn(e) { e },
        )
        let assert Ok(Nil) = set.insert(table, "key", 1)
        hide_original(directory)
        let finish = process.new_subject()
        process.send(ready, #(table, finish))
        let assert Ok(Nil) = process.receive(finish, 5000)
        Ok(Nil)
      }
      process.send(closed, result)
    })
  let assert Ok(#(table, finish)) = process.receive(ready, 5000)
  let held =
    teardown_before_release(table, fn() { process.send(finish, Nil) }, fn() {
      process.spawn(fn() { process.send(written, set.insert(table, "key", 2)) })
    })
  let assert Ok(Error(shelf.FileError(detail))) = process.receive(closed, 5000)
  assert string.contains(detail, "enoent")
  let assert Ok(writer_result) = process.receive(written, 5000)
  let assert Ok(reopened) =
    set.open_config(
      scoped_close_config(directory, "saved"),
      decode.string,
      decode.int,
    )
  let persisted = set.lookup(reopened, "key")
  let assert Ok(Nil) = set.close(reopened)
  assert #(held, writer_result, persisted)
    == #(True, Error(shelf.TableClosed), Ok(1))
}

pub fn explicit_close_remains_retryable_after_failed_save_test() -> Nil {
  use directory <- storage_safety_test.with_directory()
  let config = scoped_close_config(directory, "original")
  let assert Ok(table) = set.open_config(config, decode.string, decode.int)
  hide_original(directory)
  let assert Error(shelf.FileError(detail)) = set.close(table)
  assert string.contains(detail, "enoent")
  assert in_other_process(fn() { set.insert(table, "after failure", 2) })
    == Ok(Nil)
  hardlink(directory <> "/saved", directory <> "/original")
  let assert Ok(Nil) = set.close(table)
  let assert Ok(reopened) = set.open_config(config, decode.string, decode.int)
  assert set.lookup(reopened, "after failure") == Ok(2)
  assert set.close(reopened) == Ok(Nil)
}

pub fn scoped_close_force_cleans_when_gate_is_already_down_test() -> Nil {
  use directory <- storage_safety_test.with_directory()
  let config = scoped_close_config(directory, "original")
  let captured = process.new_subject()
  let result = {
    use table <- set.with_table_config(config, decode.string, decode.int, fn(e) {
      e
    })
    let gate = write_gate(table)
    let monitor = process.monitor(gate)
    process.kill(gate)
    test_helper.await_guardian(monitor, gate)
    process.send(captured, table)
    Ok(Nil)
  }
  let assert Error(shelf.ErlangError(detail)) = result
  assert string.contains(detail, "write_gate_down")
  let assert Ok(table) = process.receive(captured, 0)
  assert set.size(table) == Error(shelf.TableClosed)
  let assert Ok(reopened) = set.open_config(config, decode.string, decode.int)
  assert set.close(reopened) == Ok(Nil)
}
