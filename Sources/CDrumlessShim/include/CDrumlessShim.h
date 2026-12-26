// Minimal lock-free helpers for real-time audio threads (acquire/release ordered 64-bit atomics).
#ifndef CDRUMLESSSHIM_H
#define CDRUMLESSSHIM_H
#include <stdint.h>

static inline int64_t dl_atomic_load(const int64_t *p) { return __atomic_load_n(p, __ATOMIC_ACQUIRE); }
static inline void dl_atomic_store(int64_t *p, int64_t v) { __atomic_store_n(p, v, __ATOMIC_RELEASE); }
static inline int64_t dl_atomic_add(int64_t *p, int64_t v) { return __atomic_add_fetch(p, v, __ATOMIC_ACQ_REL); }
static inline int64_t dl_atomic_exchange(int64_t *p, int64_t v) { return __atomic_exchange_n(p, v, __ATOMIC_ACQ_REL); }

#endif
