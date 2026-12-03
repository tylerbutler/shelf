-module(public_access_test_ffi).
-export([assert_waits/2, assert_bypasses/2,
         after_writer_exit/2, after_writer_exception/2,
         counter_in_other_process/3, assert_gate_held/1]).

-define(TIMEOUT, 5000).

%% Gleam signatures for all four helpers: fn(table, fn() -> a) -> a.
%% Table is a public persistent set/bag/duplicate_bag handle. Callbacks run
%% in the calling process, so owner-only lifecycle operations stay valid.
%% Assertions raise on failure; callback results/exceptions are unchanged.
assert_waits(Table, Fun) ->
    with_held_gate(Table, waits, Fun).

assert_bypasses(Table, Fun) ->
    with_held_gate(Table, bypasses, Fun).

ets_ref(Table) when is_tuple(Table), tuple_size(Table) =:= 7 ->
    element(2, Table).

%% Gleam: fn(PersistentSet(k, v), k, Int) -> Result(Int, ShelfError).
%% Unlike set.update_counter, the fixture accepts non-integer value types so
%% a public non-owner's data-error classification can be tested from Gleam.
counter_in_other_process(Table, Key, Increment) ->
    Ets = ets_ref(Table),
    storage_safety_test_ffi:in_other_process(fun() ->
        shelf_ffi:update_counter(Ets, Key, Increment)
    end).

%% Gleam: fn(table) -> Nil. Call from inside an already-held gate, including
%% a reload decoder after a nested sync. Never wait for that gate to release.
assert_gate_held(Table) ->
    Ets = ets_ref(Table),
    Tag = make_ref(),
    {Waiter, Monitor} = spawn_monitor(fun() ->
        receive {Tag, start} -> ok
        after ?TIMEOUT -> error(gate_probe_not_started)
        end,
        Lock = {{shelf_write_access, Ets}, self()},
        case global:set_lock(Lock, [node()], 0) of
            false -> ok;
            true ->
                global:del_lock(Lock, [node()]),
                error(gate_was_not_held)
        end
    end),
    try
        1 = erlang:trace(Waiter, true, [send, 'receive']),
        Waiter ! {Tag, start},
        ReplyTag = receive
            {trace, Waiter, send, {'$gen_call', {Waiter, Reply},
                {set_lock, {{shelf_write_access, Ets}, Waiter}}}, _} ->
                Reply;
            {'DOWN', Monitor, process, Waiter, Reason} when Reason =/= normal ->
                error({gate_probe_failed, Reason})
        after ?TIMEOUT -> error(gate_probe_request_not_observed)
        end,
        receive
            {trace, Waiter, 'receive', {ReplyTag, false}} -> ok;
            {trace, Waiter, 'receive', {ReplyTag, true}} ->
                error(gate_was_not_held);
            {'DOWN', Monitor, process, Waiter, Reason2} when Reason2 =/= normal ->
                error({gate_probe_failed, Reason2})
        after ?TIMEOUT -> error(gate_probe_denial_not_observed)
        end,
        await_normal(Waiter, Monitor),
        nil
    after
        stop_worker(Waiter, Monitor),
        Delivered = erlang:trace_delivered(Waiter),
        receive {trace_delivered, Waiter, Delivered} -> ok
        after ?TIMEOUT -> error(gate_probe_trace_cleanup_timeout)
        end,
        flush_trace(Waiter)
    end.

flush_trace(Pid) ->
    receive
        {trace, Pid, send, _, _} -> flush_trace(Pid);
        {trace, Pid, 'receive', _} -> flush_trace(Pid)
    after 0 -> ok
    end.

with_held_gate(Table, Expectation, Fun) ->
    Ets = ets_ref(Table),
    Parent = self(),
    Tag = make_ref(),
    {Holder, Monitor} = spawn_monitor(fun() ->
        ParentMonitor = monitor(process, Parent),
        {ok, nil} = shelf_ffi:with_write_access(
            Ets, write_through, serialized, fun() ->
                Parent ! {Tag, held},
                case Expectation of
                    waits ->
                        await_denial(Parent, ParentMonitor, Ets, Tag);
                    bypasses ->
                        receive
                            {Tag, finished} -> ok;
                            {'DOWN', ParentMonitor, process, Parent, Reason} ->
                                exit({fixture_caller_died, Reason})
                        after ?TIMEOUT -> error(callback_did_not_bypass_gate)
                        end
                end,
                {ok, nil}
            end),
        demonitor(ParentMonitor, [flush])
    end),
    try
        await_held(Holder, Monitor, Tag),
        case Expectation of
            waits ->
                1 = erlang:trace(self(), true,
                    [send, 'receive', {tracer, Holder}]);
            bypasses -> ok
        end,
        Result = Fun(),
        disable_trace(Expectation),
        Holder ! {Tag, finished},
        await_normal(Holder, Monitor),
        Result
    after
        disable_trace(Expectation),
        stop_worker(Holder, Monitor),
        flush_tag(Tag)
    end.

