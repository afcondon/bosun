%% The local time to the second, `2026-12-30 10:19:05`: the BEAM twin of
%% Log.js. `now/0` is the same text for Erlang callers that print a log line
%% themselves (Resident.erl).
-module(bosun_cLI_log@foreign).
-export([stamp/0, now/0]).

stamp() -> fun() -> now() end.

now() ->
    {{Y, Mo, D}, {H, Mi, S}} = calendar:local_time(),
    unicode:characters_to_binary(
      io_lib:format("~4..0b-~2..0b-~2..0b ~2..0b:~2..0b:~2..0b", [Y, Mo, D, H, Mi, S])).
