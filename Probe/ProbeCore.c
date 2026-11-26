#define _POSIX_C_SOURCE 200809L
#include "ProbeCore.h"
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#if defined(__APPLE__)
#include <TargetConditionals.h>
#if TARGET_OS_IOS
#include <mach/mach.h>
#include <mach/task_info.h>
#include <os/proc.h>
#define PROBE_IOS 1
#endif
#endif

static const uint64_t MiB = 1024 * 1024;

ProbeMemory probeMemory(void) {
    ProbeMemory m = {0};
#ifdef PROBE_IOS
    task_vm_info_data_t info = {0};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS)
        m.footprintBytes = info.phys_footprint;
#if !TARGET_OS_SIMULATOR
    m.headroomBytes = os_proc_available_memory();
#endif
#endif
    return m;
}

static double now(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t) != 0) return -1;
    return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}

static void record(ProbeResult *r, ProbeMemory m) {
    if (m.footprintBytes > r->peakSampledFootprint)
        r->peakSampledFootprint = m.footprintBytes;
    if (m.headroomBytes < r->lowestSampledHeadroom)
        r->lowestSampledHeadroom = m.headroomBytes;
}

ProbeResult probeReadPath(const char *path, uint64_t cap, double seconds) {
    ProbeResult r = {0};
    if (!path || !path[0] || cap == 0 || !isfinite(seconds) || seconds <= 0) {
        r.status = 3;
        return r;
    }
    if (cap > 256 * MiB) cap = 256 * MiB;
    if (seconds > 5) seconds = 5;
    int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd == -1) { r.status = 4; return r; }
    struct stat st;
    if (fstat(fd, &st) != 0) { close(fd); r.status = 4; return r; }
    if (!S_ISREG(st.st_mode) || st.st_size <= 0) { close(fd); r.status = 3; return r; }
    uint64_t target = cap < (uint64_t)st.st_size ? cap : (uint64_t)st.st_size;
    ProbeMemory m = probeMemory();
    r.beforeFootprint = r.peakSampledFootprint = m.footprintBytes;
    r.beforeHeadroom = r.lowestSampledHeadroom = m.headroomBytes;
#ifdef PROBE_IOS
#if !TARGET_OS_SIMULATOR
    if (m.headroomBytes < 512 * MiB) {
        r.afterFootprint = m.footprintBytes;
        close(fd); r.status = 2; return r;
    }
#endif
#endif
    size_t chunk = (size_t)(target < MiB ? target : MiB);
    unsigned char *buffer = malloc(chunk);
    if (!buffer) { close(fd); r.status = 4; return r; }
    double start = now(), t = start;
    if (start < 0) r.status = 4;
    unsigned reads = 0;
    while (r.status == 0 && r.bytesRead < target) {
        t = now();
        if (t < 0) { r.status = 4; break; }
        if (t - start >= seconds) { r.status = 1; break; }
        uint64_t remaining = target - r.bytesRead;
        size_t request = remaining < chunk ? (size_t)remaining : chunk;
        ssize_t n = pread(fd, buffer, request, (off_t)r.bytesRead);
        if (n < 0) {
            if (errno == EINTR) continue;
            r.status = 4; break;
        }
        if (n == 0) break;
        r.bytesRead += (uint64_t)n;
        if (++reads % 8 == 0 || r.bytesRead == target) {
            m = probeMemory();
            record(&r, m);
#ifdef PROBE_IOS
#if !TARGET_OS_SIMULATOR
            if (m.headroomBytes < 512 * MiB) r.status = 2;
#endif
#endif
        }
    }
    t = now();
    if (start >= 0 && t >= start) r.elapsedSeconds = t - start;
    free(buffer);
    close(fd);
    m = probeMemory();
    record(&r, m);
    r.afterFootprint = m.footprintBytes;
    return r;
}
