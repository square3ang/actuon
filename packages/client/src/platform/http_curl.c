#include <curl/curl.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#define poll WSAPoll
#else
#include <arpa/inet.h>
#include <poll.h>
#include <pthread.h>
#include <time.h>
#include <unistd.h>
#endif

static CURLcode initialized;
#ifdef _WIN32
static BOOL CALLBACK init(PINIT_ONCE once, PVOID param, PVOID *context) {
    initialized = curl_global_init(CURL_GLOBAL_DEFAULT);
    return TRUE;
}
#else
static void init(void) { initialized = curl_global_init(CURL_GLOBAL_DEFAULT); }
#endif

#ifdef _WIN32
static SRWLOCK idle_lock = SRWLOCK_INIT;
static void lock_idle(void) { AcquireSRWLockExclusive(&idle_lock); }
static void unlock_idle(void) { ReleaseSRWLockExclusive(&idle_lock); }
#else
static pthread_mutex_t idle_lock = PTHREAD_MUTEX_INITIALIZER;
static void lock_idle(void) { pthread_mutex_lock(&idle_lock); }
static void unlock_idle(void) { pthread_mutex_unlock(&idle_lock); }
#endif

// A multi handle keeps its open connections, so the next request to the same host skips the handshakes.
// Address-checked requests have their own: they must never get a connection opened without the check.
enum { MAX_IDLE = 4 };
static CURLM *idle[2][MAX_IDLE];
static int idle_count[2];

static CURLM *take_multi(int checked) {
    lock_idle();
    CURLM *multi = idle_count[checked] ? idle[checked][--idle_count[checked]] : NULL;
    unlock_idle();
    if (multi) return multi;
    multi = curl_multi_init();
    if (multi) curl_multi_setopt(multi, CURLMOPT_MAXCONNECTS, 4L);
    return multi;
}

static void keep_multi(CURLM *multi, int checked) {
    lock_idle();
    int kept = idle_count[checked] < MAX_IDLE;
    if (kept) idle[checked][idle_count[checked]++] = multi;
    unlock_idle();
    if (!kept) curl_multi_cleanup(multi);
}

typedef struct {
    CURL *easy;
    CURLM *multi;
    struct curl_slist *headers;
    int32_t (*private_ip)(uint64_t);
    int blocked, paused, headers_done, finished;
    size_t used;
    unsigned char data[65536];
} Transfer;

void actuon_http_close(uint64_t id) {
    Transfer *t = (Transfer *)(uintptr_t)id;
    if (t->multi) {
        curl_multi_remove_handle(t->multi, t->easy);
        if (t->finished) keep_multi(t->multi, t->private_ip != NULL);
        else curl_multi_cleanup(t->multi);
    }
    curl_easy_cleanup(t->easy);
    curl_slist_free_all(t->headers);
    free(t);
}

// Check the actual destination, including retries after DNS changes.
static curl_socket_t open_public(void *ctx, curlsocktype purpose, struct curl_sockaddr *addr) {
    Transfer *t = ctx;
    if (purpose != CURLSOCKTYPE_IPCXN) return CURL_SOCKET_BAD;
    char ip[INET6_ADDRSTRLEN];
    const void *bytes;
    if (addr->family == AF_INET) bytes = &((struct sockaddr_in *)&addr->addr)->sin_addr;
    else if (addr->family == AF_INET6) bytes = &((struct sockaddr_in6 *)&addr->addr)->sin6_addr;
    else return CURL_SOCKET_BAD;
    if (!inet_ntop(addr->family, bytes, ip, sizeof ip) || t->private_ip((uintptr_t)ip)) {
        t->blocked = 1;
        return CURL_SOCKET_BAD;
    }
    return socket(addr->family, addr->socktype, addr->protocol);
}

static size_t header_line(char *data, size_t size, size_t count, void *ctx) {
    Transfer *t = ctx;
    size_t n = size * count;
    if (n >= 5 && !memcmp(data, "HTTP/", 5)) t->headers_done = 0;
    if (n == 2 && !memcmp(data, "\r\n", 2)) t->headers_done = 1;
    return n;
}

static size_t collect(char *data, size_t size, size_t count, void *ctx) {
    Transfer *t = ctx;
    size_t n = size * count;
    if (n > sizeof t->data - t->used) {
        t->paused = 1;
        return CURL_WRITEFUNC_PAUSE;
    }
    memcpy(t->data + t->used, data, n);
    t->used += n;
    return n;
}

