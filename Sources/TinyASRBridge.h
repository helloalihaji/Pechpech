#ifndef PERSIANFLOW_TINYASR_BRIDGE_H
#define PERSIANFLOW_TINYASR_BRIDGE_H

#include <dispatch/dispatch.h>
#include <sys/sysctl.h>
#include "tinyasr.h"

static inline void persianflow_gcd_parallel_for(void *user, size_t n, tinyasr_task task, void *ctx) {
    (void)user;
    dispatch_apply_f(n, DISPATCH_APPLY_AUTO, ctx, task);
}

static inline uint32_t persianflow_perf_core_count(void) {
    uint32_t cores = 0;
    size_t size = sizeof(cores);
    if (sysctlbyname("hw.perflevel0.physicalcpu", &cores, &size, NULL, 0) == 0 && cores > 0) {
        return cores;
    }
    return 4;
}

static inline uint32_t persianflow_tinyasr_configure_threads(tinyasr_models *m) {
    if (!m) {
        return 1;
    }
    uint32_t cores = persianflow_perf_core_count();
    if (cores > 1) {
        tinyasr_set_parallel_for(m, persianflow_gcd_parallel_for, NULL, cores);
    }
    return cores;
}

#endif
