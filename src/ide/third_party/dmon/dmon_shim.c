/*
 * Thin C99 glue around vendored septag/dmon (BSD-2-Clause, see LICENSE).
 *
 * Responsibilities:
 *   - Compiles dmon.h with safe non-aborting error/assert macros and a larger
 *     DMON_MAX_PATH (1024).
 *   - Filters ignored build/cache/.git internal paths on dmon's background
 *     thread without touching the Nim GC/runtime.
 *   - Queues deduplicated relative paths under a C mutex and invokes a
 *     coalesced wake callback at most once until the UI thread drains the
 *     queue.
 */

#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>

#if (defined(_WIN32) || defined(_WIN64)) && defined(NIMRAD_DMON_WINDOWS)
#  define NIMRAD_DMON_SUPPORTED 1
#  define NIMRAD_DMON_WIN 1
#  ifndef UNICODE
#    define UNICODE
#  endif
#  ifndef _UNICODE
#    define _UNICODE
#  endif
#  ifndef WIN32_LEAN_AND_MEAN
#    define WIN32_LEAN_AND_MEAN
#  endif
#  include <windows.h>
#elif defined(__linux__) || defined(__ENVIRONMENT_MAC_OS_X_VERSION_MIN_REQUIRED__) || (defined(__FreeBSD__) && __FreeBSD__ >= 15)
#  define NIMRAD_DMON_SUPPORTED 1
#  define NIMRAD_DMON_WIN 0
#  include <pthread.h>
#else
#  define NIMRAD_DMON_SUPPORTED 0
#  define NIMRAD_DMON_WIN 0
#endif

#define NIMRAD_WATCH_MAX_PATHS 128
#define NIMRAD_MAX_PATH 1024

typedef void (*nimrad_drain_item_cb)(const char* path, int path_len, void* ctx);

/* Extra project-specific ignore directory (relative POSIX path, no leading/trailing '/'). */
static char g_extra_ignore[NIMRAD_MAX_PATH];

static void nimrad_normalize_rel(const char* src, char* dst, size_t cap) {
    if (!dst || cap == 0) return;
    dst[0] = '\0';
    if (!src) return;

    while (*src == '/' || *src == '\\') src++;
    while (src[0] == '.' && (src[1] == '/' || src[1] == '\\')) {
        src += 2;
        while (*src == '/' || *src == '\\') src++;
    }

    size_t len = 0;
    for (; *src && len + 1 < cap; src++) {
        char c = (*src == '\\') ? '/' : *src;
        if (c == '/' && len > 0 && dst[len - 1] == '/') continue;
        dst[len++] = c;
    }
    while (len > 0 && dst[len - 1] == '/') len--;
    dst[len] = '\0';
}

static bool nimrad_streq_seg(const char* seg, size_t len, const char* lit) {
    size_t n = strlen(lit);
    return len == n && memcmp(seg, lit, n) == 0;
}

static bool nimrad_is_ignored_dir_name(const char* name, size_t len) {
    return nimrad_streq_seg(name, len, "build") ||
           nimrad_streq_seg(name, len, "nimcache") ||
           nimrad_streq_seg(name, len, ".nimcache") ||
           nimrad_streq_seg(name, len, "node_modules") ||
           nimrad_streq_seg(name, len, ".claude");
}

static bool nimrad_ends_with(const char* s, size_t len, const char* suffix) {
    size_t slen = strlen(suffix);
    return len >= slen && memcmp(s + (len - slen), suffix, slen) == 0;
}

static bool nimrad_is_relevant_git_sub(const char* sub) {
    size_t len = strlen(sub);
    if (len == 0) return false;
    if (nimrad_ends_with(sub, len, ".lock")) return false;
    if (strcmp(sub, "HEAD") == 0 ||
        strcmp(sub, "index") == 0 ||
        strcmp(sub, "packed-refs") == 0 ||
        strcmp(sub, "MERGE_HEAD") == 0 ||
        strcmp(sub, "REBASE_HEAD") == 0 ||
        strcmp(sub, "CHERRY_PICK_HEAD") == 0 ||
        strcmp(sub, "ORIG_HEAD") == 0 ||
        strcmp(sub, "FETCH_HEAD") == 0) {
        return true;
    }
    if (strncmp(sub, "refs/", 5) == 0) {
        return true;
    }
    return false;
}

