/* SPDX-License-Identifier: MPL-2.0 */
#ifndef FLOE_CODEC_NV12_H
#define FLOE_CODEC_NV12_H
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* A zero-byte drain buffer is not a frame. Copy out of the device mapping
 * before writing to 9p, excluding any negotiated row padding. */
static inline int floe_write_nv12_capture(FILE *output, const uint8_t *data,
                                         size_t capacity, size_t used,
                                         uint32_t width, uint32_t height, uint32_t pitch,
                                         uint64_t *frames, uint64_t *bytes) {
    if (!used) return 0;
    if (!data || !width || !height || ((width | height) & 1u) || pitch < width ||
        (uint64_t)pitch * height > UINT32_MAX / 3u * 2u || used > capacity) return -1;
    uint32_t rows = height + height / 2;
    size_t size = (size_t)width * rows;
    if (used < (size_t)pitch * (rows - 1) + width || used > (size_t)pitch * rows ||
        *bytes > UINT64_MAX - size || *frames == UINT64_MAX) return -1;
    uint8_t *copy = malloc(size);
    if (!copy) return -1;
    if (pitch == width) memcpy(copy, data, size);
    else for (uint32_t i = 0; i < rows; ++i)
        memcpy(copy + (size_t)i * width, data + (size_t)i * pitch, width);
    size_t written = fwrite(copy, 1, size, output);
    free(copy);
    if (written != size) return -1;
    *bytes += size;
    ++*frames;
    return 1;
}
#endif
