# [Queries, forms and cookies](@id api-urls)

Helpers that decode the request target and form bodies, and read and write
cookies. The guides [Query strings, paths and forms](../guide/urls-and-forms.md)
and [Cookies](../guide/cookies.md) show them in complete programs.

## Query strings and paths

```@docs
query_param
query_params
decoded_path
parse_query
parse_form
percent_decode
percent_encode
```

## Cookies

```@docs
cookies
set_cookie!
delete_cookie!
```

Signed cookies are on the [Sessions and signing](sessions.md) page, and
`multipart/form-data` bodies on the [Multipart forms](multipart.md) page.