#define SET(key, value) if (curl_easy_setopt(t->easy, CURLOPT_##key, value)) goto fail
uint64_t actuon_http_new(const char *url, int32_t allow, int32_t (*private_ip)(uint64_t)) {
#ifdef _WIN32
    static INIT_ONCE once = INIT_ONCE_STATIC_INIT;
    InitOnceExecuteOnce(&once, init, NULL, NULL);
#else
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, init);
#endif
    if (initialized) return 0;
    Transfer *t = calloc(1, sizeof *t);
    if (!t) return 0;
    t->easy = curl_easy_init();
    if (!t->easy) goto fail;
    SET(NOSIGNAL, 1L);
    SET(PROXY, "");
    SET(DISALLOW_USERNAME_IN_URL, 1L);
    SET(URL, url);
    SET(USERAGENT, "Actuon");
#ifdef __linux__
    static const char *const bundles[] = {
        "/etc/ssl/certs/ca-certificates.crt", "/etc/pki/tls/certs/ca-bundle.crt",
        "/etc/ssl/ca-bundle.pem", "/etc/ssl/cert.pem"
    };
    for (size_t i = 0; i < sizeof bundles / sizeof *bundles; i++) {
        if (access(bundles[i], R_OK) == 0) {
            SET(CAINFO, bundles[i]);
            break;
        }
    }
#endif
    SET(CONNECTTIMEOUT_MS, 10000L);
    SET(WRITEFUNCTION, collect);
    SET(WRITEDATA, t);
    if (!allow) {
        t->private_ip = private_ip;
        SET(OPENSOCKETFUNCTION, open_public);
        SET(OPENSOCKETDATA, t);
    }
    return (uintptr_t)t;
fail:
    actuon_http_close((uintptr_t)t);
    return 0;
}

int32_t actuon_http_header(uint64_t id, const char *line) {
    Transfer *t = (Transfer *)(uintptr_t)id;
    if (strpbrk(line, "\r\n")) return -1;
    struct curl_slist *next = curl_slist_append(t->headers, line);
    if (!next) return -1;
    t->headers = next;
    SET(HTTPHEADER, next);
    return 0;
fail:
    return -1;
}

int32_t actuon_http_start(uint64_t id, const char *method, const char *body, uint64_t len, uint64_t limit) {
    Transfer *t = (Transfer *)(uintptr_t)id;
    SET(PROTOCOLS_STR, "http,https");
    SET(CUSTOMREQUEST, method);
    SET(HEADERFUNCTION, header_line);
    SET(HEADERDATA, t);
    SET(LOW_SPEED_LIMIT, 1L);
    SET(LOW_SPEED_TIME, 60L);
    SET(MAXFILESIZE_LARGE, (curl_off_t)limit);
    if (len || !strcmp(method, "POST")) {
        SET(POSTFIELDSIZE_LARGE, (curl_off_t)len);
        SET(COPYPOSTFIELDS, len ? body : "");
    }
    t->multi = take_multi(t->private_ip != NULL);
    if (!t->multi || curl_multi_add_handle(t->multi, t->easy)) goto fail;
    return 0;
fail:
    return -1;
}

static int32_t result(CURLcode code) {
    switch (code) {
    case CURLE_OK: return 0;
    case CURLE_OPERATION_TIMEDOUT: return -2;
    case CURLE_FILESIZE_EXCEEDED: return -3;
    case CURLE_URL_MALFORMAT: case CURLE_UNSUPPORTED_PROTOCOL: return -4;
    default: return -1;
    }
}

