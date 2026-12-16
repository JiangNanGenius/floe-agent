/* SPDX-License-Identifier: MPL-2.0 */
#include "../acceleration/video/floe_codec_nv12.h"
#include <assert.h>

int main(void) {
    FILE *out = tmpfile();
    assert(out);
    uint8_t pixels[320 * 240 * 3 / 2] = {0};
    uint64_t frames = 0, bytes = 0;
    for (int i = 0; i < 3; ++i)
        assert(floe_write_nv12_capture(out, pixels, sizeof pixels, sizeof pixels,
                                      320, 240, 320, &frames, &bytes) == 1);
    assert(!floe_write_nv12_capture(out, pixels, sizeof pixels, 0, 320, 240, 320, &frames, &bytes));
    assert(floe_write_nv12_capture(out, pixels, sizeof pixels, sizeof pixels - 1,
                                   320, 240, 320, &frames, &bytes) < 0);
    assert(floe_write_nv12_capture(out, pixels, sizeof pixels, sizeof pixels + 1,
                                   320, 240, 320, &frames, &bytes) < 0);
    assert(frames == 3 && bytes == 345600 && ftell(out) == 345600);
    const uint8_t padded[] = {1,2,0,0,3,4,0,0,5,6,0,0};
    assert(floe_write_nv12_capture(out, padded, 12, 10, 2, 2, 4, &frames, &bytes) == 1);
    assert(frames == 4 && bytes == 345606);
    assert(!fseek(out, 345600, SEEK_SET));
    for (int i = 1; i <= 6; ++i) assert(fgetc(out) == i);
    assert(!fclose(out));
    puts("NV12 capture accounting passed");
}
