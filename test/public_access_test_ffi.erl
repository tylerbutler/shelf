-module(public_access_test_ffi).
-export([assert_waits/2, after_writer_exit/2, after_writer_exception/2,
         counter_in_other_process/3, assert_gate_held/1, legacy_handle/2]).

-define(TIMEOUT, 5000).

legacy_handle({Tag, Ets, Dets, Guardian, _, Decoder}, OldMode)
        when (Tag =:= persistent_set orelse Tag =:= persistent_bag orelse
              Tag =:= persistent_duplicate_bag),
             (OldMode =:= write_back orelse OldMode =:= write_through) ->
    {Tag, Ets, Dets, Guardian, OldMode, Decoder}.

counter_in_other_process({persistent_set, Ets, _, _, _, _}, Key, Increment) ->
    storage_safety_test_ffi:in_other_process(fun() ->
        shelf_ffi:update_counter(Ets, Key, Increment)
    end).

assert_gate_held({_, _, _, _, {serialized_write_through, Gate}, _}) ->
    %% Barrier for any release sent by this caller before the probe.
    _ = sys:get_state(Gate, ?TIMEOUT),
    {monitors, Monitors} = process_info(Gate, monitors),
    true = lists:member({process, self()}, Monitors),
    nil.

assert_waits(Table, Fun) -> with_holder(Table, release, Fun).
after_writer_exit(Table, Fun) -> with_holder(Table, killed, Fun).
after_writer_exception(Table, Fun) -> with_holder(Table, exception, Fun).

%% Run Fun in the caller (potentially the ETS owner). Release/kill the
%% holder only after that caller is observably queued on this table's gate.
with_holder({_, Ets, _, _, {serialized_write_through, Gate}, _}, How, Fun) ->
    Parent = self(),
    Tag = make_ref(),
    {Pid, Ref} = spawn_monitor(fun() ->
        try shelf_ffi:with_write_gate(Ets, Gate, write, fun() ->
            Parent ! {Tag, held},
            coordinator_test_ffi:await_queued(Gate, Parent),
            case How of
                release -> {ok, nil};
                killed -> exit(self(), kill);
                exception -> error({fixture_exception, Tag})
            end
        end) of
            {ok, nil} -> ok
        catch
            error:{fixture_exception, Tag} ->
                %% Stay alive: holder death must not mask a missing unlock.
                receive {Tag, finished} -> ok
                after ?TIMEOUT -> error(exception_probe_timeout)
                end
        end
    end),
    %% Bound a regression that never admits Fun, even on holder death.
    %% Only this fixture's gate is affected; production admission has no timer.
    {ok, Timer} = timer:kill_after(?TIMEOUT, Gate),
    try
        receive
            {Tag, held} -> ok;
            {'DOWN', Ref, process, Pid, R} -> error({holder_not_ready, R})
        after ?TIMEOUT -> error(holder_not_ready)
        end,
        Result = Fun(),
        Pid ! {Tag, finished},
        receive
            {'DOWN', Ref, process, Pid, killed} when How =:= killed -> ok;
            {'DOWN', Ref, process, Pid, normal} when How =/= killed -> ok;
            {'DOWN', Ref, process, Pid, Reason} -> error({holder_failed, Reason})
        after ?TIMEOUT -> error(holder_not_finished)
        end,
        Result
    after
        timer:cancel(Timer),
        exit(Pid, kill),
        demonitor(Ref, [flush])
    end.
