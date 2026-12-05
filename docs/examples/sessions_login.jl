using Facil

# A real app keeps password hashes, not passwords.
const PASSWORDS = Dict("ada" => "lovelace-1815")
const SECRET = get(ENV, "SESSION_SECRET", Facil.random_secret())

const app = Router()
use!(app, sessions(SECRET; store = MemoryStore()))
use!(app, csrf())

route!(app, "GET", "/") do req
    user = get(session(req), "user", nothing)
    user === nothing ? "not logged in\n" : "hello $user\n"
end

route!(app, "GET", "/login") do req
    form = """
        <form method="post" action="/login">
          <input name="user"> <input name="password" type="password">
          <input type="hidden" name="_csrf" value="$(csrf_token(req))">
          <button>Log in</button>
        </form>
        """
    Response(StatusCodes.OK, form; headers = [header.CONTENT_TYPE => "text/html; charset=utf-8"])
end

route!(app, "POST", "/login") do req
    form = Dict(parse_form(req))
    user, password = get(form, "user", ""), get(form, "password", "")
    expected = get(PASSWORDS, user, nothing)
    expected !== nothing && Facil.secure_compare(password, expected) ||
        return Response(StatusCodes.UNAUTHORIZED, "wrong user or password\n")
    s = regenerate!(session(req))
    s["user"] = user
    Response(StatusCodes.SEE_OTHER; headers = [header.LOCATION => "/"])
end

route!(app, "POST", "/logout") do req
    empty!(session(req))
    Response(StatusCodes.SEE_OTHER; headers = [header.LOCATION => "/"])
end

serve(app, "127.0.0.1", 8080)
