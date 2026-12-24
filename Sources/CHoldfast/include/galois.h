#ifndef HF_GALOIS_H
#define HF_GALOIS_H

#include <stddef.h>
#include <stdint.h>

// GF(2^8) with the polynomial x^8 + x^4 + x^3 + x^2 + 1 (0x11D).
uint8_t hf_gf_mul(uint8_t a, uint8_t b);
// Undefined for 0, which has no inverse (returns 0).
uint8_t hf_gf_inv(uint8_t a);
// dst ^= coefficient * src
void hf_gf_muladd(uint8_t *dst, const uint8_t *src, uint8_t coefficient, size_t length);

#endif
