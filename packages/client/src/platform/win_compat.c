#ifdef _WIN32
#include <windows.h>

int statfs(const char *path, void *out) {
    (void)path;
    (void)out;
    return -1;
}

int gettid(void) {
    return (int)GetCurrentThreadId();
}

int poll(void *fds, unsigned long count, int timeout_ms) {
    (void)fds;
    (void)count;
    (void)timeout_ms;
    return -1;
}

int ioctl(int fd, unsigned long req, void *arg) {
    (void)fd;
    (void)req;
    (void)arg;
    return -1;
}
#endif
