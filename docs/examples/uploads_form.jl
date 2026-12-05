using Facil

const app = Router()

route!(app, "POST", "/profile") do req
    form = multipart(req; max_files = 1, max_file_size = 2 * 1024 * 1024)
    name = get(form, "name", "")
    name isa String && !isempty(name) || return Response(StatusCodes.BAD_REQUEST, "name is required\n")
    avatar = get(form, "avatar", nothing)
    avatar isa FormFile || return "hello $name, no avatar\n"
    "hello $name, avatar $(avatar.filename) ($(avatar.content_type), $(sizeof(avatar)) bytes)\n"
end

serve(app, "127.0.0.1", 8080)
