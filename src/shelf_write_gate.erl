%% One unlinked admission server per serialized public WriteThrough table.
%% It never touches ETS/DETS or runs a user callback. Do not restart it:
%% replacing a dead gate could overlap a callback admitted by the old one.
-module(shelf_write_gate).
-behaviour(gen_server).
-export([start/1, acquire/1, release/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-record(gate, {guardian_monitor, holder = none, next = 0, waiting}).

start(Guardian) ->
    gen_server:start(?MODULE, Guardian, []).

acquire(Gate) ->
    Request = gen_server:send_request(Gate, acquire),
    %% Like DETS I/O, never time out and leave a live request behind.
    gen_server:receive_response(Request, infinity).

release(Gate, Ticket) ->
    gen_server:cast(Gate, {release, self(), Ticket}).

init(Guardian) ->
    Monitor = monitor(process, Guardian),
    case is_process_alive(Guardian) of
        true -> {ok, #gate{guardian_monitor = Monitor, waiting = gb_trees:empty()}};
        false -> {stop, {shutdown, guardian_down}}
    end.

handle_call(acquire, {Pid, _}, #gate{holder = {Pid, _}} = State) ->
    {reply, reentrant, State};
handle_call(acquire, From = {Pid, _}, State = #gate{next = Index, waiting = Waiting}) ->
    %% The monitor tag identifies the queue entry even if the caller dies
    %% during a long hold. Remove it by index, without scanning the FIFO
    %% or keeping dead waiters until the next release.
    Ticket = monitor(process, Pid, [{tag, {writer_down, Index}}]),
    Entry = {From, Ticket},
    Next = State#gate{next = Index + 1},
    case State#gate.holder of
        none -> {noreply, grant(Entry, Next)};
        _ -> {noreply, Next#gate{waiting = gb_trees:insert(Index, Entry, Waiting)}}
    end.

handle_cast({release, Pid, Ticket}, #gate{holder = {Pid, Ticket}} = State) ->
    demonitor(Ticket, [flush]),
    handoff(State);
handle_cast(_Stale, State) ->
    {noreply, State}.

handle_info({'DOWN', Ref, process, _, _}, #gate{guardian_monitor = Ref} = State) ->
    {stop, normal, State};
handle_info({{writer_down, _}, Ticket, process, Pid, _}, #gate{holder = {Pid, Ticket}} = State) ->
    handoff(State);
handle_info({{writer_down, Index}, Ticket, process, Pid, _}, State = #gate{waiting = Waiting}) ->
    case gb_trees:lookup(Index, Waiting) of
        {value, {{Pid, _}, Ticket}} ->
            {noreply, State#gate{waiting = gb_trees:delete(Index, Waiting)}};
        _ -> {noreply, State}
    end;
handle_info(_Other, State) ->
    {noreply, State}.

handoff(State = #gate{waiting = Waiting}) ->
    case gb_trees:is_empty(Waiting) of
        true -> {noreply, State#gate{holder = none}};
        false ->
            {_, Entry, Rest} = gb_trees:take_smallest(Waiting),
            {noreply, grant(Entry, State#gate{waiting = Rest})}
    end.

grant({From = {Pid, _}, Ticket}, State) ->
    gen_server:reply(From, {granted, Ticket}),
    State#gate{holder = {Pid, Ticket}}.
