-module(reload_atomicity_test_ffi).
-export([write_raw_dets_entry/3, is_dets_fixed/1, is_linked_to_dets_worker/1]).

%% Write a raw entry directly into an open DETS table, bypassing shelf.
%% Used to inject invalid entries for testing strict decode failures.
write_raw_dets_entry(Path, Key, Value) ->
    Resolved = filename:absname(binary_to_list(Path)),
    Normalized = list_to_binary(shelf_ffi:normalize_path(Resolved)),
    case ets:whereis(shelf_dets_registry) of
        undefined -> ok;
        _ ->
            case ets:lookup(shelf_dets_registry, Normalized) of
                [{Normalized, Name}] ->
                    dets:insert(Name, {Key, Value});
                [] ->
                    case ets:lookup(shelf_dets_registry, Path) of
                        [{Path, Name2}] ->
                            dets:insert(Name2, {Key, Value});
                        [] -> ok
                    end
            end
    end,
    nil.

is_dets_fixed(Table) ->
    case dets:info(table_dets(Table), safe_fixed) of
        false -> false;
        undefined -> false;
        _ -> true
    end.

is_linked_to_dets_worker(Table) ->
    case dets:info(table_dets(Table), owner) of
        Pid when is_pid(Pid) ->
            {links, Links} = process_info(self(), links),
            lists:member(Pid, Links);
        _ ->
            false
    end.

table_dets({Kind, _Ets, Dets, _Guardian, _WriteMode, _Decoder})
        when Kind =:= persistent_set;
             Kind =:= persistent_bag;
             Kind =:= persistent_duplicate_bag ->
    Dets;
table_dets({shelf_dets, _, _, _} = Dets) ->
    Dets.
