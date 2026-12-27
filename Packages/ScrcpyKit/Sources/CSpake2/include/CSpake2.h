#ifndef CSPAKE2_H
#define CSPAKE2_H

#include <stddef.h>
#include <stdint.h>

// Prevents a conflict with other copies of BoringSSL.
#define SPAKE2_CTX_new cspake2_ctx_new
#define SPAKE2_CTX_free cspake2_ctx_free
#define SPAKE2_generate_msg cspake2_generate_msg
#define SPAKE2_process_msg cspake2_process_msg

#define SPAKE2_MAX_MSG_SIZE 32
#define SPAKE2_MAX_KEY_SIZE 64

enum spake2_role_t {
  spake2_role_alice,
  spake2_role_bob,
};

typedef struct spake2_ctx_st SPAKE2_CTX;

SPAKE2_CTX *cspake2_ctx_new(enum spake2_role_t my_role,
                            const uint8_t *my_name, size_t my_name_len,
                            const uint8_t *their_name, size_t their_name_len);
void cspake2_ctx_free(SPAKE2_CTX *ctx);

// These return 1 for success and 0 for an error. Call each one time for each context, generate
// first.
int cspake2_generate_msg(SPAKE2_CTX *ctx, uint8_t *out, size_t *out_len,
                         size_t max_out_len, const uint8_t *password,
                         size_t password_len);
int cspake2_process_msg(SPAKE2_CTX *ctx, uint8_t *out_key, size_t *out_key_len,
                        size_t max_out_key_len, const uint8_t *their_msg,
                        size_t their_msg_len);

#endif