static bool nimrad_matches_extra_ignore(const char* norm) {
    if (g_extra_ignore[0] == '\0') return false;
    size_t elen = strlen(g_extra_ignore);
    if (strncmp(norm, g_extra_ignore, elen) == 0 &&
        (norm[elen] == '\0' || norm[elen] == '/')) {
        return true;
    }
    return false;
}

static bool nimrad_should_ignore_rel(const char* raw_rel, bool* out_is_git) {
    if (out_is_git) *out_is_git = false;
    if (!raw_rel || raw_rel[0] == '\0') return true;

    char norm[NIMRAD_MAX_PATH];
    nimrad_normalize_rel(raw_rel, norm, sizeof(norm));
    if (norm[0] == '\0') return true;

    if (strcmp(norm, ".git") == 0) return true;
    if (strncmp(norm, ".git/", 5) == 0) {
        if (nimrad_is_relevant_git_sub(norm + 5)) {
            if (out_is_git) *out_is_git = true;
            return false;
        }
        return true;
    }

    if (nimrad_matches_extra_ignore(norm)) return true;

    const char* p = norm;
    while (*p) {
        const char* slash = strchr(p, '/');
        size_t seglen = slash ? (size_t)(slash - p) : strlen(p);
        if (nimrad_is_ignored_dir_name(p, seglen)) {
            return true;
        }
        if (!slash) break;
        p = slash + 1;
    }
    return false;
}

#if NIMRAD_DMON_SUPPORTED

/* Linux inotify directory skip hooks: avoid burning watch descriptors on
 * build/, nimcache/, .git/objects/, etc. */
static bool nimrad_skip_dir_hook(const char* rootdir, const char* parent_dir, const char* name) {
    if (!name || name[0] == '\0') return true;
    size_t nlen = strlen(name);

    const char* rel_parent = parent_dir;
    if (rootdir) {
        size_t rlen = strlen(rootdir);
        if (strncmp(parent_dir, rootdir, rlen) == 0) {
            rel_parent = parent_dir + rlen;
        }
    }
    while (*rel_parent == '/') rel_parent++;

    /* Inside .git/: only recurse into refs/ (still watching .git/ itself for HEAD/index). */
    if (strcmp(rel_parent, ".git/") == 0 || strcmp(rel_parent, ".git") == 0) {
        return strcmp(name, "refs") != 0;
    }
    if (strncmp(rel_parent, ".git/", 5) == 0) {
        return strncmp(rel_parent + 5, "refs", 4) != 0;
    }

    if (nimrad_is_ignored_dir_name(name, nlen)) {
        return true;
    }

    if (g_extra_ignore[0] != '\0') {
        char candidate[NIMRAD_MAX_PATH];
        size_t plen = strlen(rel_parent);
        if (plen + nlen + 2 < sizeof(candidate)) {
            memcpy(candidate, rel_parent, plen);
            memcpy(candidate + plen, name, nlen + 1);
            char norm[NIMRAD_MAX_PATH];
            nimrad_normalize_rel(candidate, norm, sizeof(norm));
            if (nimrad_matches_extra_ignore(norm)) return true;
        }
    }
    return false;
}

static bool nimrad_skip_subdir_rel_hook(const char* rel_path) {
    char norm[NIMRAD_MAX_PATH];
    nimrad_normalize_rel(rel_path, norm, sizeof(norm));
    if (norm[0] == '\0') return true;
    if (strcmp(norm, ".git") == 0) return false; /* watch .git/ itself for HEAD & index */
    if (strncmp(norm, ".git/", 5) == 0) {
        const char* sub = norm + 5;
        return !(strcmp(sub, "refs") == 0 || strncmp(sub, "refs/", 5) == 0);
    }
    if (nimrad_matches_extra_ignore(norm)) return true;
    const char* p = norm;
    while (*p) {
        const char* slash = strchr(p, '/');
        size_t seglen = slash ? (size_t)(slash - p) : strlen(p);
        if (nimrad_is_ignored_dir_name(p, seglen)) return true;
        if (!slash) break;
        p = slash + 1;
    }
    return false;
}

#define DMON_IMPL
#define DMON_API_DECL static
#define DMON_API_IMPL static
#define DMON_MAX_PATH NIMRAD_MAX_PATH
#define DMON_MAX_WATCHES 8
#define DMON_ASSERT(e) ((void)(e))
#define DMON_LOG_ERROR(s) ((void)(s))
#define DMON_LOG_DEBUG(s) ((void)(s))
#define _DMON_LOG_ERRORF(str, ...) ((void)0)
#define _DMON_LOG_DEBUGF(str, ...) ((void)0)
#define DMON_SKIP_DIR(root, parent, name) nimrad_skip_dir_hook((root), (parent), (name))
#define DMON_SKIP_SUBDIR_REL(rel) nimrad_skip_subdir_rel_hook((rel))

