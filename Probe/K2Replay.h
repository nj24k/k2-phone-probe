#ifndef K2_REPLAY_H
#define K2_REPLAY_H
#include <stdint.h>
typedef struct {
    int status; /* 0 compared, 1 I/O, 2 memory guard, 3 bad fixture, 4 time guard */
    unsigned experts, hidden, width;
    double relativeL2, cosine, seconds;
    double weightReadSeconds, matvecSeconds;
    uint64_t bytes, peakFootprint, minHeadroom;
} ReplayResult;
ReplayResult k2Replay(const char *path);
ReplayResult k2ReplayVector(const char *path);
#endif
