# [Server](@id api-server)

This page documents how to start and stop a server: [`serve`](@ref) and
[`serve!`](@ref), the [`Server`](@ref) they create, and the functions that act
on it. For every keyword in one table, see
[Configuration](../reference/configuration.md); for when to use which, the
[handlers guide](../guide/handlers.md).

| Name | Use |
|:--|:--|
| [`serve`](@ref) | start a server and block; the last line of a server program |
| [`serve!`](@ref) | start a server and return it; for tests, the REPL, several servers |
| [`Server`](@ref) | the running server |
| [`close(server)`](@ref Base.close(::Server)) | stop it, optionally with a grace period |
| [`wait(server)`](@ref Base.wait(::Server)) | block until it has stopped |
| [`isopen(server)`](@ref Base.isopen(::Server)) | whether it still accepts connections |
| [`port(server)`](@ref HTTPTypes.port(::Server)) | the port it listens on |
| [`Facil.connections(server)`](@ref Facil.connections) | its open connections |
| [`Facil.cluster`](@ref) | run several worker processes on one port and block |
| [`Facil.cluster!`](@ref) | the same, returning a [`Facil.Cluster`](@ref) |
| [`Facil.inherited_listener`](@ref) | in a worker: the launcher's listening socket |
| [`Facil.Listener`](@ref), [`Facil.open_listener`](@ref) | a listening socket for `serve!` to adopt |

```@docs
Facil
```

## Starting a server

```@docs
serve!
serve
```

## The `Server` object

```@docs
Server
Base.close(::Server)
Base.wait(::Server)
Base.isopen(::Server)
HTTPTypes.port(::Server)
Facil.connections
Facil.drain_server!
```

## Several processes on one port

The [several processes guide](../guide/cluster.md) shows these at work.

```@docs
Facil.cluster
Facil.cluster!
Facil.Cluster
Facil.restart!
Facil.worker_pids
Base.close(::Facil.Cluster)
Facil.inherited_listener
Facil.worker_id
Facil.Listener
Facil.open_listener
```
