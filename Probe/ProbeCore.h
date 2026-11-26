#ifndef PROBE_CORE_H
#define PROBE_CORE_H
#include <stdint.h>
#include "K2Replay.h"

typedef struct {
    uint64_t footprintBytes; // 0 means unavailable
    uint64_t headroomBytes; // 0 means no advisory headroom or unavailable
} ProbeMemory;

typedef struct {
    uint64_t bytesRead;
    double elapsedSeconds;
    uint64_t beforeFootprint;
    uint64_t afterFootprint;
    uint64_t peakSampledFootprint;
    uint64_t beforeHeadroom;
    uint64_t lowestSampledHeadroom;
    int status; // 0 complete, 1 time cap, 2 memory guard, 3 invalid file, 4 I/O failure
} ProbeResult;

ProbeMemory probeMemory(void);
// Read one regular file; cap <= 256 MiB, max-1 MiB buffer, best-effort <= 5 s.
ProbeResult probeReadPath(const char *path, uint64_t cap, double seconds);
#endif
