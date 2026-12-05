#ifndef PORTHOLE_BLIT_H
#define PORTHOLE_BLIT_H
#include <stddef.h>
#include <stdint.h>

// Write one decoded patch into a BGRA destination buffer at (x,y), clipped to
// the destination bounds. Pixel layouts are BGRA (4 bytes, alpha already
// normalized by the backend) and RGB (3 bytes, expanded to opaque BGRA).
// srcLen guards against a short source (stops the copy at the last full row).
void op_blit_patch(uint8_t *dst, size_t dstStride, int dstW, int dstH,
                   int x, int y,
                   const uint8_t *src, size_t srcStride, size_t srcLen,
                   int w, int h, int srcBpp);

#endif
