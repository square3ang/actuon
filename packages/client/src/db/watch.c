#include <stdbool.h>
#include <stdlib.h>

#ifdef _WIN32
#include <windows.h>

void *actuon_tree_open(const char *path) {
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, NULL, 0);
    if (!n) return NULL;
    WCHAR *wide = calloc(n, sizeof *wide);
    if (!wide) return NULL;
    HANDLE h = INVALID_HANDLE_VALUE;
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, wide, n))
        h = FindFirstChangeNotificationW(wide, TRUE, FILE_NOTIFY_CHANGE_FILE_NAME |
            FILE_NOTIFY_CHANGE_DIR_NAME | FILE_NOTIFY_CHANGE_SIZE | FILE_NOTIFY_CHANGE_LAST_WRITE | FILE_NOTIFY_CHANGE_ATTRIBUTES);
    free(wide);
    return h == INVALID_HANDLE_VALUE ? NULL : h;
}

bool actuon_tree_changed(void *h) { return WaitForSingleObject(h, 0) != WAIT_TIMEOUT; }
void actuon_tree_close(void *h) { FindCloseChangeNotification(h); }
#elif defined(__APPLE__)
#include <CoreServices/CoreServices.h>
#include <dispatch/dispatch.h>
#include <stdatomic.h>
#include <sys/mount.h>

typedef struct {
    FSEventStreamRef stream;
    dispatch_queue_t queue;
    atomic_bool dirty;
} Tree;

static void changed(ConstFSEventStreamRef stream, void *data, size_t count, void *paths,
                    const FSEventStreamEventFlags flags[], const FSEventStreamEventId ids[]) {
    atomic_store(&((Tree *)data)->dirty, true);
}

static void drained(void *data) { (void)data; }

void actuon_tree_close(Tree *tree) {
    if (tree->stream) {
        FSEventStreamStop(tree->stream);
        FSEventStreamInvalidate(tree->stream);
        FSEventStreamRelease(tree->stream);
    }
    // Already queued notifications still reference the tree.
    dispatch_sync_f(tree->queue, NULL, drained);
    dispatch_release(tree->queue);
    free(tree);
}

Tree *actuon_tree_open(const char *path) {
    struct statfs fs;
    if (statfs(path, &fs) || !(fs.f_flags & MNT_LOCAL)) return NULL;
    CFStringRef name = CFStringCreateWithCString(NULL, path, kCFStringEncodingUTF8);
    if (!name) return NULL;
    CFArrayRef paths = CFArrayCreate(NULL, (const void **)&name, 1, &kCFTypeArrayCallBacks);
    CFRelease(name);
    if (!paths) return NULL;
    Tree *tree = calloc(1, sizeof *tree);
    if (!tree) { CFRelease(paths); return NULL; }
    atomic_init(&tree->dirty, false);
    tree->queue = dispatch_queue_create("actuon.watch", DISPATCH_QUEUE_SERIAL);
    FSEventStreamContext ctx = { .info = tree };
    tree->stream = FSEventStreamCreate(NULL, changed, &ctx, paths, kFSEventStreamEventIdSinceNow,
        0.1, kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagFileEvents);
    CFRelease(paths);
    if (tree->stream) {
        FSEventStreamSetDispatchQueue(tree->stream, tree->queue);
        if (FSEventStreamStart(tree->stream)) return tree;
    }
    actuon_tree_close(tree);
    return NULL;
}

bool actuon_tree_changed(Tree *tree) { return atomic_load(&tree->dirty); }
#else
void *actuon_tree_open(const char *path) { (void)path; return NULL; }
bool actuon_tree_changed(void *h) { (void)h; return true; }
void actuon_tree_close(void *h) { (void)h; }
#endif
