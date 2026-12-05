# Third-party notices

Facil.jl includes code from the projects below. Each keeps its own licence.

## facil.io

Facil.jl builds facil.io (fetched at a pinned commit by `deps/build_local.jl`
or `deps/fetch_facil.sh`, with the patches in `deps/patches`) into its native
library. Licence: MIT, reproduced here.

```
Copyright (c) 2016-2019 Boaz Segev
```

## nghttp2

`deps/shim/nghttp2` holds the public header of [nghttp2](https://nghttp2.org)
1.52.0 (`nghttp2.h`, and `nghttp2ver.h` filled in for that release). Facil's
native library is compiled against it and linked to the nghttp2 library that
Julia ships. Licence: MIT, in `deps/shim/nghttp2/COPYING`.

```
Copyright (c) 2012, 2014, 2015, 2016 Tatsuhiro Tsujikawa
Copyright (c) 2012, 2014, 2015, 2016 nghttp2 contributors
```

## http (Rust crate)

`lib/HTTPTypes` is a Julia port of the Rust [`http`](https://github.com/hyperium/http)
crate, version 1.5.0, including its tests. Licence: MIT or Apache-2.0, at your
option; full texts in `lib/HTTPTypes/LICENSE-MIT` and `lib/HTTPTypes/LICENSE-APACHE`.

```
Copyright (c) 2017 http-rs authors
```
