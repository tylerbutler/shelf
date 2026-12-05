-module(registry_startup_test_ffi).
-export([run/1, exercise_startup/2]).

-define(TIMEOUT, 5000).

run(Decoder) ->
    %% Do not reset the registry shared by other tests in this VM.
    {ok, Peer, _} = peer:start_link(#{connection => standard_io,
        args => ["+S", "2:2", "-pa" | code:get_path()]}),
    try
        peer:call(Peer, ?MODULE, exercise_startup, [fixture_base(), Decoder], 15000)
    after
        peer:stop(Peer)
    end.

fixture_base() ->
    case filelib:is_dir("/tmp/gh-aw/agent") of
        true -> <<"/tmp/gh-aw/agent">>;
        false -> <<"build">>
    end.

exercise_startup(Base, Decoder) ->
    Directory = filename:absname(filename:join(Base, iolist_to_binary([
        "shelf_registry_", os:getpid(), "_",
        integer_to_list(erlang:unique_integer([positive]))]))),
    ok = file:make_dir(Directory),
    Parent = self(),
    %% Model the exact old failure state without racing a scheduler: the
    %% first opener registers an idle owner, then dies before requesting ETS.
    Orphan = spawn(fun() -> receive stop -> ok end end),
    try
        {First, FirstMonitor} = spawn_monitor(fun() ->
            true = register(shelf_dets_registry_owner, Orphan),
            Parent ! {interrupted_startup, self()},
            receive continue -> error(unexpected_continuation) end
        end),
        receive {interrupted_startup, First} -> ok
        after ?TIMEOUT -> error(first_opener_timeout)
        end,
        exit(First, kill),
        receive {'DOWN', FirstMonitor, process, First, killed} -> ok
        after ?TIMEOUT -> error(first_opener_did_not_exit)
        end,
        Orphan = whereis(shelf_dets_registry_owner),
        undefined = ets:whereis(shelf_dets_registry),

        %% Both contenders target a file unrelated to the interrupted open.
        %% Keep the winner open until the other attempt has returned.
        Tag = make_ref(),
        Workers = [spawn_monitor(fun() ->
            contender(Parent, Tag, Directory, Decoder)
        end) || _ <- [1, 2]],
        try
            [Pid ! {Tag, start} || {Pid, _} <- Workers],
            Results = lists:sort([open_result(Tag), open_result(Tag)]),
            [name_conflict, opened] = Results,
            Registry = ets:whereis(shelf_dets_registry),
            [Pid ! {Tag, close} || {Pid, _} <- Workers],
            lists:foreach(fun await_normal_exit/1, Workers),
            Registry = ets:whereis(shelf_dets_registry),
            {ok, Table} = open_table(Directory, Decoder),
            {ok, nil} = 'shelf@set':close(Table),
            nil
        after
            [exit(Pid, kill) || {Pid, _} <- Workers]
        end
    after
        exit(Orphan, kill),
        ok = file:del_dir_r(Directory)
    end.

contender(Parent, Tag, Directory, Decoder) ->
    receive {Tag, start} -> ok after ?TIMEOUT -> error(start_timeout) end,
    case open_table(Directory, Decoder) of
        {ok, Table} ->
            Parent ! {Tag, opened},
            receive {Tag, close} -> {ok, nil} = 'shelf@set':close(Table)
            after ?TIMEOUT -> error(close_timeout)
            end;
        {error, Error} -> Parent ! {Tag, Error}
    end.

open_table(Directory, Decoder) ->
    'shelf@set':open(<<"registry test">>, <<"unrelated.dets">>,
                     Directory, Decoder, Decoder).

open_result(Tag) ->
    receive
        {Tag, Result} -> Result;
        {'DOWN', _, process, _, Reason} when Reason =/= normal ->
            error({contender_failed, Reason})
    after ?TIMEOUT -> error(open_result_timeout)
    end.

await_normal_exit({Pid, Monitor}) ->
    receive
        {'DOWN', Monitor, process, Pid, normal} -> ok;
        {'DOWN', Monitor, process, Pid, Reason} -> error({contender_failed, Reason})
    after ?TIMEOUT -> error(contender_exit_timeout)
    end.
