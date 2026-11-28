# [JSON](@id json-guide)

This page shows how to send and receive JSON. Facil writes JSON itself:
[`json_response`](@ref) turns a Julia value into a response. To read JSON you
add a JSON package, because the body of a request is a `String` that any parser
accepts. The examples use [JSON.jl](https://github.com/JuliaIO/JSON.jl)
version 1; JSON3.jl and others work the same way.

For a complete JSON API with routing, storage and tests, follow the
[tutorial](../getting-started/tutorial.md). This page is the reference for the
JSON part.

## A JSON endpoint

```@eval
Main.example("json_api.jl")
```

```sh
$ curl http://127.0.0.1:8080/greet -H 'Content-Type: application/json' -d '{"name":"Ada"}'
{"greeting":"hello Ada","length":3}
$ curl http://127.0.0.1:8080/greet -H 'Content-Type: application/json' -d '{not json'
{"error":"the body must be a JSON object"}
```

## Sending JSON

[`json_response`](@ref) writes a value as JSON and returns the response, with
`content-type: application/json` already set:

```@example json
using Facil

res = json_response((status = "ok", items = [1, 2, 3]))
println(as_str(headers(res)["content-type"]))
print(String(copy(body(res))))
```

`status` sets the status code and `headers` adds headers:

```@example json
res = json_response((error = "no such note",); status = StatusCodes.NOT_FOUND,
                    headers = [header.CACHE_CONTROL => "no-store"])
println(status(res))
print(String(copy(body(res))))
```

The body of the response is a `Vector{UInt8}`: the value is written straight
into the bytes that go to the socket, and they are sent without a copy.
(`String(copy(...))` above only makes them printable here.)

| Julia value | JSON |
|:--|:--|
| a named tuple, or a struct of your own | an object of its fields, in field order |
| a `Dict` (keys: strings, symbols or integers) | an object |
| a vector, tuple or set | an array |
| a string, `Symbol`, `Char`, enum, `Date`, `DateTime`, `UUID` | a string |
| an integer | digits |
| a `Float64` or `Float32` | the shortest text that reads back as the same number: `1.5`, `3.0`, `1.0e-7` |
| `true`, `false` | `true`, `false` |
| `nothing`, `missing` | `null` |

Three rules are worth knowing before you rely on it:

- **Strings are escaped and always leave as valid UTF-8.** `"`, `\` and
  control characters are escaped; other characters are written as they are.
  A string that is not valid UTF-8 (bytes read from a file or a socket) has
  each invalid sequence replaced by U+FFFD, the replacement character.
- **`NaN` and `Inf` throw.** JSON has no way to write them, so
  `json_response((x = NaN,))` throws an `ArgumentError`, and an exception that
  leaves a handler is a 500. Replace them (with `nothing`, say) before sending.
- **The output is compact.** There is no pretty-printing and no option to
  rename or skip fields. For those, serialise with a JSON package, as shown
  [below](#Using-a-JSON-package-to-write).

A struct needs no declaration to be written:

```@example json
struct Note
    id::Int
    text::String
    tags::Vector{String}
end

print(String(Facil.json_bytes([Note(1, "buy milk", ["home"]), Note(2, "call Ada", String[])])))
```

[`Facil.json_bytes`](@ref) is the writer on its own: it returns the bytes
without a response around them, for a WebSocket message or a file.

To give one of your types another form, add a method to
[`Facil.json_value`](@ref) that returns the value to write in its place:

```@example json
struct Money
    cents::Int
end
Facil.json_value(m::Money) = string(m.cents ÷ 100, ".", lpad(m.cents % 100, 2, '0'))

print(String(Facil.json_bytes((item = "tea", price = Money(350)))))
```

## Making it fast

Sending a JSON response is two steps, building the data and writing it, and
for anything but a tiny response they cost more than the rest of the request.
These are times for one response with 440 records (50 KB), on one thread of
the machine that runs the [benchmarks](../reference/benchmarks.md):

| Data built per request | Written with | Time |
|:--|:--|--:|
| `Dict{String,Any}` per record, `"user$i"` | `JSON.json` | 377 µs |
| named tuple per record, `"user$i"` | `JSON.json` | 151 µs |
| named tuple per record, `"user$i"` | `json_response` | 95 µs |
| named tuple per record, `"user" * string(i)` | `json_response` | 46 µs |

- **Build named tuples or structs, not `Dict{String,Any}`.** A dictionary per
  record allocates, hashes every key and boxes every value: here it is about
  70% of the first row. A named tuple is as short to write
  (`(id = i, name = n)`), its fields have concrete types, and a vector of them
  is one allocation.
- **Use `json_response` for the writing.** It knows the field names and types
  when your handler is compiled, and writes each number and string directly
  into the output. A `Dict{String,Any}` is accepted, but each value's type has
  to be looked up while writing, which costs as much as it does in a JSON
  package.
- **Join strings with `*` and `string(n)` rather than interpolating a number.**
  `"user$i"` takes about 75 ns and five allocations for an integer `i`;
  `"user" * string(i)` takes about 20 ns. With hundreds of records this was
  the largest cost left (the last two rows).
- **Pass `sizehint` for a large document of known size.** The output buffer
  starts at 256 bytes and doubles; `json_response(x; sizehint = 64 * 1024)`
  skips the regrowth, worth a few microseconds on the last row.
- **If the document does not change between requests,** write it once
  (`Facil.json_bytes`) and return the same bytes every time, as
  [Performance tuning](performance.md) describes.

With the last row's code, Facil builds and sends this 50 KB response
1.27× as fast as Node.js does with `JSON.stringify`, and the 1 KB one
1.34× as fast (rows 19 and 19a of the [benchmarks](../reference/benchmarks.md)).

## Using a JSON package to write

Any package that produces a `String` or bytes fits. Set the content type
yourself, because a `String` body is otherwise labelled
`text/plain; charset=utf-8`:

```@example json
using JSON

res = Response(StatusCodes.OK, JSON.json((status = "ok", items = [1, 2, 3]); pretty = true);
               headers = [header.CONTENT_TYPE => "application/json"])
print(body(res))
```

JSON is UTF-8 by definition, so `application/json` needs no `charset`.
`content-length` is set by Facil either way.

For large responses, turn on [compression](compression.md): JSON compresses
well.

## Reading JSON

[`body`](@ref)`(req)` is the request body as a `String`. Parse it:

```@example json
req = Request(Methods.POST, "/greet", """{"name":"Ada","tags":["a","b"]}""";
              headers = [header.CONTENT_TYPE => "application/json"])

data = JSON.parse(body(req))
data["name"], data["tags"]
```

`JSON.parse` returns objects as a dictionary type (`JSON.Object{String,Any}`),
arrays as `Vector{Any}`, and numbers, strings, booleans and `nothing`. It can
also parse straight into a struct:

```@example json
struct Greeting
    name::String
    tags::Vector{String}
end

JSON.parse(body(req), Greeting)
```

Three things go wrong with JSON from the network, and each deserves its own
answer:

| Problem | How you notice | Answer |
|---|---|---|
| The body is not JSON (or is empty) | `JSON.parse` throws | 400 |
| It is JSON but not the shape you expect | it is an array where you wanted an object, a field is missing or has the wrong type | 400 or 422 |
| The client sent something else (`text/plain`, a form) | the `content-type` header | 415 |

!!! warning "Catch parse errors"
    An exception that escapes the handler becomes a `500 Internal Server Error`
    and a stack trace in your log (see [Errors and logging](errors.md)). Bad
    input from a client is not a server error: wrap the parse in `try` and
    answer 400, as `json_body` does in the example.

Check types before you use values. `data["name"]` on an array throws, and a
`"name"` that is a number will break code that expects a string much later.
The example checks `data isa AbstractDict` and `name isa AbstractString`
before going on.

## Checking the content type

The `content-type` header may carry parameters (`application/json;
charset=utf-8`) and any letter case, so compare a lowercased prefix rather
than the whole value:

```@example json
function is_json(req)
    ct = get(headers(req), header.CONTENT_TYPE, nothing)
    ct !== nothing && startswith(lowercase(as_str(ct)), "application/json")
end

is_json(req), is_json(Request(Methods.POST, "/greet", "name=Ada"))
```

## Large bodies

By default a request body is read into memory before the handler runs, up to
`body_in_memory` (16 MiB); a larger body is answered with 413 by Facil and
your handler is not called. A JSON API rarely needs megabytes: lower the limit
to what you expect, as the example does with `body_in_memory = 1024 * 1024`.
That 413 has a plain-text body, not your API's JSON error format.

`JSON.parse` needs the whole document, so there is nothing to gain from
streaming a JSON body. For genuinely large uploads, take newline-delimited
JSON and parse it line by line from [`body_stream`](@ref)`(req)`; see
[Request bodies and uploads](bodies.md).

For large JSON responses, see [Making it fast](#Making-it-fast) above.

## See also

- The [tutorial](../getting-started/tutorial.md) builds a JSON API step by step.
- [Reading requests](requests.md) for query parameters and headers.
- [Sending responses](responses.md) for status codes and headers.
- [Routing](routing.md).
- API: [`json_response`](@ref), [`Facil.json_bytes`](@ref), [`Facil.json_value`](@ref), [`body`](@ref), [`Response`](@ref), [`header`](@ref).
