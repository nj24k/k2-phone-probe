#define _POSIX_C_SOURCE 200809L
#include "../Probe/ProbeCore.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

static const uint64_t MiB = 1024 * 1024;
int main(void) {
    char name[] = "/tmp/k2-probe-test-XXXXXX";
    int fd = mkstemp(name);
    assert(fd >= 0);
    assert(write(fd, "abc", 3) == 3);
    assert(close(fd) == 0);
    ProbeResult r = probeReadPath(name, 2, 2);
    assert(r.status == 0 && r.bytesRead == 2 && r.elapsedSeconds > 0);
    r = probeReadPath(name, 10, 2);
    assert(r.status == 0 && r.bytesRead == 3);
    assert(probeReadPath(name, 0, 2).status == 3);
    assert(probeReadPath(name, 2, 0).status == 3);
    assert(probeReadPath("/tmp", 2, 2).status == 3);
    assert(unlink(name) == 0);
    assert(probeReadPath(name, 2, 2).status == 4);
    char big[] = "/tmp/k2-probe-large-XXXXXX";
    fd = mkstemp(big);
    assert(fd >= 0);
    assert(ftruncate(fd, 270 * MiB) == 0 && close(fd) == 0);
    r = probeReadPath(big, 270 * MiB, 5);
    assert(r.status == 0 && r.bytesRead == 256 * MiB);
    assert(unlink(big) == 0);
    puts("ProbeCore: byte cap, EOF, argument guard, directory rejection, and missing file verified.");
}
