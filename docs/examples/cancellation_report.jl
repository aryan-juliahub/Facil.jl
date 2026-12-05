using Facil

const STOPPED = Threads.Atomic{Int}(0)

# Slow work that takes a token and stops between steps.
function build_report(token)
    rows = String[]
    for step in 1:50
        iscancelled(token) && return nothing
        Facil.sleep(0.1)                     # one slice of slow work
        push!(rows, "row $step")
    end
    join(rows, "\n") * "\n"
end

function app(req)
    p = path(uri(req))
    if p == "/report"
        token = cancel_token(req)
        on_cancel(() -> Threads.atomic_add!(STOPPED, 1), token)
        report = build_report(token)
        return report === nothing ? Response(StatusCodes.SERVICE_UNAVAILABLE) : report
    elseif p == "/wait"
        # A sleep that ends early when the client leaves.
        left = wait(cancel_token(req); timeout = 5)
        return left ? Response(StatusCodes.SERVICE_UNAVAILABLE) : "waited\n"
    elseif p == "/feed"
        return stream(req) do io
            token = cancel_token(io)
            n = 0
            while !wait(token; timeout = 0.1) && n < 50
                println(io, "tick ", n += 1)
                flush(io)
            end
        end
    elseif p == "/stopped"
        return "$(STOPPED[]) report(s) stopped\n"
    end
    Response(StatusCodes.NOT_FOUND)
end

serve(app, "127.0.0.1", 8080)
