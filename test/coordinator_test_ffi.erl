-module(coordinator_test_ffi).
-export([with_ets/1, assert_fifo/2, await_queued/2, queued_result/2,
         counter_without_value/1]).

-define(TIMEOUT, 3000).

%% Bound even a broken admission call; owner exit cleans up ETS and its gate.
with_ets(Fun) ->
    storage_safety_test_ffi:in_other_process(fun() ->
        Fun(ets:new(coordinator_fixture, [public]))
    end).

%% Admit is the real caller-side write wrapper. Start requests in known order
%% while the parent holds the gate. No scheduling or throughput threshold.
assert_fifo(Gate, Admit) ->
    Counter = atomics:new(1, []),
    Tag = make_ref(),
    Workers = [spawn_monitor(fun() ->
        receive Tag -> ok after ?TIMEOUT -> error(no_holder) end,
        {ok, nil} = Admit(fun() ->
            case atomics:add_get(Counter, 1, 1) of
                1 -> error(second_writer_entered_while_held);
                N when N =:= I + 1 -> {ok, nil};
                N -> error({out_of_order, I, N})
            end
        end)
    end) || I <- lists:seq(0, 32)],
    [Dead | Live] = Workers,
    try
        {ok, nil} = Admit(fun() ->
            lists:foreach(fun({Pid, _}) ->
                Pid ! Tag,
                await_queued(Gate, Pid)
            end, Workers),
            %% Include a dead waiter ahead of the live FIFO.
            exit(element(1, Dead), kill),
            await_exit(Dead, killed),
            1 = atomics:add_get(Counter, 1, 1),
            {ok, nil}
        end),
        lists:foreach(fun(W) -> await_exit(W, normal) end, Live),
        33 = atomics:get(Counter, 1),
        nil
    after
        lists:foreach(fun({Pid, Ref}) -> exit(Pid, kill), demonitor(Ref, [flush]) end, Workers)
    end.

await_exit({Pid, Ref}, Expected) ->
    receive
        {'DOWN', Ref, process, Pid, Expected} -> ok;
        {'DOWN', Ref, process, Pid, Reason} -> error({waiter_failed, Reason})
    after ?TIMEOUT -> error(fifo_handoff_timeout)
    end.

%% Observe only the local test gate, never global or VM-wide trace settings.
await_queued(Gate, Pid) ->
    Ref = monitor(process, Pid),
    try await_queued(Gate, Pid, Ref, erlang:monotonic_time(millisecond) + ?TIMEOUT)
    after demonitor(Ref, [flush])
    end.

await_queued(Gate, Pid, Ref, Deadline) ->
    {monitors, Monitors} = process_info(Gate, monitors),
    case lists:member({process, Pid}, Monitors) of
        true -> ok;
        false ->
            receive
                {'DOWN', Ref, process, Pid, Reason} -> error({not_queued, Reason})
            after 1 ->
                case erlang:monotonic_time(millisecond) < Deadline of
                    true -> await_queued(Gate, Pid, Ref, Deadline);
                    false -> error(writer_did_not_queue)
                end
            end
    end.

%% Apply exactly one transition after a real writer joins the queue. A
%% close stops the guardian from inside the lifecycle callback; that caller
%% must retain its successful result even if the gate is already gone.
queued_result(Ets, Transition) ->
    Parent = self(),
    Guardian = spawn(fun() ->
        Ref = monitor(process, Parent),
        receive stop -> ok; {'DOWN', Ref, process, Parent, _} -> ok end
    end),
    try
        {ok, Gate} = shelf_ffi:new_write_gate(Guardian),
        Tag = make_ref(),
        {Waiter, Mon} = spawn_monitor(fun() ->
            receive {Tag, start} -> ok after ?TIMEOUT -> error(no_holder) end,
            Result = shelf_ffi:with_write_gate(Ets, Gate, write, fun() ->
                error(stale_writer_admitted)
            end),
            Parent ! {Tag, Result}
        end),
        try
            {ok, nil} = shelf_ffi:with_write_gate(Ets, Gate, lifecycle, fun() ->
                Waiter ! {Tag, start},
                await_queued(Gate, Waiter),
                transition(Transition, Ets, Guardian, Gate),
                {ok, nil}
            end),
            receive
                {Tag, Result} -> Result;
                {'DOWN', Mon, process, Waiter, Reason} -> error({waiter_failed, Reason})
            after ?TIMEOUT -> error(waiter_stranded)
            end
        after
            exit(Waiter, kill),
            demonitor(Mon, [flush])
        end
    after
        Guardian ! stop
    end.

transition(protect, Ets, _, _) -> ets:setopts(Ets, {protection, protected});
transition(delete_ets, Ets, _, _) -> ets:delete(Ets);
transition(kill_gate, _, _, Gate) -> exit(Gate, kill);
transition(close, Ets, Guardian, Gate) ->
    ets:delete(Ets),
    stop_guardian(Guardian, Gate);
transition(lose_guardian, _, Guardian, Gate) ->
    stop_guardian(Guardian, Gate).

stop_guardian(Guardian, Gate) ->
    Ref = monitor(process, Gate),
    Guardian ! stop,
    receive {'DOWN', Ref, process, Gate, normal} -> ok
    after ?TIMEOUT -> error(gate_outlived_guardian)
    end.

%% Native code can insert a short tuple in a public table. A second lookup
%% only sees that the key exists; it cannot diagnose the original failure.
counter_without_value(Ets) ->
    true = ets:insert(Ets, {key}),
    shelf_ffi:update_counter(Ets, key, 1).