#include "dmon.h"

#if NIMRAD_DMON_WIN
static CRITICAL_SECTION g_q_lock;
static CONDITION_VARIABLE g_q_cond;
static bool g_q_lock_init = false;
static void q_lock_ensure(void) {
    if (!g_q_lock_init) {
        InitializeCriticalSection(&g_q_lock);
        InitializeConditionVariable(&g_q_cond);
        g_q_lock_init = true;
    }
}
static void q_lock(void) { EnterCriticalSection(&g_q_lock); }
static void q_unlock(void) { LeaveCriticalSection(&g_q_lock); }
static void q_wait(void) { SleepConditionVariableCS(&g_q_cond, &g_q_lock, INFINITE); }
static void q_signal(void) { WakeConditionVariable(&g_q_cond); }
static void q_broadcast(void) { WakeAllConditionVariable(&g_q_cond); }
#else
static pthread_mutex_t g_q_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_q_cond = PTHREAD_COND_INITIALIZER;
static void q_lock_ensure(void) {}
static void q_lock(void) { pthread_mutex_lock(&g_q_lock); }
static void q_unlock(void) { pthread_mutex_unlock(&g_q_lock); }
static void q_wait(void) { pthread_cond_wait(&g_q_cond, &g_q_lock); }
static void q_signal(void) { pthread_cond_signal(&g_q_cond); }
static void q_broadcast(void) { pthread_cond_broadcast(&g_q_cond); }
#endif

static bool g_dmon_inited = false;
static bool g_watching = false;
static dmon_watch_id g_watch_id = { 0 };
static uint32_t g_active_gen = 0;

static char g_paths[NIMRAD_WATCH_MAX_PATHS][NIMRAD_MAX_PATH];
static int g_path_count = 0;
static bool g_overflow = false;
static bool g_git_changed = false;
static bool g_wake_pending = false;
static bool g_event_ready = false;
static bool g_relay_stop = false;

static void q_push_locked(const char* norm_path) {
    if (g_overflow) return;
    for (int i = 0; i < g_path_count; i++) {
        if (strcmp(g_paths[i], norm_path) == 0) return;
    }
    if (g_path_count >= NIMRAD_WATCH_MAX_PATHS) {
        g_overflow = true;
        return;
    }
    size_t len = strlen(norm_path);
    if (len >= NIMRAD_MAX_PATH) {
        g_overflow = true;
        return;
    }
    memcpy(g_paths[g_path_count], norm_path, len + 1);
    g_path_count++;
}

static void nimrad_dmon_cb(dmon_watch_id watch_id, dmon_action action,
                           const char* rootdir, const char* filepath,
                           const char* oldfilepath, void* user) {
    (void)watch_id;
    (void)action;
    (void)rootdir;

    uint32_t gen = (uint32_t)(uintptr_t)user;
    bool git1 = false, git2 = false;
    bool keep1 = (filepath && filepath[0] != '\0') && !nimrad_should_ignore_rel(filepath, &git1);
    bool keep2 = (oldfilepath && oldfilepath[0] != '\0') && !nimrad_should_ignore_rel(oldfilepath, &git2);
    if (!keep1 && !keep2) return;

    char norm1[NIMRAD_MAX_PATH];
    char norm2[NIMRAD_MAX_PATH];
    if (keep1) nimrad_normalize_rel(filepath, norm1, sizeof(norm1));
    if (keep2) nimrad_normalize_rel(oldfilepath, norm2, sizeof(norm2));

    q_lock();
    if (gen == g_active_gen && g_watching) {
        if (keep1 && norm1[0] != '\0') q_push_locked(norm1);
        if (keep2 && norm2[0] != '\0') q_push_locked(norm2);
        if (git1 || git2) g_git_changed = true;
        if (!g_wake_pending) {
            g_wake_pending = true;
            g_event_ready = true;
            q_signal();
        }
    }
    q_unlock();
}

void nimrad_dmon_prepare_relay(void) {
    q_lock_ensure();
    q_lock();
    g_relay_stop = false;
    g_event_ready = false;
    q_unlock();
}

bool nimrad_dmon_wait_event(void) {
    q_lock_ensure();
    q_lock();
    while (!g_event_ready && !g_relay_stop) {
        q_wait();
    }
    bool go = !g_relay_stop;
    g_event_ready = false;
    q_unlock();
    return go;
}

