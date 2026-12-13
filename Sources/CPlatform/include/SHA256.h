#ifndef PLATFORM_SHA256_H
#define PLATFORM_SHA256_H

#include <stddef.h>
#include <stdint.h>

struct platform_sha256 {
  uint32_t state[8];
  uint64_t bytes;
  uint8_t block[64];
};

void platform_sha256_init(struct platform_sha256 *context);
void platform_sha256_update(struct platform_sha256 *context, const void *data, size_t count);
// Writes 32 big-endian digest bytes and consumes the context.
void platform_sha256_final(struct platform_sha256 *context, uint8_t digest[32]);

#endif