await_denial(Parent, ParentMonitor, Ets, Tag) ->
    Lock = {{shelf_write_access, Ets}, Parent},
    %% Trace only this caller: no VM-wide trace patterns or server suspension.
    %% A request alone is insufficient: wait for the corresponding denial
    %% while the holder is still inside the native wrapper's callback.
    receive
        {trace, Parent, send,
            {'$gen_call', {Parent, ReplyTag}, {set_lock, Lock}}, _} ->
            receive
                {trace, Parent, 'receive', {ReplyTag, false}} -> ok;
                {'DOWN', ParentMonitor, process, Parent, Reason} ->
                    exit({fixture_caller_died, Reason})
            after ?TIMEOUT -> error(lock_denial_not_observed)
            end;
        {Tag, finished} -> error(callback_did_not_wait_for_gate);
        {'DOWN', ParentMonitor, process, Parent, Reason} ->
            exit({fixture_caller_died, Reason})
    after ?TIMEOUT -> error(lock_request_not_observed)
    end.

disable_trace(waits) ->
    erlang:trace(self(), false, [send, 'receive']),
    ok;
disable_trace(bypasses) -> ok.

after_writer_exit(Table, Fun) ->
    after_writer_release(Table, killed, Fun).

after_writer_exception(Table, Fun) ->
    after_writer_release(Table, exception, Fun).

after_writer_release(Table, Failure, Fun) ->
    Ets = ets_ref(Table),
    Parent = self(),
    Tag = make_ref(),
    {Writer, Monitor} = spawn_monitor(fun() ->
        try shelf_ffi:with_write_access(Ets, write_through, serialized, fun() ->
            Parent ! {Tag, held},
            receive
                {Tag, fail} -> error({expected_fixture_exception, Tag})
            after ?TIMEOUT -> error(writer_not_released)
            end
        end)
        catch
            %% Intentional exception probe; no other failure is suppressed.
            error:{expected_fixture_exception, Tag} when Failure =:= exception ->
                ok
        end,
        %% Stay alive after catching: otherwise process-death cleanup could
        %% conceal a missing exception-safe unlock in the native wrapper.
        Parent ! {Tag, exception_caught},
        receive {Tag, finish} -> ok
        after ?TIMEOUT -> error(exception_probe_not_joined)
        end
    end),
    try
        await_held(Writer, Monitor, Tag),
        case Failure of
            killed ->
                exit(Writer, kill),
                await_exit(Writer, Monitor, killed);
            exception ->
                Writer ! {Tag, fail},
                receive
                    {Tag, exception_caught} -> ok;
                    {'DOWN', Monitor, process, Writer, Reason} ->
                        error({exception_probe_failed, Reason})
                after ?TIMEOUT -> error(exception_probe_timeout)
                end
        end,
        %% DOWN can precede global's monitor cleanup. Probe until that exact
        %% resource is available, with a monotonic deadline, before Fun runs.
        await_available(Ets, erlang:monotonic_time(millisecond) + ?TIMEOUT),
        case Failure of
            exception ->
                Writer ! {Tag, finish},
                await_normal(Writer, Monitor);
            killed -> ok
        end,
        Fun()
    after
        stop_worker(Writer, Monitor),
        flush_tag(Tag)
    end.

await_available(Ets, Deadline) ->
    Lock = {{shelf_write_access, Ets}, self()},
    case global:set_lock(Lock, [node()], 0) of
        true ->
            global:del_lock(Lock, [node()]),
            ok;
        false ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true ->
                    receive after 1 -> ok end,
                    await_available(Ets, Deadline);
                false -> error(writer_gate_not_released)
            end
    end.

await_held(Pid, Monitor, Tag) ->
    receive
        {Tag, held} -> ok;
        {'DOWN', Monitor, process, Pid, Reason} ->
            error({gate_holder_failed, Reason})
    after ?TIMEOUT -> error(gate_holder_not_ready)
    end.

await_normal(Pid, Monitor) ->
    await_exit(Pid, Monitor, normal).

await_exit(Pid, Monitor, Expected) ->
    receive
        {'DOWN', Monitor, process, Pid, Expected} -> ok;
        {'DOWN', Monitor, process, Pid, Reason} ->
            error({fixture_worker_failed, Reason})
    after ?TIMEOUT -> error(fixture_worker_timeout)
    end.

stop_worker(Pid, Monitor) ->
    %% Use a fresh monitor even if the original DOWN was already consumed.
    CleanupMonitor = monitor(process, Pid),
    exit(Pid, kill),
    receive
        {'DOWN', CleanupMonitor, process, Pid, _} -> ok
    after ?TIMEOUT -> error(fixture_worker_cleanup_timeout)
    end,
    demonitor(Monitor, [flush]),
    ok.

flush_tag(Tag) ->
    receive {Tag, _} -> flush_tag(Tag)
    after 0 -> ok
    end.
