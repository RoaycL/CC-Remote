#ifndef MD_NATIVE_CORE_FFI_H
#define MD_NATIVE_CORE_FFI_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Use a serial host queue. On success, event invokes the callback once before
 * returning. Copy the borrowed bytes in the callback and keep ctx alive until
 * stop returns. A callback must return before the host calls stop. */
typedef void (*md_native_core_callback)(uint64_t handle,
                                        const uint8_t *json, size_t len,
                                        void *ctx);
uint32_t md_native_core_abi_version(void);

/* 0: success, 1: unavailable/disabled, 2: invalid input or operation,
 * 3: stale revision or stopped handle, 4: already started.
 * Start writes zero to a valid out_handle on error and never calls back.
 * Event accepts up to 16 KiB of UTF-8 JSON without a NUL terminator. */
int32_t md_native_core_start(md_native_core_callback callback, void *ctx,
                             uint64_t *out_handle);
int32_t md_native_core_event(uint64_t handle, const uint8_t *json, size_t len);
int32_t md_native_core_stop(uint64_t handle);

#ifdef __cplusplus
}
#endif

#endif
