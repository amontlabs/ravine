/*
 * ravine_linux_internal.h: internal contracts shared across ui-blood/linux/ translation units.
 */
#ifndef RAVINE_LINUX_INTERNAL_H
#define RAVINE_LINUX_INTERNAL_H
#pragma once

#include "ravine_linux.h"
#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Shared event queue + recipe synchronization primitives (shell_shim_linux.c). */
void     rv_linux_lock(void);
void     rv_linux_unlock(void);
bool     rv_linux_push_locked(uint32_t kind, uint64_t arg);
void     rv_linux_wake_locked(void);
void     rv_linux_wake_signal_async_safe(void);
uint32_t rv_linux_event_count_locked(void);
int      rv_linux_start_detached(void *(*fn)(void *), void *arg);
void     rv_linux_refuse_threads_for_test(uint32_t count, int error);
void     rv_linux_set_after_preview_poll_hook_for_test(void (*fn)(void *), void *ctx);

/* Whether the desktop asks for more contrast, as the settings portal last said (main thread). */
bool     rv_linux_more_contrast(void);

/* Cross-TU lifecycle hooks. */
void     rv_linux_text_pane_resign(uint64_t host);
void     rv_linux_text_pane_on_window_close(uint64_t host);
void     rv_linux_preview_poll_exits(void);
size_t   rv_linux_preview_active_count(void);

/* Portable POSIX helpers (shell_shim_linux.c). */
void     rv_linux_secure_zero(void *ptr, size_t len);
int      rv_linux_pipe_cloexec(int fds[2]);
void     rv_linux_sleep_ms(uint32_t ms);
uint64_t rv_linux_mono_ns(void);
uint64_t rv_linux_awake_ms(void);
bool     rv_linux_write_nosigpipe(int fd, const uint8_t *buf, size_t len);
bool     rv_linux_write_nosigpipe_timed(int fd, const uint8_t *buf, size_t len, int timeout_ms);
bool     rv_linux_pgrp_has_live_members(pid_t pgid, pid_t zombie_leader);

/* JSON string escaping into a bounded buffer. Returns false on overflow. */
bool     rv_linux_json_append_str(char *buf, size_t cap, size_t *pos, const char *s, size_t len);
bool     rv_linux_json_append_raw(char *buf, size_t cap, size_t *pos, const char *raw);

/* Directory resolution helpers. */
size_t   rv_linux_resolve_data_dir(char *out, size_t cap);
size_t   rv_linux_resolve_programs_dir(char *out, size_t cap);

#ifdef __cplusplus
}
#endif

#endif /* RAVINE_LINUX_INTERNAL_H */
