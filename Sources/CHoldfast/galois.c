#include "galois.h"

#ifdef __aarch64__
#include <arm_neon.h>
#endif

uint8_t hf_gf_mul(uint8_t a, uint8_t b) {
    uint8_t product = 0;
    for (; b; b >>= 1) {
        if (b & 1) product ^= a;
        a = (uint8_t)((a << 1) ^ ((a & 0x80) ? 0x1D : 0));
    }
    return product;
}

uint8_t hf_gf_inv(uint8_t a) {
    uint8_t result = 1;
    for (int i = 0; i < 254; i++) result = hf_gf_mul(result, a); // a^254 == a^-1
    return result;
}

void hf_gf_muladd(uint8_t *dst, const uint8_t *src, uint8_t coefficient, size_t length) {
    // Products of the coefficient with each low and high nibble; built per call, so no shared state.
    uint8_t low[16], high[16];
    for (int i = 0; i < 16; i++) {
        low[i] = hf_gf_mul(coefficient, (uint8_t)i);
        high[i] = hf_gf_mul(coefficient, (uint8_t)(i << 4));
    }
    size_t i = 0;
#ifdef __aarch64__
    const uint8x16_t lowTable = vld1q_u8(low), highTable = vld1q_u8(high), mask = vdupq_n_u8(0x0F);
    for (; length - i >= 16; i += 16) {
        uint8x16_t s = vld1q_u8(src + i);
        uint8x16_t product = veorq_u8(vqtbl1q_u8(lowTable, vandq_u8(s, mask)),
                                      vqtbl1q_u8(highTable, vshrq_n_u8(s, 4)));
        vst1q_u8(dst + i, veorq_u8(vld1q_u8(dst + i), product));
    }
    for (; i < length; i++) dst[i] ^= low[src[i] & 0x0F] ^ high[src[i] >> 4];
#else
    uint8_t table[256];
    for (int x = 0; x < 256; x++) table[x] = low[x & 0x0F] ^ high[x >> 4];
    for (; i < length; i++) dst[i] ^= table[src[i]];
#endif
}