void nimrad_dmon_stop(void) {
    q_lock_ensure();
    dmon_watch_id old = { 0 };
    q_lock();
    g_active_gen++;
    g_watching = false;
    old = g_watch_id;
    g_watch_id.id = 0;
    g_path_count = 0;
    g_overflow = false;
    g_git_changed = false;
    g_wake_pending = false;
    g_event_ready = false;
    q_unlock();

    if (g_dmon_inited && old.id != 0) {
        dmon_unwatch(old);
    }
}

bool nimrad_dmon_start(const char* rootdir, const char* extra_ignore) {
    q_lock_ensure();
    nimrad_dmon_stop();
    if (!rootdir || rootdir[0] == '\0') return false;
    if (strlen(rootdir) >= NIMRAD_MAX_PATH - 4) return false;

    if (extra_ignore && extra_ignore[0] != '\0') {
        nimrad_normalize_rel(extra_ignore, g_extra_ignore, sizeof(g_extra_ignore));
    } else {
        g_extra_ignore[0] = '\0';
    }

    if (!g_dmon_inited) {
        dmon_init();
        g_dmon_inited = _dmon_init;
        if (!g_dmon_inited) return false;
    }

    q_lock();
    g_active_gen++;
    uint32_t gen = g_active_gen;
    g_watching = true;
    g_path_count = 0;
    g_overflow = false;
    g_git_changed = false;
    g_wake_pending = false;
    q_unlock();

    dmon_watch_id id = dmon_watch(rootdir, nimrad_dmon_cb, DMON_WATCHFLAGS_RECURSIVE,
                                  (void*)(uintptr_t)gen);
    if (id.id == 0) {
        q_lock();
        g_active_gen++;
        g_watching = false;
        g_watch_id.id = 0;
        q_unlock();
        return false;
    }

    q_lock();
    g_watch_id = id;
    q_unlock();
    return true;
}

void nimrad_dmon_shutdown(void) {
    nimrad_dmon_stop();
    if (g_dmon_inited) {
        dmon_deinit();
        g_dmon_inited = false;
    }
    q_lock_ensure();
    q_lock();
    g_relay_stop = true;
    g_event_ready = false;
    q_broadcast();
    q_unlock();
}

bool nimrad_dmon_is_watching(void) {
    q_lock_ensure();
    q_lock();
    bool res = g_dmon_inited && g_watch_id.id != 0;
    q_unlock();
    return res;
}

bool nimrad_dmon_is_initialized(void) {
    return g_dmon_inited;
}

void nimrad_dmon_drain(nimrad_drain_item_cb item_cb, void* ctx,
                       bool* out_overflow, bool* out_git_changed) {
    static char snap_paths[NIMRAD_WATCH_MAX_PATHS][NIMRAD_MAX_PATH];
    int count = 0;
    bool overflow = false;
    bool git_changed = false;

    q_lock_ensure();
    q_lock();
    count = g_path_count;
    for (int i = 0; i < count; i++) {
        memcpy(snap_paths[i], g_paths[i], strlen(g_paths[i]) + 1);
    }
    overflow = g_overflow;
    git_changed = g_git_changed;
    g_path_count = 0;
    g_overflow = false;
    g_git_changed = false;
    g_wake_pending = false;
    q_unlock();

    if (out_overflow) *out_overflow = overflow;
    if (out_git_changed) *out_git_changed = git_changed;
    if (item_cb) {
        for (int i = 0; i < count; i++) {
            item_cb(snap_paths[i], (int)strlen(snap_paths[i]), ctx);
        }
    }
}

#else /* !NIMRAD_DMON_SUPPORTED */

void nimrad_dmon_prepare_relay(void) {}
bool nimrad_dmon_wait_event(void) { return false; }
bool nimrad_dmon_start(const char* rootdir, const char* extra_ignore) {
    (void)rootdir; (void)extra_ignore;
    return false;
}
void nimrad_dmon_stop(void) {}
void nimrad_dmon_shutdown(void) {}
bool nimrad_dmon_is_watching(void) { return false; }
bool nimrad_dmon_is_initialized(void) { return false; }
void nimrad_dmon_drain(nimrad_drain_item_cb item_cb, void* ctx,
                       bool* out_overflow, bool* out_git_changed) {
    (void)item_cb; (void)ctx;
    if (out_overflow) *out_overflow = false;
    if (out_git_changed) *out_git_changed = false;
}

#endif
