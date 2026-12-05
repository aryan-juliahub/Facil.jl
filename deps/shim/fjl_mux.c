#include "fjl_mux.h"

#include <stdatomic.h>

#define FJL_MUX_MAX 7
static const fjl_mux_ops_s *_Atomic backends[FJL_MUX_MAX + 1];
static atomic_int nbackends;

int fjl_mux_register(const fjl_mux_ops_s *ops) {
  const int id = atomic_fetch_add(&nbackends, 1) + 1;
  if (id > FJL_MUX_MAX)
    return -1;
  atomic_store(&backends[id], ops);
  return id;
}

const fjl_mux_ops_s *fjl_mux_of(http_s *h) {
  if (!h)
    return NULL;
  const int n = atomic_load(&nbackends);
  for (int i = 1; i <= n && i <= FJL_MUX_MAX; i++) {
    const fjl_mux_ops_s *o = atomic_load(&backends[i]);
    if (o && o->vtable == h->private_data.vtbl)
      return o;
  }
  return NULL;
}

const fjl_mux_ops_s *fjl_mux_by_handle(intptr_t handle) {
  if (!FJL_IS_MUX(handle))
    return NULL;
  return atomic_load(&backends[(handle >> FJL_MUX_ID_SHIFT) & FJL_MUX_MAX]);
}
