# Runs each test file under a time limit, so a hung file fails the run instead of stalling it.
# FACIL_TEST_FILE_TIMEOUT is the limit in seconds for one file (900 by default, 0 for none).
const FILE_TIMEOUT = parse(Float64, get(ENV, "FACIL_TEST_FILE_TIMEOUT", "900"))
const FILE_GRACE = 60

# True when `secs` have passed and `done` is still unset.
function overdue(done, secs)
    t0 = time()
    while !done[] && time() - t0 < secs
        sleep(0.5)
    end
    !done[]
end

# A file past its limit gets an error thrown into its task, which the enclosing test set
# records; that works only for a task parked in a wait, which is what a lost wake-up leaves.
function watched_include(file; limit = FILE_TIMEOUT, grace = FILE_GRACE)
    path = joinpath(@__DIR__, file)
    limit > 0 || return Base.include(Main, path)
    killer = hard_limit(limit + grace)
    killer === nothing || (println(killer, file); flush(killer))
    done = Threads.Atomic{Bool}(false)
    runner = current_task()
    Threads.@spawn begin
        overdue(done, limit) || return
        Core.println(Core.stderr, "test/$file is still running after $limit s (FACIL_TEST_FILE_TIMEOUT)")
        runner.queue === nothing && return
        schedule(runner, ErrorException("test/$file did not finish in $limit s"); error = true)
    end
    try
        Base.include(Main, path)
    finally
        done[] = true
    end
end

# A file that cannot be interrupted (a loop, a blocked C call) holds every Julia task back
# at the next collection, so the last resort is a child process: it hears of each file on
# its standard input and kills this process when the next one is `secs` late.
const KILLER = Ref{Any}(nothing)
const KILLER_SCRIPT = raw"""
last=
while t0=$SECONDS; IFS= read -r -t "$1" line; do last=$line; done
[ $((SECONDS - t0)) -ge "$1" ] && kill -0 "$2" 2>/dev/null || exit 0
echo "test/$last could not be stopped after $1 s: killing the test process" >&2
kill -9 "$2"
"""
function hard_limit(secs)
    KILLER[] === nothing || return KILLER[]
    bash = Sys.which("bash")
    bash === nothing && return nothing
    cmd = `$bash -c $KILLER_SCRIPT watchdog $(ceil(Int, secs)) $(getpid())`
    KILLER[] = open(pipeline(cmd; stdout = devnull, stderr = stderr), "w")
end
