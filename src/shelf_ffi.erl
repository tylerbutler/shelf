-module(shelf_ffi).
-include_lib("kernel/include/file.hrl").
-export([
    open_no_load/3, open_no_load/4,
    new_write_gate/1, with_write_gate/4,
    close/3, cleanup/3,
    insert/3, insert_list/3, insert_new/3,
    lookup_set/2, lookup_bag/2, member/2,
    delete_key/2, delete_object/3, delete_all/1,
    to_list/1, fold/3, size/1,
    save/2, sync_dets/1, sync_dets/2,
    update_counter/3,
    dets_fold_into_ets_strict/3,
    validate_owner/1, validate_write_access/1,
    dets_insert/3, dets_insert_new/3, dets_insert_list/3,
    dets_delete_key/3, dets_delete_object/4, dets_delete_all/2,
    reload_atomic/3,
    validate_path/2, cleanup_snapshot/2,
    normalize_path/1
]).

%% ── DETS path reservations ──────────────────────────────────────────────
%% Each canonical path AND native file identity has a lifetime reservation.
%% Paths are never case-folded or Unicode-normalized. Native DETS
%% accepts arbitrary terms as names: the reference prevents stale cleanup
%% from affecting a replacement, without allocating atoms from paths.
%%
%% The registry ETS table is owned by a dedicated long-lived process
%% (shelf_dets_registry_owner) so it survives the death of any individual
%% caller process.

-define(REGISTRY, shelf_dets_registry).

ensure_registry() ->
    case ets:whereis(?REGISTRY) of
        undefined -> start_registry_owner();
        _ -> ok
    end.

start_registry_owner() ->
    Pid = spawn(fun registry_loop/0),
    try register(shelf_dets_registry_owner, Pid) of
        true ->
            Pid ! {create_registry, self()},
            receive
                {registry_created, Pid} -> ok
            after 5000 ->
                error(registry_timeout)
            end
    catch
        error:badarg ->
            %% Another process won the race to register. Stop the orphan.
            Pid ! stop,
            wait_for_registry(20)
    end.

registry_loop() ->
    receive
        {create_registry, From} ->
            try
                ets:new(?REGISTRY, [set, public, named_table,
                                    {keypos, 1}, {read_concurrency, true}]),
                From ! {registry_created, self()}
            catch
                _:badarg ->
                    %% Table already exists (edge case), still ack.
                    From ! {registry_created, self()}
            end,
            registry_loop();
        stop ->
            ok;
        _ ->
            registry_loop()
    end.

wait_for_registry(0) ->
    error(registry_not_available);
wait_for_registry(N) ->
    case ets:whereis(?REGISTRY) of
        undefined ->
            timer:sleep(50),
            wait_for_registry(N - 1);
        _ ->
            ok
    end.

reserve_path(Path, Name) ->
    case ets:insert_new(?REGISTRY, {Path, Name}) of
        true -> ok;
        false ->
            case ets:lookup(?REGISTRY, Path) of
                [{Path, Name}] -> ok;
                [{Path, {shelf_dets, Owner, _, _} = Previous}] ->
                    %% Native DETS closes asynchronously on owner death.
                    %% Do not reclaim while its file server can still write.
                    case not is_process_alive(Owner) of
                        true ->
                            release_dead_reservation(Path, Previous),
                            reserve_path(Path, Name);
                        false ->
                            case reclaim_closed_identity(Path, Previous) of
                                true -> reserve_path(Path, Name);
                                false -> {error, name_conflict}
                            end
                    end;
                [] -> reserve_path(Path, Name)
            end
    end.

%% An externally closed/deleted native file can leave a live ETS owner and
%% a recycled inode. Reclaim only that retired identity, never its path key.
%% A snapshot marker protects the legitimate native close/reopen gap and
%% private replacement inode, which is not yet at the canonical pathname.
reclaim_closed_identity({file_identity, _, _, _} = Key, Name) ->
    case closed_identity_is_retired(Key, Name) of
        true ->
            await_dead_dets_close(Name),
            case closed_identity_is_retired(Key, Name) of
                true ->
                    ets:delete_object(?REGISTRY, {Key, Name}),
                    true;
                false -> false
            end;
        false -> false
    end;
reclaim_closed_identity(_Path, _Name) -> false.

closed_identity_is_retired(Key, Name) ->
    not ets:member(?REGISTRY, {snapshot_active, Name}) andalso
    dets:info(Name) =:= undefined andalso
    case [Path || {Path, _} <- ets:match_object(?REGISTRY, {'_', Name}),
                  is_binary(Path)] of
        [Path] ->
            case file:read_file_info(Path) of
                {error, enoent} -> true;
                {ok, #file_info{type = regular, major_device = Major,
                               minor_device = Minor, inode = Inode}}
                        when is_integer(Major), Major >= 0,
                             is_integer(Minor), Minor >= 0,
                             is_integer(Inode), Inode > 0 ->
                    Key =/= {file_identity, Major, Minor, Inode};
                _ -> false
            end;
        _ -> false
    end.

%% Delete only the matching lifetime's reservation. Explicit close/cleanup
%% first validate the original ETS handle; owner-death cleanup waits for
%% native DETS close. The unique name identifies the entire lifetime, even
%% after failed reopen loses DETS' filename. Delete exact objects only:
%% delayed guardian cleanup must never erase a replacement lifetime.
unregister_dets_name(_Path, Dets) ->
    ensure_registry(),
    lists:foreach(fun(Object) -> ets:delete_object(?REGISTRY, Object) end,
        ets:match_object(?REGISTRY, {'_', Dets})),
    ok.

%% Opening can repair via rename, changing the inode. Serialize initial
%% acquisition/native open/post-open publication on this node using OTP's
%% monitored lock, owned by the guardian rather than the calling owner.
%% No decoding runs under the lock. Save uses its already-reserved inodes.
lock_open() ->
    true = global:set_lock({shelf_native_open, self()}, [node()]),
    ok.

unlock_open() ->
    global:del_lock({shelf_native_open, self()}, [node()]),
    ok.

%% DETS initializes missing files, but rejects pre-created zero-byte files.
%% While absent, the guardian's opening lock excludes all other Shelf opens.
%% The owner creates the final file through DETS; finish_open must reserve its
%% identity before unlocking or decoding. Existing files are reserved first.
%% Directories are trusted: this is not protection against external replacement.
reserve_file(Path, Name) ->
    case file:read_file_info(Path) of
        {error, enoent} -> {ok, absent};
        Info -> reserve_file_info(Path, Name, Info)
    end.

reserve_existing_file(Path, Name) ->
    reserve_file_info(Path, Name, file:read_file_info(Path)).

reserve_file_info(_Path, Name,
        {ok, #file_info{type = regular, major_device = Major,
                       minor_device = Minor, inode = Inode}})
        when is_integer(Major), Major >= 0, is_integer(Minor), Minor >= 0,
             is_integer(Inode), Inode > 0 ->
    Key = {file_identity, Major, Minor, Inode},
    case reserve_path(Key, Name) of
        ok -> {ok, Key};
        {error, _} = Error -> Error
    end;
