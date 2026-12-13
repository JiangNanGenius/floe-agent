/* SPDX-License-Identifier: MPL-2.0 */
/* Both Floe transports return one encoded picture per nonempty output.
 * Preserve that boundary when flattening H.264/HEVC to an Annex-B file. */
#ifndef FLOE_CODEC_ANNEXB_H
#define FLOE_CODEC_ANNEXB_H

#include "floe_linux_video.h"
#include <errno.h>
#include <stdio.h>
#include <stdint.h>

typedef struct {
    size_t start, end;
    int aud, slice, first_slice;
} floe_nal;

static inline size_t start_code(const uint8_t *p, size_t n, size_t pos) {
    for (size_t i = pos + 2; i < n; ++i) {
        if (p[i] == 1 && !p[i - 1] && !p[i - 2])
            return i - 2 - (i >= pos + 3 && !p[i - 3]);
    }
    return n;
}

/* Returns 1 for a NAL, 0 at end, -1 for malformed or unsupported framing.
 * H.264 first_mb_in_slice is ue(v); zero starts with a one bit.
 * HEVC first_slice_segment_in_pic_flag is the first RBSP bit. Use this
 * only to reject ambiguous multi-picture input, never to guess boundaries. */
static inline int next_nal(const uint8_t *p, size_t n, size_t *pos, uint32_t codec,
                           floe_nal *nal) {
    if (*pos >= n) return 0;
    size_t start = start_code(p, n, *pos);
    if (start == n) return -1;
    for (size_t i = *pos; i < start; i++) if (p[i]) return -1;
    size_t header = start + (p[start + 2] == 1 ? 3 : 4);
    size_t end = start_code(p, n, header);
    int hevc = codec == FLV_HEVC;
    size_t rbsp = header + (hevc ? 2 : 1);
    if (rbsp >= end || (p[header] & 0x80) || (hevc && !(p[header + 1] & 7)))
        return -1;
    unsigned type = hevc ? (p[header] >> 1) & 63 : p[header] & 31;
    nal->start = start;
    nal->end = end;
    nal->aud = type == (hevc ? 35 : 9);
    nal->slice = hevc ? type <= 31 : type == 1 || type == 2 || type == 5;
    nal->first_slice = nal->slice && (p[rbsp] & 0x80);
    *pos = end;
    return 1;
}

static inline int write_coded_picture(FILE *out, const uint8_t *data, size_t bytes,
                                      uint32_t codec, uint64_t *total) {
    if (codec == FLV_H264 || codec == FLV_HEVC) {
        /* All slice types allowed, then rbsp_stop_one_bit. */
        static const uint8_t avc_aud[] = {0, 0, 0, 1, 9, 0xf0};
        static const uint8_t hevc_aud[] = {0, 0, 0, 1, 0x46, 1, 0x50};
        const uint8_t *aud = codec == FLV_H264 ? avc_aud : hevc_aud;
        size_t aud_bytes = codec == FLV_H264 ? sizeof(avc_aud) : sizeof(hevc_aud);
        floe_nal nal;
        size_t pos = 0, marker_start = 0, marker_end = 0;
        int rc, have_slice = 0;
        while ((rc = next_nal(data, bytes, &pos, codec, &nal)) > 0) {
            if (nal.aud) {
                if (have_slice || marker_end) { rc = -1; break; }
                marker_start = nal.start;
                marker_end = nal.end;
                aud = data + marker_start;
                aud_bytes = marker_end - marker_start;
            }
            if (have_slice && nal.first_slice) { rc = -1; break; }
            have_slice |= nal.slice;
        }
        if (rc < 0 || !have_slice) {
            fprintf(stderr, "floe-codec: expected one Annex-B picture per encoder packet\n");
            errno = EINVAL;
            return -1;
        }
        /* An encoder can inject parameter sets before an existing AUD. Move
         * the delimiter ahead of those sets without writing a second AUD. */
        if (fwrite(aud, 1, aud_bytes, out) != aud_bytes ||
            fwrite(data, 1, marker_start, out) != marker_start) return -1;
        *total += aud_bytes + marker_start;
        data += marker_end;
        bytes -= marker_end;
    }
    if (fwrite(data, 1, bytes, out) != bytes) return -1;
    *total += bytes;
    return 0;
}
#endif
