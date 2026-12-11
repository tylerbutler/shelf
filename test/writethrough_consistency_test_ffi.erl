-module(writethrough_consistency_test_ffi).
-export([close_dets_by_path/1]).

%% Close the DETS table registered under the canonical path. A missing
%% entry is a test setup error, so fail instead of skipping the injection.
close_dets_by_path(Path) ->
    {ok, Canonical} = shelf_ffi:validate_path(Path, <<"/">>),
    [{Canonical, Name}] = ets:lookup(shelf_dets_registry, Canonical),
    ok = dets:close(Name),
    nil.
