%% Hosting a group inside this VM: the BEAM twin of Groups.js.
%%
%% A hosted group is one Erlang process, the GROUP PROCESS, registered as
%% 'bosun_group:<name>'. Starting it runs the same code `bosun supervise
%% <compose> <registry>` runs: read and validate the spec, bring the group up,
%% open its resident (Resident.erl). The resident's owner and listener are
%% linked to the group process, and the listening socket is the group
%% process's own, so stopping the group process stops all of it and frees its
%% port. Its services are OS processes and are not touched.
%%
%% Nothing here keeps a group alive. The group is a service of the group that
%% hosts it, which reads it by its port and restarts it by its restart policy,
%% as it would a process; a second keeper here would restart it twice.
%%
%% Groups share the VM and nothing else: one dying takes no other with it.
-module(bosun_cLI_groups@foreign).
-export([hostsGroups/0, hostGroupImpl/0, dropGroupImpl/0, ownPidImpl/0]).

hostsGroups() -> true.

hostGroupImpl() ->
    fun(Name, Port, Start) ->
        stop(Name),
        case port_free(Port) of
            false -> false;
            true ->
                Pid = spawn(fun() -> Start(), receive after infinity -> ok end end),
                catch register(registered_name(Name), Pid),
                true
        end
    end.

dropGroupImpl() -> fun(Name) -> stop(Name) end.

ownPidImpl() -> fun() -> list_to_integer(os:getpid()) end.

registered_name(Name) -> binary_to_atom(<<"bosun_group:", Name/binary>>).

%% Stop the group process and wait until it is gone, so that its port is free
%% when this returns. True if there was one.
stop(Name) ->
    case whereis(registered_name(Name)) of
        undefined -> false;
        Pid ->
            Monitor = erlang:monitor(process, Pid),
            exit(Pid, kill),
            receive {'DOWN', Monitor, process, Pid, _} -> ok after 5000 -> ok end,
            true
    end.

port_free(Port) ->
    case gen_tcp:listen(Port, [{reuseaddr, true}]) of
        {ok, Socket} -> gen_tcp:close(Socket), true;
        {error, _} -> false
    end.