reserve_file_info(Path, _Name, {ok, Info}) ->
    identity_error(Path, {unsupported_identity, Info#file_info.type,
        Info#file_info.major_device, Info#file_info.minor_device,
        Info#file_info.inode});
reserve_file_info(Path, _Name, {error, Reason}) ->
    identity_error(Path, {stat, Reason}).

identity_error(Path, Reason) ->
    {error, {file_error, unicode:characters_to_binary(
        io_lib:format("Cannot reserve native file identity for ~ts: ~p",
                      [Path, Reason]))}}.

%% Confirmed native open/reopen: retain only the current inode. Repair can
%% replace an inode just as save does; its old hardlinks are now distinct.
retain_current_identity(Path, Name) ->
    case reserve_existing_file(Path, Name) of
        {ok, Current} ->
            lists:foreach(fun
                ({{file_identity, _, _, _} = Key, _} = Object)
                        when Key =/= Current ->
                    ets:delete_object(?REGISTRY, Object);
                (_) -> ok
            end, ets:match_object(?REGISTRY, {'_', Name})),
            ok;
        {error, _} = Error -> Error
    end.

%% ── Open (no load) ──────────────────────────────────────────────────────
%% Creates an ETS table + opens a DETS file but does NOT load DETS into ETS.
%% Used by the validated loading path where Gleam decodes entries before insertion.

open_no_load(Name, Path, Type) ->
    open_no_load(Name, Path, Type, protected).

open_no_load(_Name, Path, Type, AccessMode)
        when AccessMode =:= protected; AccessMode =:= public ->
    ensure_registry(),
    Owner = self(),
    Lifetime = make_ref(),
    %% Reserve inside the guardian, after monitoring the owner. There is
    %% then no owner-death gap between reservation and guardian creation.
    {Guardian, Monitor} = spawn_monitor(fun() ->
        Name = {shelf_dets, Owner, Lifetime, self()},
        OwnerMonitor = monitor(process, Owner),
        lock_open(),
        case reserve_path(Path, Name) of
            ok ->
                case reserve_file(Path, Name) of
                    {ok, _Identity} ->
                        Owner ! {Name, reserved},
                        guard_reservation(Owner, OwnerMonitor, Path, Name, none);
                    {error, _} = Error ->
                        unregister_dets_name(Path, Name),
                        unlock_open(),
                        Owner ! {Name, Error}
                end;
            {error, _} = Error ->
                unlock_open(),
                Owner ! {Name, Error}
        end
    end),
    Name = {shelf_dets, Owner, Lifetime, Guardian},
    receive
        {Name, reserved} ->
            demonitor(Monitor, [flush]),
            open_reserved(Path, Type, AccessMode, Name, Guardian);
        {Name, {error, _} = Error} ->
            demonitor(Monitor, [flush]),
            Error;
        {'DOWN', Monitor, process, Guardian, Reason} ->
            exit({shelf_guardian_failed, Reason})
    end.

open_reserved(Path, Type, AccessMode, Name, Guardian) ->
    %% OTP 27 DETS requires a charlist filename (file:* accepts binaries).
    try
        dets:open_file(Name, [
            {file, unicode:characters_to_list(Path)}, {type, Type}, {repair, true}
        ])
    of
        {ok, Dets} ->
            open_reserved_dets(Dets, Type, AccessMode, Guardian);
        {error, Reason} ->
            snapshot_request(Guardian, release_reservation),
            {error, translate_error(Reason)}
    catch
        _:Reason ->
            close_dets_safe(Name),
            release_reservation_safe(Guardian),
            {error, translate_error(Reason)}
    end.

open_reserved_dets(Dets, Type, AccessMode, Guardian) ->
    %% Repair may have replaced the inode. Publish before releasing
    %% the node-local opening lock, and before any user decoding.
    try snapshot_request(Guardian, finish_open) of
        ok ->
            try
                Ets = ets:new(shelf_ets, [Type, AccessMode, {keypos, 1}, {read_concurrency, true}]),
                {ok, {Ets, Dets, Guardian}}
            catch
                _:Reason ->
                    close_dets_safe(Dets),
                    release_reservation_safe(Guardian),
                    {error, translate_error(Reason)}
            end;
        {error, _} = Error ->
            close_dets_safe(Dets),
            snapshot_request(Guardian, release_reservation),
            Error
    catch
        exit:{shelf_guardian_failed, _} = GuardianFailed ->
            close_dets_safe(Dets),
            exit(GuardianFailed);
        _:Reason ->
            close_dets_safe(Dets),
            release_reservation_safe(Guardian),
            {error, translate_error(Reason)}
    end.

close_dets_safe(Dets) ->
    try dets:close(Dets) catch _:_ -> ok end,
    ok.

release_reservation_safe(Guardian) ->
    try snapshot_request(Guardian, release_reservation) catch _:_ -> ok end,
    ok.

guard_reservation(Owner, Monitor, Path, Name, Snapshot) ->
    receive
        {finish_open, Owner, Request} ->
            Result = retain_current_identity(Path, Name),
            case Result of
                ok -> unlock_open();
                {error, _} -> ok  %% Keep locked until the owner closes DETS.
            end,
            Owner ! {Request, Result},
            guard_reservation(Owner, Monitor, Path, Name, Snapshot);
        {begin_recovery, Owner, Request} ->
            %% The existing best-effort recovery can create or repair a file,
            %% so it needs the same exposure barrier as initial native open.
            lock_open(),
            Owner ! {Request, ok},
            guard_reservation(Owner, Monitor, Path, Name, Snapshot);
        {finish_recovery, Owner, Request} ->
            Result = case dets:info(Name) of
                undefined -> ok; %% Native recovery failed; preserve its keys.
                _ -> retain_current_identity(Path, Name)
            end,
            case Result of
                ok -> unlock_open();
                {error, _} -> ok
            end,
            Owner ! {Request, Result},
            guard_reservation(Owner, Monitor, Path, Name, Snapshot);
        {release_open_lock, Owner, Request} ->
            unlock_open(),
            Owner ! {Request, ok},
            guard_reservation(Owner, Monitor, Path, Name, Snapshot);
        {acquire_snapshot, Owner, Request} when Snapshot =:= none ->
            %% The guardian acquires the directory itself: owner death at
            %% any point (even before the reply) cannot leave it untracked.
            case make_save_directory(Path, 100) of
                {ok, Directory} ->
                    Temporary = {shelf_tmp, make_ref()},
                    Acquired = {Directory, Temporary},
                    ets:insert(?REGISTRY, {{snapshot_active, Name}, Name}),
                    Owner ! {Request, {ok, Acquired}},
                    guard_reservation(Owner, Monitor, Path, Name, Acquired);
                {error, _} = Error ->
                    Owner ! {Request, Error},
                    guard_reservation(Owner, Monitor, Path, Name, none)
            end;
        {acquire_snapshot, Owner, Request} ->
            %% A failed cleanup remains tracked. Retry that exact directory
            %% before acquiring another, rather than accumulating leftovers.
            case cleanup_finished_snapshot(Snapshot, Name) of
                {ok, nil} ->
                    ets:delete_object(?REGISTRY, {{snapshot_active, Name}, Name}),
                    self() ! {acquire_snapshot, Owner, Request},
                    guard_reservation(Owner, Monitor, Path, Name, none);
                {error, _} = Error ->
                    Owner ! {Request, Error},
                    guard_reservation(Owner, Monitor, Path, Name, Snapshot)
            end;
        {{reserve_snapshot, Temporary}, Owner, Request}
            when Snapshot =/= none, element(2, Snapshot) =:= Temporary ->
            {Directory, Temporary} = Snapshot,
            TmpPath = filename:join(Directory, <<"snapshot.dets">>),
            Reply = case reserve_existing_file(TmpPath, Name) of
                {ok, _} -> ok;
                {error, _} = Error -> Error
            end,
            Owner ! {Request, Reply},
            guard_reservation(Owner, Monitor, Path, Name, Snapshot);
        {confirm_snapshot, Owner, Request} ->
            %% Original native close AND rename have succeeded. The old
            %% inode is retired even if subsequent reopen fails; only the
            %% replacement (reserved before exposure) still needs protection.
            Owner ! {Request, retain_current_identity(Path, Name)},
            guard_reservation(Owner, Monitor, Path, Name, Snapshot);
        {{finish_snapshot, Temporary}, Owner, Request}
            when Snapshot =/= none, element(2, Snapshot) =:= Temporary ->
            Result = cleanup_finished_snapshot(Snapshot, Name),
            Remaining = case Result of
                {ok, nil} ->
                    ets:delete_object(?REGISTRY, {{snapshot_active, Name}, Name}),
                    none;
                {error, _} -> Snapshot
            end,
            Owner ! {Request, Result},
            guard_reservation(Owner, Monitor, Path, Name, Remaining);
        {release_reservation, Owner, Request} ->
            log_snapshot_cleanup(cleanup_dead_snapshot(Snapshot)),
            unregister_dets_name(Path, Name),
            unlock_open(),
            demonitor(Monitor, [flush]),
            Owner ! {Request, ok};
        {'DOWN', Monitor, process, Owner, _} ->
            log_snapshot_cleanup(cleanup_dead_snapshot(Snapshot)),
            %% This close also serializes behind any pending native open.
            %% The guardian is not a DETS opening user: close alone cannot
            %% release the dead owner's handle. Wait for its file server.
            release_dead_reservation(Path, Name),
            unlock_open();
        stop ->
            demonitor(Monitor, [flush]),
            ok
    end.

release_dead_reservation(Path, Name) ->
    await_dead_dets_close(Name),
    unregister_dets_name(Path, Name).

await_dead_dets_close(Name) ->
    %% Capture the PID before close: DETS removes its registry entry before
    %% its asynchronous file close completes. close/1 serializes behind
    %% pending opens/closes even when info/2 already returns undefined.
    ServerBefore = dets:info(Name, owner),
    _ = dets:close(Name),
    %% A pending open may only have published its server during the close
    %% barrier. Conversely, an owner-exit close may already have removed it.
    Server = case ServerBefore of
        undefined -> dets:info(Name, owner);
        _ -> ServerBefore
    end,
    case Server of
        undefined -> ok;
        Pid ->
            Monitor = monitor(process, Pid),
            receive
                {'DOWN', Monitor, process, Pid, _} -> ok
            end
    end,
    %% Cover a native close that removed its registry entry between the
    %% lookups above: the file may still be flushing in a pending request.
    _ = dets:close(Name),
    ok.

cleanup_dead_snapshot(none) -> {ok, nil};
cleanup_dead_snapshot({Directory, Temporary}) ->
    %% Native DETS, not the guardian, owns the dead caller's open count.
    %% Wait for pending temp opens/closes and the file server before unlink.
    await_dead_dets_close(Temporary),
    cleanup_tracked_snapshot_directory(Directory).

cleanup_tracked_snapshot_directory(Directory) ->
    %% A failed cleanup may have been completed explicitly by the operator.
    %% Forget an absent tracked directory, but public cleanup still reports
    %% a missing candidate as FileError.
    case file:read_link_info(Directory) of
        {error, enoent} -> {ok, nil};
        _ -> cleanup_snapshot_directory(Directory)
    end.

%% Operator-controlled maintenance: abandonment and stopped writers on ALL
%% hosts are preconditions. No PID probing, sibling sweep, or recursive
%% deletion. Trusted directories are still required (no replacement races).
%% The Gleam boundary uses UTF-8 binaries and Result(Nil, ShelfError).
cleanup_snapshot(Directory, Base) when is_binary(Directory), is_binary(Base) ->
    case Directory =:= <<>> orelse
         binary:match(Directory, <<0>>) =/= nomatch orelse
         binary:match(Base, <<0>>) =/= nomatch of
        true -> snapshot_invalid(Directory, <<"Path is empty or contains null bytes">>);
        false ->
            case validate_path(<<".">>, Base) of
                {ok, CanonicalBase} ->
                    Candidate = filename:absname(Directory, CanonicalBase),
                    %% Inspect the requested leaf BEFORE validate_path follows
                    %% it. Relative candidates use the resolved trusted base.
                    case file:read_link_info(Candidate) of
                        {ok, #file_info{type = symlink}} ->
                            snapshot_invalid(Candidate, <<"Snapshot is a symbolic link">>);
                        {error, Reason} when Reason =/= enoent ->
                            snapshot_file_error(Candidate, read_link_info, Reason);
                        _ ->
                            case snapshot_directory_name(filename:basename(Candidate)) of
                                false ->
                                    snapshot_invalid(Candidate, <<"Not an exact snapshot directory">>);
                                true ->
                                    case validate_path(Directory, Base) of
                                        {ok, CanonicalBase} ->
                                            snapshot_invalid(CanonicalBase, <<"Cannot delete the trusted base directory">>);
                                        {ok, Canonical} -> cleanup_snapshot_directory(Canonical);
                                        {error, _} = Error -> Error
                                    end
                            end
                    end;
                {error, _} = Error -> Error
            end
    end.

cleanup_snapshot_directory(Directory) ->
    case snapshot_directory_name(filename:basename(Directory)) of
        false -> snapshot_invalid(Directory, <<"Not a snapshot directory">>);
        true ->
            case file:read_link_info(Directory) of
                {ok, #file_info{type = directory}} ->
                    case file:list_dir_all(Directory) of
                        {ok, Names} ->
                            case preflight_snapshot(Directory, lists:sort(Names), []) of
                                {ok, Files} -> delete_snapshot_files(Files, Directory);
                                {error, _} = Error -> Error
                            end;
                        {error, Reason} ->
                            snapshot_file_error(Directory, list_dir_all, Reason)
                    end;
                {ok, _} -> snapshot_invalid(Directory, <<"Snapshot is not a real directory">>);
                {error, Reason} -> snapshot_file_error(Directory, read_link_info, Reason)
            end
    end.

preflight_snapshot(_Directory, [], Files) -> {ok, lists:reverse(Files)};
preflight_snapshot(Directory, [Name | Rest], Files) ->
    Path = filename:join(Directory, Name),
    case file:read_link_info(Path) of
        {ok, #file_info{type = regular}} ->
            case snapshot_entry_name(Name) of
                true -> preflight_snapshot(Directory, Rest, [Path | Files]);
                false -> snapshot_invalid(Path, <<"Unknown snapshot entry; nothing deleted">>)
            end;
        {ok, _} -> snapshot_invalid(Path, <<"Non-regular snapshot entry; nothing deleted">>);
        {error, Reason} -> snapshot_file_error(Path, read_link_info, Reason)
    end.

delete_snapshot_files([], Directory) ->
    case file:del_dir(Directory) of
        ok -> {ok, nil};
        {error, Reason} -> snapshot_file_error(Directory, del_dir, Reason)
    end;
delete_snapshot_files([Path | Rest], Directory) ->
    case file:delete(Path) of
        ok -> delete_snapshot_files(Rest, Directory);
        {error, Reason} -> snapshot_file_error(Path, delete, Reason)
    end.

snapshot_directory_name(<<".shelf-save-", Suffix/binary>>) ->
    case binary:split(Suffix, <<"-">>, [global]) of
        [Pid, Counter] -> snapshot_digits(Pid) andalso snapshot_digits(Counter);
        _ -> false
    end;
snapshot_directory_name(_) -> false.

snapshot_entry_name(Name) ->
    case unicode:characters_to_binary(Name) of
        Binary when is_binary(Binary) -> snapshot_file_name(Binary);
        _ -> false
    end.

snapshot_file_name(<<"snapshot.dets">>) -> true;
snapshot_file_name(<<"snapshot.dets.", Counter/binary>>) -> snapshot_digits(Counter);
snapshot_file_name(<<"fs_", Suffix/binary>>) ->
    %% Verified installed OTP 27/28/29 file_sorter:tmp_prefix1/2 and
    %% next_temp/1: node(), "_", os:getpid(), "_", positive unique, ".",
    %% numeric sequence. Nodes can themselves contain underscores/dots.
    case lists:reverse(binary:split(Suffix, <<"_">>, [global])) of
        [Sequence, Pid | NodeParts] when NodeParts =/= [] ->
            Node = iolist_to_binary(lists:join(<<"_">>, lists:reverse(NodeParts))),
            Node =/= <<>> andalso snapshot_digits(Pid) andalso
                case binary:split(Sequence, <<".">>, [global]) of
                    [Unique, Counter] ->
                        snapshot_digits(Unique) andalso snapshot_digits(Counter);
                    _ -> false
                end;
        _ -> false
    end;
snapshot_file_name(_) -> false.

snapshot_digits(<<>>) -> false;
snapshot_digits(Binary) -> snapshot_digits_rest(Binary).

snapshot_digits_rest(<<>>) -> true;
snapshot_digits_rest(<<Digit, Rest/binary>>) when Digit >= $0, Digit =< $9 ->
    snapshot_digits_rest(Rest);
snapshot_digits_rest(_) -> false.

snapshot_invalid(Path, Detail) ->
    {error, {invalid_path, unicode:characters_to_binary(
        io_lib:format("~ts: ~ts", [snapshot_path_text(Path), Detail]))}}.

snapshot_path_text(Path) ->
    %% list_dir_all also exposes non-UTF-8 native filenames. Keep the error
    %% a valid Gleam String rather than leaking a Unicode conversion tuple.
    case unicode:characters_to_binary(Path) of
        Text when is_binary(Text) -> Text;
        _ -> io_lib:format("~p", [Path])
    end.

snapshot_file_error(Path, Operation, Reason) ->
    %% Do not use translate_error: it discards paths for common POSIX errors.
    %% Deletion is not transactional; preserve remaining entries for retry.
    {error, {file_error, unicode:characters_to_binary(
        io_lib:format("Snapshot cleanup ~p failed at ~ts: ~p; "
                      "cleanup may be partial, inspect remaining entries before retry",
                      [Operation, snapshot_path_text(Path), Reason]))}}.

log_snapshot_cleanup({ok, nil}) -> ok;
log_snapshot_cleanup({error, Error}) ->
    logger:error("Shelf snapshot cleanup failed: ~p", [Error]).

cleanup_finished_snapshot({Directory, Temporary}, Name) ->
    await_dead_dets_close(Temporary),
    TmpPath = filename:join(Directory, <<"snapshot.dets">>),
    %% In this private trusted directory, a remaining temp pathname means
    %% rename never published that inode. Capture its exact key BEFORE unlink.
    %% Missing temp (successful rename, even with failed reopen), failed stat,
    %% or a still-open native temp must conservatively retain reservations.
    Abandoned = case {dets:info(Temporary), file:read_file_info(TmpPath)} of
        {undefined, {ok, #file_info{type = regular, major_device = Major,
                                   minor_device = Minor, inode = Inode}}}
                when is_integer(Major), Major >= 0,
                     is_integer(Minor), Minor >= 0,
                     is_integer(Inode), Inode > 0 ->
            {{file_identity, Major, Minor, Inode}, Name};
        _ -> none
    end,
    case cleanup_tracked_snapshot_directory(Directory) of
        {ok, nil} = Success ->
            case Abandoned of
                none -> ok;
                Object ->
                    ets:delete_object(?REGISTRY, Object)
            end,
            Success;
        {error, _} = Error ->
            %% Retain both directory tracking and inode protection on failure.
            Error
    end.

snapshot_request(Guardian, Operation) ->
    Request = monitor(process, Guardian),
    Guardian ! {Operation, self(), Request},
    %% Like native DETS I/O, acquisition is synchronous: do not time out
    %% and abandon a directory while the guardian is still acquiring it.
    receive
        {Request, Reply} ->
            demonitor(Request, [flush]),
            Reply;
        {'DOWN', Request, process, Guardian, Reason} ->
            exit({shelf_guardian_failed, Reason})
    end.

%% ── Streaming DETS → ETS loaders ────────────────────────────────────────
%% Validate and insert entries one at a time using chunked dets:select with
%% explicit safe_fixtable cleanup, avoiding materializing the entire DETS
%% contents into a Gleam list.
%% To avoid row-by-row ETS boundary crossing, we batch entries.

-define(LOAD_BATCH_SIZE, 5000).

flush_batch(_Ets, []) -> ok;
%% Reverse restores DETS traversal order before bulk insert.
%% ETS bag tables preserve insertion order, so this matters for
%% callers that expect values under a key to stay in DETS order.
flush_batch(Ets, Batch) -> ets:insert(Ets, lists:reverse(Batch)).

%% Abort immediately on the first decode failure while always unfixing DETS.
%% DecoderFun takes a raw entry and returns {ok, Pair} or {error, Errors}.
dets_fold_into_ets_strict(Dets, Ets, DecoderFun) ->
    try
        ok = dets:safe_fixtable(Dets, true),
        try
            dets_select_into_ets_strict(
                dets:select(Dets, [{'_', [], ['$_']}], ?LOAD_BATCH_SIZE),
                Ets,
                DecoderFun,
                0,
                []
            )
        after
            try dets:safe_fixtable(Dets, false) catch _:_ -> ok end
        end
    catch
        _:CatchReason -> {error, translate_error(CatchReason)}
    end.

dets_select_into_ets_strict('$end_of_table', Ets, _DecoderFun, _Count, Batch) ->
    flush_batch(Ets, Batch),
    {ok, nil};
dets_select_into_ets_strict({error, Reason}, _Ets, _DecoderFun, _Count, _Batch) ->
    {error, translate_error(Reason)};
dets_select_into_ets_strict({Entries, Continuation}, Ets, DecoderFun, Count, Batch) ->
    case decode_entries_into_ets(Entries, Ets, DecoderFun, Count, Batch) of
        {ok, NextCount, NextBatch} ->
            dets_select_into_ets_strict(
                dets:select(Continuation), Ets, DecoderFun, NextCount, NextBatch
            );
        {error, _} = Error ->
            Error
    end.

decode_entries_into_ets([], _Ets, _DecoderFun, Count, Batch) ->
    {ok, Count, Batch};
decode_entries_into_ets([Entry | Rest], Ets, DecoderFun, Count, Batch) ->
    %% Field decoders accept larger tuples; reject them before
    %% decoding can silently discard persisted fields.
    case is_tuple(Entry) andalso tuple_size(Entry) =:= 2 of
        true ->
            case DecoderFun(Entry) of
                {ok, Pair} ->
                    NewBatch = [Pair | Batch],
                    case Count + 1 of
                        ?LOAD_BATCH_SIZE ->
                            flush_batch(Ets, NewBatch),
                            decode_entries_into_ets(Rest, Ets, DecoderFun, 0, []);
                        NewCount ->
                            decode_entries_into_ets(Rest, Ets, DecoderFun, NewCount, NewBatch)
                    end;
                {error, Errors} ->
                    {error, {type_mismatch, Errors}}
            end;
        false ->
            {error, {type_mismatch, [
                {decode_error, <<"Tuple of size 2">>,
                    gleam_stdlib:classify_dynamic(Entry), []}
            ]}}
    end.

%% ── Validated reload ────────────────────────────────────────────────────
%% Load DETS entries into a scratch ETS table first.  Only replace the
%% live table contents after the full validation succeeds; validation failure
%% leaves the live ETS untouched. Replacement is clear-then-fill, not a
%% transaction: concurrent readers can see an empty or partially filled table.

reload_atomic(Ets, Dets, DecoderFun) ->
    case check_owner(Ets) of
        {error, _} = Err -> Err;
        ok -> reload_atomic_validated(Ets, Dets, DecoderFun)
    end.

reload_atomic_validated(Ets, Dets, DecoderFun) ->
    Type = ets:info(Ets, type),
    Scratch = ets:new(shelf_reload_scratch, [Type, protected]),
    try
        case dets_fold_into_ets_strict(Dets, Scratch, DecoderFun) of
            {ok, nil} ->
                ets:delete_all_objects(Ets),
                copy_reload_table(Ets, Scratch, Type),
                ets:delete(Scratch),
                {ok, nil};
            {error, _} = Err ->
                ets:delete(Scratch),
                Err
        end
    catch
        _:Reason ->
            (catch ets:delete(Scratch)),
            {error, translate_error(Reason)}
    end.

%% Scratch is owned by this process and is not modified during traversal,
%% so neither selection continuations nor key traversal need safe_fixtable.
copy_reload_table(Ets, Scratch, set) ->
    copy_reload_set(Ets, ets:select(Scratch, [{'_', [], ['$_']}], ?LOAD_BATCH_SIZE));
copy_reload_table(Ets, Scratch, Type) when Type =:= bag; Type =:= duplicate_bag ->
    copy_reload_bag(Ets, Scratch, ets:first(Scratch)).

copy_reload_set(_Ets, '$end_of_table') ->
    ok;
copy_reload_set(Ets, {Batch, Continuation}) ->
    ets:insert(Ets, Batch),
    copy_reload_set(Ets, ets:select(Continuation)).

%% Chunked select does not preserve bag lookup order across chunk boundaries.
%% Copy each key's objects in lookup order instead, retaining duplicate_bag
%% multiplicity. Peak transfer memory depends on the largest key group, which
%% can be the entire table; bags do not have a fixed LOAD_BATCH_SIZE bound.
copy_reload_bag(Ets, Scratch, '$end_of_table') ->
    %% first/next use this atom as a sentinel, but the old tab2list transfer
    %% also handled it as a stored key. Since live ETS starts empty, membership
    %% there distinguishes an unvisited key from the actual end of traversal.
    case ets:member(Scratch, '$end_of_table') andalso
         not ets:member(Ets, '$end_of_table') of
        true -> copy_reload_bag_key(Ets, Scratch, '$end_of_table');
        false -> ok
    end;
copy_reload_bag(Ets, Scratch, Key) ->
    copy_reload_bag_key(Ets, Scratch, Key).

copy_reload_bag_key(Ets, Scratch, Key) ->
    ets:insert(Ets, ets:lookup(Scratch, Key)),
    copy_reload_bag(Ets, Scratch, ets:next(Scratch, Key)).

%% ── Cleanup ─────────────────────────────────────────────────────────────
%% Delete ETS table and close DETS without saving. Used on validation failure
%% and when a with_table scope cannot retain a retryable close failure.

cleanup(Ets, Dets, Guardian) ->
    %% The ETS reference identifies this handle's lifetime. Never
    %% look up its path or close it after the original ETS handle is gone.
    case check_owner(Ets) of
        {error, _} = Error -> Error;
        ok -> finalize_close(Ets, Dets, Guardian, dets_to_path(Dets))
    end.

%% ── Close ───────────────────────────────────────────────────────────────
%% Atomic save ETS→DETS via temp file, close DETS, delete ETS.
%% On save failure, everything is left intact so the caller can retry.

close(Ets, Dets, Guardian) ->
    case check_owner(Ets) of
        {error, _} = Err -> Err;
        ok ->
            Path = dets_to_path(Dets),
            case attempt_close_save(Ets, Dets) of
                ok ->
                    finalize_close(Ets, Dets, Guardian, Path);
                {error, Reason} = Err ->
                    case preserve_table_after_close_error(Path, Reason) of
                        true ->
                            Err;
                        false ->
                            teardown_resources(Ets, Dets, Guardian, Path),
                            Err
                    end
            end
    end.

attempt_close_save(Ets, Dets) ->
    try save(Ets, Dets) of
        {ok, nil} -> ok;
        {error, Reason} -> {error, Reason}
    catch
        _:Reason -> {error, translate_error(Reason)}
    end.

preserve_table_after_close_error(_Path, table_closed) -> false;
preserve_table_after_close_error(undefined, _Reason) -> false;
preserve_table_after_close_error(_Path, _Reason) -> true.

finalize_close(Ets, Dets, Guardian, _Path) ->
    CloseResult = close_dets_handle(Dets),
    _ = (catch ets:delete(Ets)),
    snapshot_request(Guardian, release_reservation),
    case CloseResult of
        ok -> {ok, nil};
        {error, Reason} -> {error, Reason}
    end.

teardown_resources(Ets, Dets, Guardian, _Path) ->
    _ = close_dets_handle(Dets),
    _ = (catch ets:delete(Ets)),
    snapshot_request(Guardian, release_reservation),
    ok.

close_dets_handle(Dets) ->
    try dets:close(Dets) of
        ok -> ok;
        {error, Reason} -> {error, translate_error(Reason)}
    catch
        _:Reason -> {error, translate_error(Reason)}
    end.

%% Get the file path from a DETS reference as a binary.
dets_to_path(Dets) ->
    case dets:info(Dets, filename) of
        undefined -> undefined;
        Filename -> unicode:characters_to_binary(Filename)
    end.

%% ── Insert ──────────────────────────────────────────────────────────────

insert(Ets, _Dets, Object) ->
    try ets:insert(Ets, Object) of
        true -> {ok, nil}
    catch
        _:Reason -> {error, classify_ets_error(Ets, Reason)}
    end.

insert_list(Ets, _Dets, Objects) ->
    try ets:insert(Ets, Objects) of
        true -> {ok, nil}
    catch
        _:Reason -> {error, classify_ets_error(Ets, Reason)}
    end.

insert_new(Ets, _Dets, Object) ->
    %% _Dets is unused here — ETS insert_new only checks ETS.
    %% The Gleam caller handles DETS persistence for WriteThrough mode.
    try ets:insert_new(Ets, Object) of
        true -> {ok, nil};
        false -> {error, key_already_present}
    catch
        _:Reason -> {error, classify_ets_error(Ets, Reason)}
    end.

%% ── Lookup ──────────────────────────────────────────────────────────────
%% Always reads from ETS (fast path).

lookup_set(Ets, Key) ->
    try ets:lookup(Ets, Key) of
        [] -> {error, not_found};
        [{_, Value} | _] -> {ok, Value}
    catch
        _:Reason -> {error, translate_error(Reason)}
    end.

lookup_bag(Ets, Key) ->
    try ets:lookup(Ets, Key) of
        Results when is_list(Results) ->
            Values = [V || {_, V} <- Results],
            case Values of
                [] -> {error, not_found};
                _ -> {ok, Values}
            end
    catch
        _:Reason -> {error, translate_error(Reason)}
    end.

member(Ets, Key) ->
    try {ok, ets:member(Ets, Key)}
    catch
        _:Reason -> {error, translate_error(Reason)}
    end.

%% ── Delete ──────────────────────────────────────────────────────────────

delete_key(Ets, Key) ->
    try ets:delete(Ets, Key) of
        true -> {ok, nil}
    catch
        _:Reason -> {error, classify_ets_error(Ets, Reason)}
    end.

delete_object(Ets, Key, Value) ->
    try ets:delete_object(Ets, {Key, Value}) of
        true -> {ok, nil}
    catch
        _:Reason -> {error, classify_ets_error(Ets, Reason)}
    end.

delete_all(Ets) ->
    try ets:delete_all_objects(Ets) of
        true -> {ok, nil}
    catch
        _:Reason -> {error, classify_ets_error(Ets, Reason)}
    end.

%% ── Query ───────────────────────────────────────────────────────────────

to_list(Ets) ->
    try {ok, ets:tab2list(Ets)}
    catch
        _:Reason -> {error, translate_error(Reason)}
    end.

fold(Ets, Fun, Acc0) ->
    Tag = make_ref(),
    Callback = fun(Entry, Acc) ->
        try Fun(Entry, Acc)
        catch Class:Reason:Stack ->
            %% ets:foldl's cleanup can itself raise badarg if the callback
            %% deleted the table. Preserve the original even in that case.
            put(Tag, {Class, Reason, Stack}),
            throw(Tag)
        end
    end,
    Result = try ets:foldl(Callback, Acc0, Ets) of
        Value -> {ok, Value}
    catch
        _:StorageReason -> {error, StorageReason}
    end,
    %% A private per-invocation key also isolates nested folds and ordinary
    %% accumulator values. Erase before either translating or re-raising.
    case erase(Tag) of
        undefined ->
            case Result of
                {ok, _} -> Result;
                {error, Reason} -> {error, translate_error(Reason)}
            end;
        {Class, Reason, Stack} ->
            erlang:raise(Class, Reason, Stack)
    end.

size(Ets) ->
    try
        case ets:info(Ets, size) of
            undefined -> {error, table_closed};
            Size -> {ok, Size}
        end
    catch
        _:Reason -> {error, translate_error(Reason)}
    end.

%% ── Persistence ─────────────────────────────────────────────────────────

%% Check that the caller is the ETS table owner.
%% Returns ok | {error, not_owner | table_closed}.
check_owner(Ets) ->
    case ets:info(Ets, owner) of
        undefined -> {error, table_closed};
        Pid when Pid =:= self() -> ok;
        _ -> {error, not_owner}
    end.

validate_owner(Ets) ->
    case check_owner(Ets) of
        ok -> {ok, nil};
        {error, _} = Error -> Error
    end.

%% Data mutations may also be performed by non-owners of public tables.
%% Keep this separate from check_owner: lifecycle operations remain owner-only.
check_write_access(Ets) ->
    case check_owner(Ets) of
        ok -> ok;
        {error, table_closed} = Error -> Error;
        {error, not_owner} ->
            case ets:info(Ets, protection) of
                public -> ok;
                undefined -> {error, table_closed};
                _ -> {error, not_owner}
            end
    end.

validate_write_access(Ets) ->
    case check_write_access(Ets) of
        ok -> {ok, nil};
        {error, _} = Error -> Error
    end.

%% Called only after open and decoder validation succeed. On allocation
%% failure the opener still owns both tables and can run its usual cleanup.
new_write_gate(Guardian) ->
    try shelf_write_gate:start(Guardian) of
        {ok, Gate} -> {ok, Gate};
        {error, Reason} -> {error, translate_error(Reason)}
    catch
        error:system_limit -> {error, translate_error(system_limit)}
    end.

with_write_gate(Ets, Gate, Operation, Fun) ->
    case gate_access(Ets, Operation) of
        {error, _} = Error -> Error;
        ok ->
            case shelf_write_gate:acquire(Gate) of
                {reply, {granted, Ticket}} ->
                    try gated_callback(Ets, Gate, Operation, Fun)
                    after shelf_write_gate:release(Gate, Ticket)
                    end;
                {reply, reentrant} when Operation =:= sync ->
                    gated_callback(Ets, Gate, Operation, Fun);
                {reply, reentrant} ->
                    {error, {erlang_error, <<"reentrant mutation of a serialized table">>}};
                {error, {Reason, Gate}} -> gate_down(Ets, Operation, Reason)
            end
    end.

gate_access(Ets, write) -> check_write_access(Ets);
gate_access(Ets, lifecycle) -> check_owner(Ets);
gate_access(Ets, sync) -> check_owner(Ets).

gated_callback(Ets, Gate, Operation, Fun) ->
    %% The owner can close the table, exit, or change protection while this
    %% caller waits. Never hand a stale grant to a DETS-first callback.
    case gate_access(Ets, Operation) of
        {error, _} = Error -> Error;
        ok ->
            case is_process_alive(Gate) of
                true -> Fun();
                false -> gate_down(Ets, Operation, noproc)
            end
    end.

gate_down(Ets, Operation, Reason) ->
    %% Normal close deletes ETS and stops the guardian *inside* the
    %% callback. A queued writer sees TableClosed, not a server exception.
    case gate_access(Ets, Operation) of
        {error, _} = Error -> Error;
        ok -> {error, translate_error({write_gate_down, Reason})}
    end.

%% Atomic save: snapshot ETS to a temp DETS file, then rename over the original.
%% This prevents data loss if the process is killed mid-save.
save(Ets, {shelf_dets, _Owner, _Lifetime, Guardian} = Dets) ->
    case check_owner(Ets) of
        {error, _} = Err -> Err;
        ok ->
            try
                OrigPath = dets_to_path(Dets),
                case OrigPath of
                    undefined ->
                        {error, table_closed};
                    _ ->
                        Type = dets:info(Dets, type),
                        case snapshot_request(Guardian, acquire_snapshot) of
                            {ok, {Directory, Temporary}} ->
                                TmpPath = filename:join(Directory, <<"snapshot.dets">>),
                                SaveResult = try
                                    safe_save_impl(Ets, Dets, OrigPath, TmpPath, Type, Temporary)
                                catch
                                    _:SaveReason -> {error, translate_error(SaveReason)}
                                end,
                                CleanupResult = snapshot_request(Guardian, {finish_snapshot, Temporary}),
                                combine_snapshot_results(SaveResult, CleanupResult);
                            {error, {file_error, _}} = IdentityError ->
                                IdentityError;
                            {error, {invalid_path, _}} = CleanupError ->
                                CleanupError;
                            {error, TempReason} ->
                                %% Keep the save error's native failure detail,
                                %% as for a failed snapshot/open/rename below.
                                {error, translate_error(TempReason)}
                        end
                end
            catch
                _:Reason -> {error, translate_error(Reason)}
            end
    end.

combine_snapshot_results({ok, nil}, CleanupResult) -> CleanupResult;
combine_snapshot_results({error, _} = SaveError, CleanupResult) ->
    log_snapshot_cleanup(CleanupResult),
    SaveError.

make_save_directory(_Path, 0) ->
    {error, {file_error, temp_directory, eexist}};
make_save_directory(Path, Attempts) ->
    Suffix = integer_to_binary(erlang:unique_integer([positive, monotonic])),
    Pid = list_to_binary(os:getpid()),
    Directory = filename:join(filename:dirname(Path),
        <<".shelf-save-", Pid/binary, "-", Suffix/binary>>),
    case file:make_dir(Directory) of
        ok ->
            case file:change_mode(Directory, 8#700) of
                ok -> {ok, Directory};
                {error, Reason} ->
                    _ = file:del_dir(Directory),
                    {error, {file_error, Directory, Reason}}
            end;
        {error, eexist} -> make_save_directory(Path, Attempts - 1);
        {error, Reason} -> {error, {file_error, Directory, Reason}}
    end.

safe_save_impl(Ets, Dets, OrigPath, TmpPath, Type, TmpName) ->
    try
        Metadata = save_metadata(read_original, OrigPath),
        %% 1. Open temp DETS
        {ok, TmpDets} = dets:open_file(TmpName, [
            {file, unicode:characters_to_list(TmpPath)},
            {type, Type},
            {repair, false}
        ]),
        %% 2. Snapshot ETS into temp DETS
        TmpDets = ets:to_dets(Ets, TmpDets),
        %% 3. Close temp (flushes to disk)
        ok = dets:close(TmpDets),
        %% Restore and verify POSIX access metadata before closing the original.
        %% Ownership writes can clear set-id bits, so mode must be applied last.
        %% Any failure leaves the original DETS open and its data untouched.
        ok = apply_save_metadata(TmpPath, Metadata),
        %% Reserve the replacement BEFORE original close/rename can expose
        %% it, after restoring and verifying its POSIX access metadata.
        {shelf_dets, _, _, Guardian} = Dets,
        case snapshot_request(Guardian, {reserve_snapshot, TmpName}) of
            ok -> ok;
            {error, IdentityError} -> throw({snapshot_identity, IdentityError})
        end,
        %% 4. Close original DETS
        ok = dets:close(Dets),
        %% 5. Atomic rename (POSIX guarantees this is atomic)
        case file:rename(TmpPath, OrigPath) of
            ok -> ok;
            {error, RenameReason} -> throw({file_error, OrigPath, RenameReason})
        end,
        case snapshot_request(Guardian, confirm_snapshot) of
            ok -> ok;
            {error, ConfirmationError} ->
                throw({snapshot_identity, ConfirmationError})
        end,
        %% 6. Reopen DETS using the same lifetime reservation
        DetsName = Dets,
        {ok, _} = dets:open_file(DetsName, [
            {file, unicode:characters_to_list(OrigPath)},
            {type, Type},
            {repair, true}
        ]),
        {ok, nil}
    catch
        _:Error ->
            %% Clean up temp file on failure
            _ = (catch dets:close(TmpName)),
            %% Try to reopen original if it was closed
            %% Opening an already-open DETS table again increments this
            %% caller's open count. A later cleanup would then leave DETS
            %% open, and a reopened table could read stale disk contents.
            Recovery = recover_original_dets(Dets, OrigPath, Type),
            case Recovery of
                {error, _} -> Recovery;
                ok ->
                    case Error of
                        {snapshot_identity, Detail} -> {error, Detail};
                        _ -> {error, translate_error(Error)}
                    end
            end
    end.

recover_original_dets(Dets, OrigPath, Type) ->
    case dets:info(Dets) of
        undefined ->
            RecoveryGuardian = element(4, Dets),
            ok = snapshot_request(RecoveryGuardian, begin_recovery),
            try
                try
                    _ = dets:open_file(Dets, [
                        {file, unicode:characters_to_list(OrigPath)},
                        {type, Type},
                        {repair, true}
                    ]),
                    ok
                catch
                    _:_ -> ok
                end,
                case snapshot_request(RecoveryGuardian, finish_recovery) of
                    ok -> ok;
                    {error, _} = ReservationError ->
                        %% Never leave a recovered native handle active
                        %% without its identity, or unlock before close.
                        try dets:close(Dets)
                        catch _:_ -> ok
                        after snapshot_request(RecoveryGuardian, release_open_lock)
                        end,
                        ReservationError
                end
            catch
                exit:{shelf_guardian_failed, _} = GuardianFailed ->
                    close_dets_safe(Dets),
                    exit(GuardianFailed);
                _:RecoveryReason ->
                    close_dets_safe(Dets),
                    try snapshot_request(RecoveryGuardian, release_open_lock)
                    catch _:_ -> ok
                    end,
                    {error, translate_error(RecoveryReason)}
            end;
        _ -> ok
    end.

%% Only POSIX mode/uid/gid are represented here, not ACLs or extended metadata.
save_metadata(Stage, Path) ->
    case file:read_file_info(Path) of
        {ok, #file_info{mode = Mode, uid = Uid, gid = Gid}} ->
            {Mode band 8#7777, Uid, Gid};
        {error, Reason} ->
            error({file_error, Path, {native_metadata, Stage, Reason}})
    end.

apply_save_metadata(Path, {Mode, Uid, Gid} = Expected) ->
    write_save_metadata(apply_owner, Path, #file_info{uid = Uid, gid = Gid}),
    write_save_metadata(apply_mode, Path, #file_info{mode = Mode}),
    case save_metadata(verify_snapshot, Path) of
        Expected -> ok;
        Actual ->
            error({file_error, Path, {native_metadata, verify_snapshot,
                {mismatch, Expected, Actual}}})
    end.

write_save_metadata(Stage, Path, Info) ->
    case file:write_file_info(Path, Info) of
        ok -> ok;
        {error, Reason} ->
            error({file_error, Path, {native_metadata, Stage, Reason}})
    end.

%% Flush DETS write buffer to OS.
sync_dets(Dets) ->
    try dets:sync(Dets) of
        ok -> {ok, nil};
        {error, Reason} -> {error, translate_error(Reason)}
    catch
        _:Reason -> {error, translate_error(Reason)}
    end.

%% Owner-guarded sync: only the ETS owner may flush DETS.
sync_dets(Ets, Dets) ->
    case check_owner(Ets) of
        {error, _} = Err -> Err;
        ok -> sync_dets(Dets)
    end.

%% ── Counters ────────────────────────────────────────────────────────────

update_counter(Ets, Key, Increment) ->
    try {ok, ets:update_counter(Ets, Key, Increment)}
    catch
        error:badarg:Stack -> {error, counter_badarg(Stack)};
        error:system_limit -> {error, translate_error(system_limit)}
    end.

%% Use the failing BIF's diagnosis. Looking up the key again races with
%% public writers and can describe a row other than the one that failed.
counter_badarg([{ets, update_counter, [_, _, Increment], Info} | _]) ->
    case proplists:get_value(error_info, Info) of
        #{cause := badkey} -> not_found;
        #{cause := access} -> not_owner;
        #{cause := id} -> table_closed;
        #{cause := position} ->
            {erlang_error, <<"update_counter failed: counter position is outside the stored tuple">>};
        #{cause := Cause} -> translate_error({update_counter, Cause});
        #{module := erl_stdlib_errors} when is_integer(Increment) ->
            {erlang_error, <<"update_counter failed: value is not an integer">>};
        _ -> {erlang_error, <<"update_counter failed: badarg">>}
    end;
counter_badarg(_) ->
    {erlang_error, <<"update_counter failed: badarg">>}.

%% ── Targeted DETS operations (for WriteThrough mode) ────────────────────

dets_insert(Ets, Dets, Object) ->
    case check_write_access(Ets) of
        ok -> dets_insert_validated(Dets, Object);
        {error, _} = Error -> Error
    end.

dets_insert_validated(Dets, Object) ->
    try dets:insert(Dets, Object) of
        ok -> {ok, nil};
        {error, Reason} -> {error, translate_error(Reason)}
    catch
        _:Reason -> {error, translate_error(Reason)}
    end.

dets_insert_new(Ets, Dets, Object) ->
    case check_write_access(Ets) of
        ok ->
            try dets:insert_new(Dets, Object) of
                true -> {ok, nil};
                false -> {error, key_already_present};
                {error, Reason} -> {error, translate_error(Reason)}
            catch
                _:Reason -> {error, translate_error(Reason)}
            end;
        {error, _} = Error -> Error
    end.

dets_insert_list(Ets, Dets, Objects) ->
    dets_insert(Ets, Dets, Objects).

dets_delete_key(Ets, Dets, Key) ->
    case check_write_access(Ets) of
        ok -> dets_delete_key_validated(Dets, Key);
        {error, _} = Error -> Error
    end.

dets_delete_key_validated(Dets, Key) ->
    try dets:delete(Dets, Key) of
        ok -> {ok, nil};
        {error, Reason} -> {error, translate_error(Reason)}
    catch
        _:Reason -> {error, translate_error(Reason)}
    end.

dets_delete_object(Ets, Dets, Key, Value) ->
    case check_write_access(Ets) of
        ok -> dets_delete_object_validated(Dets, Key, Value);
        {error, _} = Error -> Error
    end.

dets_delete_object_validated(Dets, Key, Value) ->
    try dets:delete_object(Dets, {Key, Value}) of
        ok -> {ok, nil};
        {error, Reason} -> {error, translate_error(Reason)}
    catch
        _:Reason -> {error, translate_error(Reason)}
    end.

dets_delete_all(Ets, Dets) ->
    case check_write_access(Ets) of
        ok -> dets_delete_all_validated(Dets);
        {error, _} = Error -> Error
    end.

dets_delete_all_validated(Dets) ->
    try dets:delete_all_objects(Dets) of
        ok -> {ok, nil};
        {error, Reason} -> {error, translate_error(Reason)}
    catch
        _:Reason -> {error, translate_error(Reason)}
    end.

%% ── Error translation ──────────────────────────────────────────────────

translate_error(not_found) -> not_found;
translate_error(key_already_present) -> key_already_present;
translate_error(name_conflict) -> name_conflict;
translate_error(not_owner) -> not_owner;
translate_error({type_mismatch, Filename}) ->
    {file_error, unicode:characters_to_binary(
        io_lib:format("DETS file has a different table type: ~ts", [Filename])
    )};
translate_error({invalid_path, Msg}) -> {invalid_path, Msg};
translate_error(table_closed) -> table_closed;
translate_error(badarg) -> table_closed;
translate_error({file_error, _, enoent}) -> {file_error, <<"File not found">>};
translate_error({file_error, _, eacces}) -> {file_error, <<"Permission denied">>};
translate_error({no_more_space_on_file, _}) -> file_size_limit_exceeded;
translate_error({file_error, _, enospc}) -> {file_error, <<"No space left on device">>};
translate_error({file_error, _, Reason}) ->
    {file_error, format_term(Reason)};
translate_error({error, Reason}) -> translate_error(Reason);
translate_error({badmatch, {error, Reason}}) -> translate_error(Reason);
translate_error(Reason) ->
    {erlang_error, format_term(Reason)}.

format_term(Term) ->
    unicode:characters_to_binary(
        io_lib:format("~tp", [Term], [{chars_limit, 4096}])
    ).

%% Public non-owners have the same data-error classification as the owner.
%% Protected non-owner writes raise badarg just like a deleted table does.
classify_ets_error(Ets, badarg) ->
    case check_write_access(Ets) of
        ok ->
            {erlang_error, <<"ETS badarg: invalid arguments">>};
        {error, Reason} -> Reason
    end;
classify_ets_error(_Ets, Reason) ->
    translate_error(Reason).

%% ── Path validation ────────────────────────────────────────────────────

validate_path(Path, BaseDirectory) ->
    case resolve_path(filename:absname(BaseDirectory)) of
        {ok, Base} ->
            case resolve_path(filename:absname(Path, Base)) of
                {ok, Resolved} ->
                    %% Component comparison handles root and sibling names.
                    case lists:prefix(filename:split(Base), filename:split(Resolved)) of
                        true ->
                            case unicode:characters_to_binary(Resolved) of
                                Canonical when is_binary(Canonical) -> {ok, Canonical};
                                _ -> {error, {invalid_path, <<"Path is not valid UTF-8">>}}
                            end;
                        false -> {error, {invalid_path, <<"Path escapes base directory">>}}
                    end;
                {error, _} = Error -> Error
            end;
        {error, _} = Error -> Error
    end.

%% Resolve links before processing "..", including links at the leaf.
%% Missing components are allowed for paths that will be created later;
%% DETS open still requires existing parent directories. A bounded link
%% count rejects loops. This is not a sandbox against concurrent replacement.
resolve_path(Path) ->
    [Root | Parts] = filename:split(Path),
    resolve_parts(Parts, Root, 40).

resolve_parts([], Current, _LinksLeft) -> {ok, Current};
resolve_parts([<<".">> | Rest], Current, LinksLeft) ->
    resolve_parts(Rest, Current, LinksLeft);
resolve_parts([<<"..">> | Rest], Current, LinksLeft) ->
    resolve_parts(Rest, filename:dirname(Current), LinksLeft);
resolve_parts([Part | Rest], Current, LinksLeft) ->
    Candidate = filename:join(Current, Part),
    case file:read_link_info(Candidate) of
        {ok, #file_info{type = symlink}} when LinksLeft =:= 0 ->
            {error, {invalid_path, <<"Too many symbolic links">>}};
        {ok, #file_info{type = symlink}} ->
            case file:read_link(Candidate) of
                {ok, Target} ->
                    Absolute = filename:absname(Target, Current),
                    [Root | TargetParts] = filename:split(Absolute),
                    resolve_parts(TargetParts ++ Rest, Root, LinksLeft - 1);
                {error, Reason} -> path_resolution_error(Reason)
            end;
        {ok, #file_info{type = directory}} ->
            resolve_parts(Rest, Candidate, LinksLeft);
        {ok, _} when Rest =:= [] -> {ok, Candidate};
        {ok, _} -> path_resolution_error(enotdir);
        {error, enoent} -> resolve_parts(Rest, Candidate, LinksLeft);
        {error, Reason} -> path_resolution_error(Reason)
    end.

path_resolution_error(Reason) ->
    {error, {invalid_path, unicode:characters_to_binary(
        io_lib:format("Cannot resolve path: ~p", [Reason]))}}.

normalize_path(Path) ->
    Parts = filename:split(Path),
    NormalizedParts = normalize_parts(Parts, []),
    filename:join(NormalizedParts).

normalize_parts([], Acc) ->
    lists:reverse(Acc);
normalize_parts(["." | Rest], Acc) ->
    normalize_parts(Rest, Acc);
normalize_parts([".." | Rest], ["/"]) ->
    normalize_parts(Rest, ["/"]);
normalize_parts([".." | Rest], [_ | Acc]) ->
    normalize_parts(Rest, Acc);
normalize_parts([".." | Rest], []) ->
    %% Already at root, ignore
    normalize_parts(Rest, []);
normalize_parts([Part | Rest], Acc) ->
    normalize_parts(Rest, [Part | Acc]).
