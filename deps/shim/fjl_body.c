#include "fjl_body.h"
#include "fjl_mux.h"

#include <http_internal.h>

int fjl_body_configure(void (*on_headers)(http_s *, int64_t,
                                          http1_body_plan_s *),
                       int (*on_data)(http_s *, void *, const uint8_t *,
                                      size_t),
                       void (*on_abort)(void *, int32_t), size_t mem_limit,
                       size_t read_chunk,
                       uint8_t *(*stream_buf)(void *, size_t, size_t *)) {
  http1_body_configure((http1_body_config_s){.on_headers = on_headers,
                                             .on_data = on_data,
                                             .on_abort = on_abort,
                                             .mem_limit = mem_limit,
                                             .read_chunk = read_chunk,
                                             .stream_buf = stream_buf});
  return 0;
}

int fjl_body_info(http_s *h, http1_body_info_s *out) {
  const fjl_mux_ops_s *mux = fjl_mux_of(h);
  return mux ? mux->body_info(h, out) : http1_body_info(h, out);
}

intptr_t fjl_body_uuid(http_s *h) {
  const fjl_mux_ops_s *mux = fjl_mux_of(h);
  return mux ? mux->handle(h) : http1_body_uuid(h);
}

void fjl_body_resume(intptr_t uuid) {
  const fjl_mux_ops_s *mux = fjl_mux_by_handle(uuid);
  if (mux) {
    mux->body_resume(uuid);
    return;
  }
  http1_body_resume(uuid);
  fjl_wake();
}

int fjl_body_reject(http_s *h, int status) {
  if (!h || HTTP_INVALID_HANDLE(h))
    return -1;
  http_set_header(h, HTTP_HEADER_CONNECTION, fiobj_dup(HTTP_HVALUE_CLOSE));
  return http_send_error(h, (size_t)status);
}

void *fjl_body_server(http_s *h, void (*on_request)(http_s *)) {
  http_settings_s *st = http_settings(h);
  return (st && st->on_request == on_request) ? st->udata : NULL;
}

size_t fjl_sizeof_body_plan(void) { return sizeof(http1_body_plan_s); }
size_t fjl_sizeof_body_info(void) { return sizeof(http1_body_info_s); }
