# CSpake2

SPAKE2 over edwards25519, exactly as ADB's Wireless Debugging pairing uses it.
Apple ships no public API for this variant.

Extracted from [BoringSSL](https://github.com/google/boringssl) tag `0.20240913.0`:

| File | Origin | Changes |
|---|---|---|
| `spake25519.c` | `crypto/curve25519/spake25519.c` | includes, name copying, zero on free |
| `curve25519.c` | `crypto/curve25519/curve25519.c` | only the point and scalar operations SPAKE2 calls |
| `internal.h` | `crypto/curve25519/internal.h` | assembly declarations removed |
| `curve25519_tables.h` | same name | none |
| `fiat_curve25519_64.h` | `third_party/fiat/curve25519_64.h` | none |
| `shim.h`, `include/CSpake2.h` | ours | replace BoringSSL internals with CommonCrypto and libc |

Licences: `LICENSE.boringssl`, `LICENSE.fiat`.
