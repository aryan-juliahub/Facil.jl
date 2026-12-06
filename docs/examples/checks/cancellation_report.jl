# A client that gives up after half a second: the report stops, the callback runs.
t = time()
run(ignorestatus(`curl -s --max-time 0.5 $(base_url(ex))/report`))
@test wait_until(() -> http(ex, "GET", "/stopped").body == "1 report(s) stopped\n"; timeout = 5)
@test time() - t < 4
# The timed wait ends early too, and a stream's token is set.
run(ignorestatus(`curl -s --max-time 0.5 $(base_url(ex))/wait`))
run(pipeline(ignorestatus(`curl -s -N --max-time 0.5 $(base_url(ex))/feed`); stdout = devnull))
# /wait would end by itself after 5 s, so a limit under that shows it woke early.
@test wait_until(() -> Facil.paused_requests() == 0 && Facil.live_streams() == 0;
                 timeout = get(ENV, "CI", "") == "true" ? 4.5 : 3)
# A client that waits gets everything, and nothing more is counted.
@test endswith(http(ex, "GET", "/report").body, "row 50\n")
@test http(ex, "GET", "/stopped").body == "1 report(s) stopped\n"
