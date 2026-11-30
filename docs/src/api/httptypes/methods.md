```@meta
CurrentModule = HTTPTypes
```

# Methods

This page documents [`HTTPMethod`](@ref), the type of a request's method, and
the `Methods` constants. Use it when you branch on the method of a request or
need to know which methods count as safe or idempotent.

## Using methods

`method(req)` returns an `HTTPMethod`. Compare it with a constant or with a
string:

```@repl methods
using HTTPTypes
req = Request(; method = "POST", uri = "/users");
method(req) == Methods.POST
method(req) == "POST"
```

The ten standard methods are constants. Any other valid token is an extension
method and works the same way:

```@repl methods
purge = HTTPMethod("PURGE")
purge == "PURGE", is_safe(purge)
```

Methods are case-sensitive, as HTTP requires. `"get"` is a valid token, but it
is not `GET`:

```@repl methods
HTTPMethod("get") == Methods.GET
```

The constants and their properties:

```@eval
using HTTPTypes, Markdown
rows = ["| `Methods.$n` | `$n` | $(is_safe(getfield(Methods, Symbol(n))) ? "yes" : "no") | $(is_idempotent(getfield(Methods, Symbol(n))) ? "yes" : "no") |" for n in HTTPTypes._M_NAMES]
Markdown.parse("| Constant | Token | Safe | Idempotent |\n|:--|:--|:--|:--|\n" * join(rows, "\n"))
```

## Reference

```@docs
HTTPMethod
Methods
is_safe
is_idempotent
```

See also [`InvalidMethod`](@ref) on the [errors page](errors.md).
