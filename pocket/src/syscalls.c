// Minimal newlib system layer for the Pocket: heap, UART output, a clock and an
// entropy source. There is no filesystem; file calls fail with ENOSYS.
#include <errno.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/stat.h>
#include <sys/time.h>

#define CSR(offset) (*(volatile uint32_t*)(0xF0000000u + (offset)))
#define CPU_HZ 57120000u

extern char _end[];        // end of .bss (linker script)
extern char __heap_limit[]; // framebuffer base: the heap must stay below it

void* __dso_handle = 0;
void _init(void) {}
void _fini(void) {}

void* _sbrk(ptrdiff_t increment) {
    static char* brk = _end;
    if (increment < 0 || brk + increment > __heap_limit) { errno = ENOMEM; return (void*)-1; }
    char* previous = brk;
    brk += increment;
    return previous;
}

static uint64_t uptime_cycles(void) {
    CSR(0x5020) = 1;
    uint64_t hi = CSR(0x5024);
    return (hi << 32) | CSR(0x5028);
}

int _write(int fd, const char* buffer, int length) {
    (void)fd;
    for (int i = 0; i < length; ++i) {
        if (CSR(0x5804)) break; // UART TX full: drop rather than block
        CSR(0x5800) = (unsigned char)buffer[i];
    }
    return length;
}
int _read(int fd, char* buffer, int length) { (void)fd; (void)buffer; (void)length; return 0; }
int _open(const char* path, int flags, int mode) { (void)path; (void)flags; (void)mode; errno = ENOSYS; return -1; }
int _close(int fd) { (void)fd; return -1; }
int _lseek(int fd, int offset, int whence) { (void)fd; (void)offset; (void)whence; return 0; }
int _fstat(int fd, struct stat* st) { (void)fd; st->st_mode = S_IFCHR; return 0; }
int _stat(const char* path, struct stat* st) { (void)path; (void)st; errno = ENOSYS; return -1; }
int _isatty(int fd) { (void)fd; return 1; }
int _unlink(const char* path) { (void)path; errno = ENOSYS; return -1; }
int _link(const char* a, const char* b) { (void)a; (void)b; errno = ENOSYS; return -1; }
int _rename(const char* a, const char* b) { (void)a; (void)b; errno = ENOSYS; return -1; }
int _mkdir(const char* path, int mode) { (void)path; (void)mode; errno = ENOSYS; return -1; }
int _getpid(void) { return 1; }
int _kill(int pid, int sig) { (void)pid; (void)sig; errno = EINVAL; return -1; }
void _exit(int status) { (void)status; for (;;) {} }

int _gettimeofday(struct timeval* tv, void* tz) {
    (void)tz;
    const uint64_t t = uptime_cycles();
    tv->tv_sec = (time_t)(t / CPU_HZ);
    tv->tv_usec = (suseconds_t)((t % CPU_HZ) / (CPU_HZ / 1000000u));
    return 0;
}

// Used by std::random_device. Not cryptographic: mixes the cycle counter
// (which depends on how long the user took to reach this point) with the chip ID.
static uint32_t mix(uint32_t x) {
    x ^= x >> 16; x *= 0x7feb352dU; x ^= x >> 15; x *= 0x846ca68bU; x ^= x >> 16;
    return x;
}
int getentropy(void* buffer, size_t length) {
    static uint32_t counter;
    unsigned char* out = buffer;
    for (size_t i = 0; i < length; ++i) {
        const uint64_t t = uptime_cycles();
        out[i] = (unsigned char)mix((uint32_t)t ^ (uint32_t)(t >> 32) ^ CSR(0x1000) ^ CSR(0x1004) ^ ++counter);
    }
    return 0;
}
int _getentropy(void* buffer, size_t length) { return getentropy(buffer, length); }
