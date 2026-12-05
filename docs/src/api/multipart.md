# [Multipart forms](@id api-multipart)

Reading `multipart/form-data` bodies: HTML forms with files, `curl -F`,
`FormData`. [`multipart`](@ref) collects a form in memory;
[`multipart_parts`](@ref) yields the parts one at a time, for uploads that
should not be held in memory. The
[uploads guide](../guide/uploads.md) shows both in complete programs.

## A whole form

```@docs
multipart
MultipartForm
FormFile
```

## Part by part

```@docs
multipart_parts
FormPart
```

## Errors

```@docs
MultipartError
```

## Helpers

```@docs
Facil.safe_filename
Facil.multipart_body
```
