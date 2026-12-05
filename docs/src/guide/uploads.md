# [Forms with files and uploads](@id uploads-guide)

This page shows how to receive `multipart/form-data`: the body an HTML form
with `enctype="multipart/form-data"` sends, and what `curl -F` and `fetch`
with a `FormData` send. It covers reading a whole form into memory, reading
large uploads part by part while they arrive, the limits, the errors, and
what to do with the file names clients send.

| You want | Call |
|---|---|
| the fields and files of a form, in memory | [`multipart`](@ref)`(req)`, a [`MultipartForm`](@ref) |
| the parts one by one, read as they upload | `for part in `[`multipart_parts`](@ref)`(req)`, each a [`FormPart`](@ref) |
| a name safe to create a file under | [`Facil.safe_filename`](@ref)`(part.filename)` |
| a body to test a handler with | [`Facil.multipart_body`](@ref)`(parts)` |

A form without files that is sent as `application/x-www-form-urlencoded` is
read with [`parse_form`](@ref) instead; see
[Query strings and forms](urls-and-forms.md).

## A form with a file

[`multipart`](@ref)`(req)` parses the body and returns a
[`MultipartForm`](@ref). `form.fields` are the text fields as `name => value`
pairs, the shape `parse_form` returns, and `form.files` are the uploaded
files as `name => `[`FormFile`](@ref) pairs. `get(form, name, default)` and
`form[name]` look a name up in both:

```@eval
Main.example("uploads_form.jl")
```

```sh
$ curl -F 'name=Ada Lovelace' -F 'avatar=@ada.png' http://127.0.0.1:8080/profile
hello Ada Lovelace, avatar ada.png (image/png, 48213 bytes)
$ curl -F 'name=Ada Lovelace' http://127.0.0.1:8080/profile
hello Ada Lovelace, no avatar
$ curl -i -d 'name=Ada' http://127.0.0.1:8080/profile
HTTP/1.1 415 Unsupported Media Type
...
```

- A [`FormFile`](@ref) has `filename`, `content_type` and `data` (the bytes);
  `sizeof(file)` is its size.
- A name can repeat (`<input type="file" multiple>`, checkboxes): there is
  one pair per occurrence, in the order of the body.
  `[f for (name, f) in form.files if name == "photos"]` collects them.
- What decides between a field and a file is the part itself: a part with a
  `filename` is a file. A client can send a file under the name where you
  expect text, or text where you expect a file; check the type of what
  `get(form, name, default)` returns, as the example does.
- Everything is in memory: the body (16 MiB at most with the default
  `body_in_memory`) and a copy of each file. That is right for avatars and
  documents. For anything large, read the parts as they arrive.

## Large uploads, part by part

[`multipart_parts`](@ref)`(req)` is an iterator. Each [`FormPart`](@ref) has
the part's `name`, `filename` and `content_type`, and is an `IO` from which
you read the part's data. Give the route a streamed request body
(`before_body = head -> Stream()`, see
[Request bodies and uploads](bodies.md)) and the data comes straight from
the connection: the handler starts when the head of the request has arrived,
and each read takes what the client has sent so far. A 10 GiB upload passes
through a few megabytes of memory: the parser holds one piece of the body,
and the stream at most its `high_water` (4 MiB) of what has not been read.

```@eval
Main.example("uploads_stream.jl")
```

```sh
$ curl -F 'title=holiday' -F 'video=@video.mp4' -F 'notes=@notes one.txt' http://127.0.0.1:8080/upload
video.mp4: 31457280 bytes
notes_one.txt: 6 bytes
```

- **Read a part before moving on.** The parts share one connection, so a
  part can be read only until the loop asks for the next one. What you did
  not read is skipped, and the part is then at its end.
- `write(io, part)` copies a part to a file or socket piece by piece.
  `read(part)` and `read(part, String)` collect it, `readavailable(part)`
  gives the piece that is ready, `eof(part)` tells when it has ended.
