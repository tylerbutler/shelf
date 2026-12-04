-module(shelf_rescue_ffi).
-export([rescue/1]).

rescue(Fun) ->
    try
        {ok, Fun()}
    catch
        Class:Reason ->
            {error, unicode:characters_to_binary(
                io_lib:format("~tp:~tp", [Class, Reason], [{chars_limit, 4096}])
            )}
    end.
