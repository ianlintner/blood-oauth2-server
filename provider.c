/* Checked adapter over OpenSSL 3 libcrypto: secure random bytes and SHA-256.
 * Each function returns 1 on success and 0 on any refusal or failure.
 * No pointer is retained after return and nothing is logged. */
#include <stddef.h>
#include <stdint.h>

#include <openssl/evp.h>
#include <openssl/opensslv.h>
#include <openssl/rand.h>

#if OPENSSL_VERSION_MAJOR != 3
#error "OpenSSL 3 headers are required"
#endif

#define TRIAL_OUTPUT_BYTES 32

int32_t trial_random(uint8_t *out, size_t out_len)
{
    if (out == NULL || out_len != TRIAL_OUTPUT_BYTES) {
        return 0;
    }
    return RAND_priv_bytes(out, TRIAL_OUTPUT_BYTES) == 1 ? 1 : 0;
}

int32_t trial_sha256(const uint8_t *data, size_t data_len, uint8_t *out, size_t out_len)
{
    unsigned int written = 0;

    if (out == NULL || out_len != TRIAL_OUTPUT_BYTES) {
        return 0;
    }
    if (data == NULL && data_len != 0) {
        return 0;
    }
    if (EVP_Digest(data, data_len, out, &written, EVP_sha256(), NULL) != 1) {
        return 0;
    }
    return written == TRIAL_OUTPUT_BYTES ? 1 : 0;
}
