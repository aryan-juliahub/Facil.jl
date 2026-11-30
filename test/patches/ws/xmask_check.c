/* Unmasking at every buffer alignment: websocket_xmask against a byte-by-byte
 * reference, and client frames parsed by websocket_consume at each offset. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "websocket_parser.h"

static const uint8_t *want;
static uint64_t want_len;
static int got, bad;
static void websocket_on_unwrapped(void *u, void *msg, uint64_t len, char first,
                                   char last, char text, unsigned char rsv) {
  (void)u, (void)first, (void)last, (void)text, (void)rsv;
  got++;
  if (len != want_len || memcmp(msg, want, len))
    bad++;
}
static void websocket_on_protocol_ping(void *u, void *m, uint64_t l) { (void)u, (void)m, (void)l; }
static void websocket_on_protocol_pong(void *u, void *m, uint64_t l) { (void)u, (void)m, (void)l; }
static void websocket_on_protocol_close(void *u, void *m, uint64_t l) { (void)u, (void)m, (void)l; }
static void websocket_on_protocol_error(void *u) { (void)u; bad++; }

static void ref_mask(uint8_t *p, uint64_t len, const uint8_t m[4]) {
  for (uint64_t i = 0; i < len; ++i)
    p[i] ^= m[i & 3];
}

int main(void) {
  const uint64_t lens[] = {0, 1, 3, 15, 16, 17, 63, 64, 65, 79, 125, 126, 300, 4097, 65535, 65536, 262144 + 5};
  const size_t cap = 262144 + 64;
  uint8_t *src = malloc(cap), *a = malloc(cap + 32), *b = malloc(cap + 32), *frame = malloc(cap + 64);
  for (size_t i = 0; i < cap; ++i)
    src[i] = (uint8_t)(i * 31 + (i >> 9));
  int fails = 0, cases = 0;
  for (int o = 0; o < 16; ++o)
    for (size_t k = 0; k < sizeof(lens) / sizeof(lens[0]); ++k) {
      const uint64_t len = lens[k];
      const uint32_t mask = 0xA1B2C3D4u + (uint32_t)(o * 77 + k);
      uint8_t mb[4];
      memcpy(mb, &mask, 4);
      memcpy(a + o, src, len);
      memcpy(b + o, src, len);
      websocket_xmask(a + o, len, mask);
      ref_mask(b + o, len, mb);
      cases++;
      if (memcmp(a + o, b + o, len)) {
        fprintf(stderr, "xmask offset %d len %llu differs\n", o, (unsigned long long)len);
        fails++;
      }
      /* the same payload as a masked client frame starting at offset o */
      uint8_t *f = frame + o;
      size_t h = 0;
      f[h++] = 0x82;
      if (len < 126) {
        f[h++] = (uint8_t)(0x80 | len);
      } else if (len < 65536) {
        f[h++] = 0x80 | 126;
        f[h++] = (uint8_t)(len >> 8);
        f[h++] = (uint8_t)len;
      } else {
        f[h++] = 0x80 | 127;
        for (int i = 7; i >= 0; --i)
          f[h++] = (uint8_t)(len >> (8 * i));
      }
      memcpy(f + h, mb, 4);
      h += 4;
      memcpy(f + h, src, len);
      ref_mask(f + h, len, mb);
      want = src, want_len = len, got = 0, bad = 0;
      const uint64_t rest = websocket_consume(f, h + len, NULL, 1);
      cases++;
      if (rest || got != 1 || bad) {
        fprintf(stderr, "frame offset %d len %llu: rest %llu, got %d, bad %d\n", o,
                (unsigned long long)len, (unsigned long long)rest, got, bad);
        fails++;
      }
    }
  printf("%d cases, %d failed\n", cases, fails);
  return fails != 0;
}
