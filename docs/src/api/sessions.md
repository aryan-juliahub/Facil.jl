# [Sessions and signing](@id api-sessions)

Signed cookies, per-visitor sessions kept in a signed cookie or in a store,
and CSRF tokens. All of it is pure Julia over HMAC-SHA256 from the `SHA`
standard library. The [sessions guide](../guide/sessions.md) shows them in
complete programs.

## Sessions

```@docs
sessions
session
Session
regenerate!
```

## Stores

```@docs
SessionStore
MemoryStore
Facil.load_session
Facil.save_session!
Facil.delete_session!
```

## CSRF

```@docs
csrf
csrf_token
```

## Signed cookies and values

```@docs
set_signed_cookie!
signed_cookie
Facil.sign
Facil.unsign
Facil.secure_compare
Facil.random_secret
```