int32_t actuon_http_read(uint64_t id, unsigned char *out, uint64_t cap, uint64_t *len, uint64_t *total, uint16_t *status) {
    Transfer *t = (Transfer *)(uintptr_t)id;
    int running, left;
    if (t->paused) {
        t->paused = 0;
        if (curl_easy_pause(t->easy, CURLPAUSE_CONT)) return -1;
    }
    if (curl_multi_perform(t->multi, &running)) return -1;
    long code = 0;
    curl_off_t size = 0, elapsed = 0;
    curl_easy_getinfo(t->easy, CURLINFO_RESPONSE_CODE, &code);
    curl_easy_getinfo(t->easy, CURLINFO_CONTENT_LENGTH_DOWNLOAD_T, &size);
    curl_easy_getinfo(t->easy, CURLINFO_TOTAL_TIME_T, &elapsed);
    if (!t->headers_done) code = 0;
    if (code < 200 && elapsed > 120000000) return -2;
    *status = (uint16_t)code;
    *total = size > 0 ? (uint64_t)size : 0;
    if (t->used > cap) return -3;
    *len = t->used;
    memcpy(out, t->data, t->used);
    t->used = 0;
    if (!running) {
        CURLMsg *msg = curl_multi_info_read(t->multi, &left);
        if (!msg || msg->msg != CURLMSG_DONE) return -1;
        if (t->blocked && !code) return -5;
        t->finished = msg->data.result == CURLE_OK;
        return result(msg->data.result);
    }
    if (!*len && curl_multi_poll(t->multi, NULL, 0, 100, NULL)) return -1;
    return 1;
}

uint64_t actuon_http_location(uint64_t id) {
    Transfer *t = (Transfer *)(uintptr_t)id;
    struct curl_header *h;
    if (curl_easy_header(t->easy, "Location", 0, CURLH_HEADER, -1, &h)) return 0;
    return (uintptr_t)h->value;
}

int32_t actuon_ws_open(uint64_t id, uint64_t timeout) {
    Transfer *t = (Transfer *)(uintptr_t)id;
    SET(PROTOCOLS_STR, "ws,wss");
    SET(CONNECT_ONLY, 2L);
    SET(TIMEOUT_MS, (long)timeout);
    return result(curl_easy_perform(t->easy));
fail:
    return -1;
}

static int64_t now_ms(void) {
#ifdef _WIN32
    return GetTickCount64();
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000LL + ts.tv_nsec / 1000000;
#endif
}

static int wait_socket(CURL *easy, short events, int64_t deadline) {
    struct pollfd fd = {.events = events};
    if (curl_easy_getinfo(easy, CURLINFO_ACTIVESOCKET, &fd.fd) || fd.fd == CURL_SOCKET_BAD) return -1;
    int64_t left = deadline - now_ms();
    if (left <= 0) return -2;
    int ready = poll(&fd, 1, (int)left);
    return ready > 0 ? 0 : ready == 0 ? -2 : -1;
}

int32_t actuon_ws_send(uint64_t id, const char *data, uint64_t len, uint64_t timeout, int32_t closing) {
    Transfer *t = (Transfer *)(uintptr_t)id;
    int64_t deadline = now_ms() + timeout;
    do {
        size_t sent = 0;
        CURLcode rc = curl_ws_send(t->easy, data, len, &sent, 0, closing ? CURLWS_CLOSE : CURLWS_TEXT);
        if (rc != CURLE_OK && rc != CURLE_AGAIN) return result(rc);
        data += sent;
        len -= sent;
        if (rc == CURLE_OK && !len) return 0;
        int err = wait_socket(t->easy, POLLOUT, deadline);
        if (err) return err;
    } while (1);
}

int32_t actuon_ws_receive(uint64_t id, char *out, uint64_t cap, uint64_t timeout) {
    Transfer *t = (Transfer *)(uintptr_t)id;
    int64_t deadline = now_ms() + timeout;
    size_t used = 0;
    for (;;) {
        const struct curl_ws_frame *frame;
        size_t n;
        if (now_ms() >= deadline) return -2;
        CURLcode rc = curl_ws_recv(t->easy, t->data, sizeof t->data, &n, &frame);
        if (rc == CURLE_AGAIN) {
            int err = wait_socket(t->easy, POLLIN, deadline);
            if (err) return err;
            continue;
        }
        if (rc != CURLE_OK) return result(rc);
        if (frame->flags & CURLWS_CLOSE) return -6;
        if (frame->flags & (CURLWS_PING | CURLWS_PONG)) continue;
        if (n > cap - used || (uint64_t)frame->bytesleft > cap - used - n) return -3;
        if (frame->flags & CURLWS_BINARY) continue;
        memcpy(out + used, t->data, n);
        used += n;
        if (!frame->bytesleft && !(frame->flags & CURLWS_CONT)) return (int32_t)used;
    }
}
