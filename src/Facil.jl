"""
    Facil

An HTTP/1.1 and HTTP/2 server for Julia built on [facil.io](https://github.com/boazsegev/facil.io).

[`serve`](@ref) and [`serve!`](@ref) run a handler: a function that takes an
HTTPTypes [`Request`](@ref) and returns a [`Response`](@ref). The same handler
can answer with a streamed response ([`stream`](@ref)), an event stream
([`sse`](@ref)), a file ([`sendfile`](@ref)) or a WebSocket
([`websocket`](@ref)). Facil also has pub/sub ([`publish`](@ref)), timers
([`every`](@ref)) and HTTPS ([`TLSConfig`](@ref)).

Facil re-exports every name of HTTPTypes, so `using Facil` is all a server needs.

# Examples
```jldoctest
julia> using Facil

julia> import Downloads

julia> server = serve!(0) do req
           Response(StatusCodes.OK, "hello")
       end;

julia> String(take!(Downloads.download("http://127.0.0.1:\$(port(server))/", IOBuffer())))
"hello"

julia> close(server)
```
"""
module Facil

using Libdl
using OpenSSL_jll
using nghttp2_jll
using Preferences: @load_preference
import Scratch
using HTTPTypes
import Sockets: send
import Dates

# `names` also lists names that are public without being exported (Julia 1.11).
for name in names(HTTPTypes)
    name === :HTTPTypes && continue
    (isdefined(Base, :isexported) && !Base.isexported(HTTPTypes, name)) || @eval export $name
end
export HTTPTypes, serve, serve!, Server, every
export Buffer, Stream, Spool, Reject, RequestHead, BodyStream, body_stream, body_chunks
export TLSConfig, TLSError, reload!
export websocket, WebSocket, send, subscribe, unsubscribe, publish
export stream, ResponseStream, sse, SSEStream, write_event, last_event_id, sendfile, CompressOptions
export client_address, client_certificate, isconnected, on_disconnect
export cancel_token, CancelToken, iscancelled, on_cancel
export query_params, query_param, parse_query, parse_form, decoded_path, percent_encode, percent_decode
export cookies, set_cookie!, delete_cookie!, set_signed_cookie!, signed_cookie
export multipart, multipart_parts, MultipartForm, FormFile, FormPart, MultipartError
export Router, route!, use!, mount!, group!, route_param, route_params, cors, access_log
export sessions, session, Session, SessionStore, MemoryStore, regenerate!, csrf, csrf_token
export json_response

# Documented names that are not exported, mostly because Base or another
# package exports the same name. `public` exists from Julia 1.11.
@static if VERSION >= v"1.11.0-DEV.469"
    eval(Expr(:public, :sleep, :Timer, :is_upgrade, :WebSocketUpgrade, :pending_bytes, :open_websockets,
              :Subscription, :slow_subscribers!, :slow_subscriber_stats, :websocket_compressor!,
              :ischunked, :BodyAborted, :pending_bodies, :json_bytes, :json_value, :wait_drain,
              :write_comment, :mime_type, :register_mime!, :compressible_type, :compress_response,
              :gzip, :zstd, :brotli, :connections, :drain_server!, :gc_headroom!, :paused_requests,
              :pinned_bodies, :live_streams, :test_request, :test_response, :http2_stats, :http3_stats, :http3_available,
              :sign, :unsign, :secure_compare, :random_secret, :safe_filename, :multipart_body,
              :load_session, :save_session!, :delete_session!,
              :Listener, :open_listener, :inherited_listener, :cluster, :cluster!, :Cluster,
              :restart!, :worker_pids, :worker_id))
end

include("libfjl.jl")
include("reactor.jl")
include("cancel.jl")
include("request.jl")
include("response.jl")
include("listener.jl")
include("server.jl")
include("body.jl")
include("signals.jl")
include("cluster.jl")
include("async.jl")
include("timers.jl")
include("websockets.jl")
include("pubsub.jl")
include("tls.jl")
include("compress.jl")
include("streaming.jl")
include("sse.jl")
include("static.jl")
include("url.jl")
include("cookies.jl")
include("signing.jl")
include("multipart.jl")
include("router.jl")
include("sessions.jl")
include("json.jl")
include("testing.jl")

function __init__()
    load_libfjl()
    init_reactor()
    init_server()
    init_body()
    init_async()
    init_websockets()
    init_streaming()
    init_sse()
    init_static()
end

include("precompile.jl")

end