- A text field is a part without a `filename`: `read(part, String)`.
- Streaming needs a task handler (the default with `julia -t 2` or more). An
  inline handler is called only when the whole body has been received; see
  [Streaming an upload to the handler](bodies.md#Streaming-an-upload-to-the-handler).
- When the client disconnects mid-upload the read throws
  [`Facil.BodyAborted`](@ref). The example removes the partial file and lets
  the error go; Facil does not log it, since there is no one to answer.
- `multipart_parts` also works on a buffered or spooled body. With
  [`Spool`](@ref)`()` the body is on disk first and the parts are read from
  the file.

## Limits

Both functions take the same keywords:

| Keyword | Default | Limits |
|---|---|---|
| `max_parts` | 1000 | parts in one body |
| `max_files` | `max_parts` | parts that are files |
| `max_field_size` | 1 MiB | bytes of one field's value |
| `max_file_size` | no limit | bytes of one file |
| `max_header_size` | 8 KiB | bytes of the headers of one part |

The size of the body as a whole is the server's business: `max_body_size`
(50 MiB by default) for every request and `body_in_memory` for buffered
ones. Raise `max_body_size` for a server that takes large uploads, and use
`before_body` to keep every other route small, as the example above does.

A limit is enforced when it is passed, not at the end: reading a file stops
with an error at the first byte over `max_file_size`. A part you skip is not
measured against `max_field_size` or `max_file_size`.

## Errors

A body that cannot be accepted throws a [`MultipartError`](@ref) with the
status the client should get:

| `status` | Thrown when |
|---|---|
| `415` | the request's `content-type` is not `multipart/form-data` |
| `400` | the boundary is missing or invalid, part headers are malformed, a part has no `content-disposition: form-data` with a `name`, or the body ends before its closing boundary |
| `413` | a limit above was passed |

You do not have to catch it. **A `MultipartError` that leaves the handler is
answered with its status**, with the standard reason as the body, and is not
logged as a server error: it is the client's mistake. Every other exception
still gives a `500`. Catch it when you want to answer with a body of your
own:

```@example uploads
using Facil

function upload(req)
    form = try
        multipart(req; max_file_size = 1024)
    catch e
        e isa MultipartError || rethrow()
        return json_response((error = e.message,); status = e.status)
    end
    "got $(length(form.files)) file(s)"
end

big = Facil.multipart_body(["doc" => FormFile("big.txt", "text/plain", "x"^2000)])
res = Facil.test_response(upload, "POST", "/", big.body; headers = ["content-type" => big.content_type])
status(res), String(copy(body(res)))
```

In a streamed upload the error can come in the middle of the loop, after
some parts were handled. Undo what must not stay (the example above removes
the file it was writing).

## What the parser accepts

The parser follows RFC 7578 and is strict where leniency has caused
security problems in other servers, since a proxy or a scanner in front may
read the same bytes differently:

- Lines end in CRLF. A body with bare line feeds is refused.
- The boundary is the one of the `content-type` header, 1 to 70 characters.
  Text before the first boundary and after the closing one is ignored.
- A part must have exactly one `content-disposition` header, of type
  `form-data`, with one `name`. A repeated `name` or `filename` parameter is
  refused rather than resolved one way or the other.
- Control characters in part headers are refused, as are folded header
  lines.
- A boundary line inside a file's data ends the file; that is the format.
  Clients choose a boundary that does not occur in the data.
- The scan for the boundary takes time proportional to the size of the
  body, whatever the bytes are; no input makes it slower than that.

Text is handled as browsers send it:

- Field names and file names are UTF-8. Bytes that are not valid UTF-8 are
  read as ISO-8859-1, so the result is always a valid string.
- `filename*=UTF-8''na%C3%AFve.txt` (RFC 5987), which some non-browser
  clients send, is decoded and wins over `filename`.
- Browsers write a `"` in a name as `%22` and a line break as `%0D%0A`.
  These are left as sent: the same characters can be a literal part of a
  name, and there is no telling which.
- A field's value is its bytes as a `String`. A part or a `_charset_` field
  that declares ISO-8859-1 has it converted to UTF-8; any other charset is
  left as sent.

## File names are client input

`part.filename` and `file.filename` are whatever the client wrote. Facil
drops the directory (`../../etc/passwd` and `C:\Users\ada\cv.pdf` arrive as
`passwd` and `cv.pdf`), but the rest is untouched: it can be empty, `..`,
start with a dot, be 5000 characters long or be the name of a file you
already have.

- **Best: do not use it as a name at all.** Store the file under an id you
  generate and keep the client's name in your database, to show it later.
- If you do want it on disk, pass it through
  [`Facil.safe_filename`](@ref) first, and decide what happens when two
  uploads have the same name.

```@example uploads
Facil.safe_filename.(["report 2026.pdf", "../../etc/passwd", ".htaccess", "", "naïve café.txt"])
```

The `content_type` of a file is a claim too. Decide what a file is from its
content, and when you serve uploads back, do it from a place where they
cannot run as your pages: another host name, or with
`content-disposition: attachment` and `x-content-type-options: nosniff`.

## Testing an upload handler

[`Facil.multipart_body`](@ref) builds a body and its `content-type` from
`name => value` pairs, a string for a field and a [`FormFile`](@ref) for a
file, for [`Facil.test_response`](@ref) or any HTTP client:

```@example uploads
form = Facil.multipart_body(["name" => "Ada", "avatar" => FormFile("ada.png", "image/png", UInt8[0x89, 0x50, 0x4e, 0x47])])

handler(req) = (f = multipart(req); "name=$(f["name"]) avatar=$(f["avatar"].filename), $(sizeof(f["avatar"])) bytes")

body(Facil.test_response(handler, "POST", "/profile", form.body; headers = ["content-type" => form.content_type]))
```

Without a request, `multipart(body, content_type)` and
`multipart_parts(body, content_type)` parse a string, bytes or any `IO`.

## Cost

`bench/multipart/run.sh parse` gives one body, a file between two small
fields, to Facil's parser and to [busboy](https://github.com/mscdex/busboy)
1.6.0, the parser under multer, in 64 KiB pieces from memory, and counts
the file's bytes. On the Apple M5 Pro of the
[benchmarks](../reference/benchmarks.md), with Julia 1.13.0 and Node
22.23.2 on 5 December 2026, in MiB of body per second (the median of three
runs, each itself a median):

| Body | `multipart_parts` | `multipart` | busboy |
|:--|--:|--:|--:|
| 1 MiB of random bytes | 8,762 | 11,003 | 3,887 |
| 1 MiB of text lines | 8,106 | 9,974 | 3,877 |
| 100 MiB of random bytes | 8,321 | 7,581 | 4,617 |
| 100 MiB of text lines | 7,772 | 8,839 | 4,025 |

Parsing is not what limits an upload. `bench/multipart/run.sh upload`
sends real uploads with `curl -F` over loopback to the streaming handler
above and to a Node server that pipes the request into busboy; both count
the file's bytes. The same machine and day, MiB per second, median of
three runs:

| Uploads | Facil | Node.js with busboy |
|:--|--:|--:|
| 200 files of 1 MiB on one connection | 2,277 | 2,106 |
| 5 files of 100 MiB on one connection | 4,755 | 3,680 |

These are numbers from one machine with client and server on the same
host; run the script to get yours.

## Coming from other libraries

| Elsewhere | Facil |
|---|---|
| multer `upload.single('avatar')`, then `req.file`, `req.body` | `form = multipart(req)`, then `form["avatar"]`, `form.fields` |
| multer `upload.array('photos', 12)` | `multipart(req; max_files = 12)`, `[f for (k, f) in form.files if k == "photos"]` |
| multer `limits: {fileSize, files, fieldSize, parts}` | `max_file_size`, `max_files`, `max_field_size`, `max_parts` |
| multer `LIMIT_FILE_SIZE` error | a [`MultipartError`](@ref) with `status == 413`, answered as `413` by default |
| busboy `bb.on('file', (name, stream, info) => ...)` | `for part in multipart_parts(req)`, with `part.name`, `part.filename`, `part.content_type` and `part` itself as the stream |
| busboy `stream.pipe(fs.createWriteStream(path))` | `open(io -> write(io, part), path, "w")` |
| busboy `stream.resume()` to skip a file | go on to the next part |
| formidable `form.parse(req)` | `multipart(req)` |
| HTTP.jl `HTTP.parse_multipart_form(req)` | `multipart(req)` |

busboy's default reads file names as Latin-1 (`defParamCharset`), which
garbles UTF-8 names unless it is changed; Facil reads UTF-8 first.
