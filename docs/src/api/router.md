# [Routing](@id api-router)

A [`Router`](@ref) sends each request to a handler chosen by method and path,
reads path parameters, and runs middleware around it. It is a handler itself,
so [`serve`](@ref) and [`serve!`](@ref) take it as they are. The
[Routing guide](../guide/routing.md) shows it in complete programs.

## Routes

```@docs
Router
route!
group!
mount!
```

## Path parameters

```@docs
route_param
route_params
```

## Middleware

```@docs
use!
cors
access_log
```
