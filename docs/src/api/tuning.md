# [Tuning and diagnostics](@id api-tuning)

This page documents the functions that report what a running process is doing
and the one garbage-collector knob Facil has. All are process-wide and cheap
enough to call from a metrics endpoint. The
[performance guide](../guide/performance.md) says when each one matters.

| Counter | Counts |
|:--|:--|
| [`Facil.connections(server)`](@ref Facil.connections) | open connections of one server |
| [`Facil.paused_requests()`](@ref Facil.paused_requests) | requests whose task handler has not finished |
| [`Facil.pending_bodies()`](@ref Facil.pending_bodies) | request bodies being received |
| [`Facil.pinned_bodies()`](@ref Facil.pinned_bodies) | response bodies not yet fully written |
| [`Facil.live_streams()`](@ref Facil.live_streams) | open streamed responses and event streams |
| [`Facil.open_websockets()`](@ref Facil.open_websockets) | open WebSocket connections |
| [`Facil.http2_stats()`](@ref Facil.http2_stats) | HTTP/2 connections, streams, cancelled and refused requests |
| [`Facil.http3_stats()`](@ref Facil.http3_stats) | HTTP/3 connections, handshakes, streams, Retry packets, datagrams |
| [`Facil.http3_available()`](@ref Facil.http3_available) | whether the C library was built with HTTP/3 |

```@docs
Facil.gc_headroom!
Facil.paused_requests
Facil.pinned_bodies
Facil.live_streams
Facil.http2_stats
Facil.http3_stats
Facil.http3_available
```

A metrics endpoint built from the counters:

```@eval
Main.example("tuning_metrics.jl")
```
