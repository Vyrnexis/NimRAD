# vendored septag/dmon

- Upstream: https://github.com/septag/dmon
- Commit: `98364a4d1964d603075e5e2657cfbc6c3496c9c1` (2026-02-23)
- License: BSD 2-Clause (see `LICENSE`)

## Local hardening patches in `dmon.h`

1. **Linux / inotify**:
   - Guard `opendir(...) == NULL` in `_dmon_watch_recursive` and `_dmon_gather_recursive` so transient directories deleted mid-scan do not segfault.
   - Handle `d_type == DT_UNKNOWN` via `lstat` (needed on overlayfs / XFS / FUSE).
   - Optional `DMON_SKIP_DIR` / `DMON_SKIP_SUBDIR_REL` hooks so ignored trees (`build/`, `nimcache/`, `.git/objects/`, etc.) do not consume inotify watch descriptors.
   - Return `false` on `ENOSPC` during recursive watch setup (so callers can fall back to polling cleanly); skip unreadable/transient subdirs on other `inotify_add_watch` errors.
   - Fix `watch->fd < 0` check (was `< -1`) and roll back slot/freelist/fd on `dmon_watch` failure.
   - Iterate `0 ..< DMON_MAX_WATCHES` in `_dmon_thread` and `dmon_deinit` with `watch != NULL` checks and exact `max_fd + 1` in `select`.
2. **macOS / FSEvents**:
   - Lock `_dmon.mutex` inside `_dmon_fsevent_callback` (which runs on the GCD dispatch queue concurrently with `_dmon_thread`).
   - Guard `0 ..< DMON_MAX_WATCHES` with `watch != NULL`, release `watch->queue` in `_dmon_unwatch`, and roll back on `dmon_watch` failure.
3. **Windows / ReadDirectoryChangesW**:
   - Check `hEvent == NULL || hEvent == INVALID_HANDLE_VALUE` after `CreateEvent`.
   - Cast `&_dmon.quit` to `volatile LONG*` for the `Interlocked*` calls (MinGW GCC 14 rejects `uint32_t*`).
