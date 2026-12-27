// Replacements for internal BoringSSL functions.
#ifndef CSPAKE2_SHIM_H
#define CSPAKE2_SHIM_H

#include <CommonCrypto/CommonDigest.h>
#include <assert.h>
#include <stdlib.h>
#include <string.h>

#include "include/CSpake2.h"

#if !defined(__LP64__) || !defined(__SIZEOF_INT128__)
#error "CSpake2 supports 64-bit targets only"
#endif

#define OPENSSL_64_BIT
#define OPENSSL_ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))
#define OPENSSL_memcpy memcpy
#define OPENSSL_memmove memmove
#define OPENSSL_memset memset
#define OPENSSL_zalloc(n) calloc(1, (n))
#define OPENSSL_free free

#define RAND_bytes(buf, len) arc4random_buf((buf), (len))

#define SHA512_DIGEST_LENGTH CC_SHA512_DIGEST_LENGTH
#define SHA512_CTX CC_SHA512_CTX
#define SHA512_Init CC_SHA512_Init
#define SHA512_Update(ctx, data, len) CC_SHA512_Update((ctx), (data), (CC_LONG)(len))
#define SHA512_Final CC_SHA512_Final
#define SHA512(data, len, out) CC_SHA512((data), (CC_LONG)(len), (out))

#define declassify_assert(expr) assert(expr)

typedef uint64_t crypto_word_t;
typedef uint64_t BN_ULONG;
#define TOBN(hi, lo) ((BN_ULONG)(hi) << 32 | (BN_ULONG)(lo))

// Prevents the change of masks into branches.
static inline crypto_word_t value_barrier_w(crypto_word_t a) {
  __asm__("" : "+r"(a) : /* no inputs */);
  return a;
}
static inline crypto_word_t constant_time_msb_w(crypto_word_t a) {
  return 0u - (a >> (sizeof(a) * 8 - 1));
}
static inline crypto_word_t constant_time_is_zero_w(crypto_word_t a) {
  return constant_time_msb_w(~a & (a - 1));
}
static inline crypto_word_t constant_time_eq_w(crypto_word_t a, crypto_word_t b) {
  return constant_time_is_zero_w(a ^ b);
}
static inline void constant_time_conditional_memxor(void *dst, const void *src,
                                                    size_t n, crypto_word_t mask) {
  uint8_t m = (uint8_t)value_barrier_w(mask);
  uint8_t *out = (uint8_t *)dst;
  const uint8_t *in = (const uint8_t *)src;
  for (size_t i = 0; i < n; i++) {
    out[i] ^= m & in[i];
  }
}
static inline int CRYPTO_memcmp(const void *a, const void *b, size_t len) {
  const uint8_t *x = (const uint8_t *)a, *y = (const uint8_t *)b;
  uint8_t r = 0;
  for (size_t i = 0; i < len; i++) {
    r |= x[i] ^ y[i];
  }
  return r;
}
static inline void bn_select_words(BN_ULONG *r, BN_ULONG mask, const BN_ULONG *a,
                                   const BN_ULONG *b, size_t num) {
  mask = value_barrier_w(mask);
  for (size_t i = 0; i < num; i++) {
    r[i] = (mask & a[i]) | (~mask & b[i]);
  }
}
static inline BN_ULONG bn_add_words(BN_ULONG *r, const BN_ULONG *a,
                                    const BN_ULONG *b, size_t num) {
  unsigned __int128 acc = 0;
  for (size_t i = 0; i < num; i++) {
    acc += (unsigned __int128)a[i] + b[i];
    r[i] = (BN_ULONG)acc;
    acc >>= 64;
  }
  return (BN_ULONG)acc;
}

#endif
