// SPDX-License-Identifier: MPL-2.0
#pragma once
#include <stdint.h>
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif
// All buffers are borrowed for this call only. The return value is a count
// of consecutive UTF-8 strings (including empty ones), or a negative error.
enum { FloeQRLimit = -1, FloeQRUnavailable = -2, FloeQRItems = 64, FloeQRBytes = 8192 };
int floeReadQR(const uint8_t *pixels, size_t length, int width, int height,
               uint8_t *output, size_t capacity, uint16_t *sizes, size_t slots);
#ifdef __cplusplus
}
#endif
