// The converter's functions in a build without FFmpeg (Tools/build-ffmpeg.sh not run): nothing is converted, every
// file goes to the TV as it is. Package.swift compiles this or conv.c (luch-linux's luchd/src/conv.c, the same file).
// SPDX-License-Identifier: GPL-3.0-or-later
#include "conv.h"
#include <stdio.h>

static int none(char *err, size_t en) {
    snprintf(err, en, "this build converts nothing (no FFmpeg)");
    return -1;
}

int luch_conv_probe(const char *path, LuchProbe *out, char *err, size_t en) { return none(err, en); }
int luch_conv_keys(const char *path, double *out, int max, char *err, size_t en) { return none(err, en); }
LuchConv *luch_conv_open(const char *path, const LuchConvCfg *cfg, char *err, size_t en) {
    none(err, en);
    return NULL;
}
int luch_conv_init(LuchConv *c, const uint8_t **data, size_t *len) {
    *data = NULL;
    *len = 0;
    return 0;
}
int luch_conv_seek(LuchConv *c, double start, char *err, size_t en) { return none(err, en); }
int luch_conv_piece(LuchConv *c, double end, const uint8_t **data, size_t *len, char *err, size_t en) {
    return none(err, en);
}
void luch_conv_close(LuchConv *c) {}
void luch_conv_threads(int n) {}
int luch_conv_has_encoder(const char *name) { return 0; }
void luch_conv_missing(char *out, size_t n) { if (n) snprintf(out, n, "FFmpeg"); }
int luch_conv_encoder_opens(const char *name, const char *device, int bits) { return 0; }
void luch_conv_tonemap_px(int trc, double peak_nits, uint16_t px[3]) {}
void luch_conv_set_reader(const LuchReader *r) {}
int luch_conv_vtt(const char *path, const int *index, int n, const volatile int *stop, char **out, size_t *len,
                  char *err, size_t en) {
    for (int k = 0; k < n; k++) {
        out[k] = NULL;
        len[k] = 0;
    }
    return none(err, en);
}
void luch_conv_free(void *p) {}
void luch_conv_blend_test(int fmt, int trc, int out[4]) { out[0] = out[1] = out[2] = out[3] = 0; }
size_t luch_conv_struct_size(int which) { return which ? sizeof(LuchConvCfg) : sizeof(LuchProbe); }
