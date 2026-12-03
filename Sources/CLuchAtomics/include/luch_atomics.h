// Plain C11 atomics on 64-bit counters, for the playout ring (LuchPlayout): Swift's own Atomic needs macOS 15, and
// the audio thread must not take a lock. Each value is a naturally aligned int64_t.
// SPDX-License-Identifier: GPL-3.0-or-later
#ifndef LUCH_ATOMICS_H
#define LUCH_ATOMICS_H
#include <stdint.h>

static inline int64_t luch_atomic_load(const int64_t *p) {
    return __atomic_load_n(p, __ATOMIC_ACQUIRE);
}

static inline void luch_atomic_store(int64_t *p, int64_t v) {
    __atomic_store_n(p, v, __ATOMIC_RELEASE);
}

static inline int64_t luch_atomic_add(int64_t *p, int64_t v) {
    return __atomic_add_fetch(p, v, __ATOMIC_ACQ_REL);
}

static inline int64_t luch_atomic_exchange(int64_t *p, int64_t v) {
    return __atomic_exchange_n(p, v, __ATOMIC_ACQ_REL);
}

#endif
