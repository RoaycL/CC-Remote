#ifndef MD_NATIVE_CORE_FFI_H
#define MD_NATIVE_CORE_FFI_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Use a serial host queue. On success, event invokes the callback once on the
 * calling thread before returning. Copy the borrowed bytes in the callback.
 * The callback must not unwind. ctx may be NULL and remains owned by the host.
 * The host may release ctx after stop succeeds or reports a stale handle. */
typedef void (*md_native_core_callback)(uint64_t handle,
                                        const uint8_t *json, size_t len,
                                        void *ctx);
uint32_t md_native_core_abi_version(void);

/* Windows runner option check before dispatching or rewriting arguments.
 * Returns 0 when enabled or 1 when unavailable or disabled. */
int32_t md_native_core_option_enabled(void);

/* Optional startup hook for the accepted main-window process, before the host
 * attaches. Returns 0 if the shared UI status task was started or already runs,
 * or 1 when unavailable or disabled. It does not open a controller handle. */
int32_t md_native_core_prepare_main(void);

/* Optional immutable startup shell, outside the revisioned controller.
 * Locale is 0 (zh-CN), 1 (zh-TW), or 2 (en). On success the callback receives
 * one shell report with handle zero. The regular controller can supply
 * revisioned surfaces once the host attaches. */
int32_t md_native_core_bootstrap_main(int32_t locale,
                                     md_native_core_callback callback,
                                     void *ctx);
/* Optional startup projection for the main window. The UTF-8 JSON request
 * is capped at 256 KiB and the synchronous handle-zero reply at 1 MiB.
 * With an assistAction or detailAction the reply is a JSON boolean for
 * the supplied live inputs. */
int32_t md_native_core_bootstrap_report(const uint8_t *request, size_t len,
                                       md_native_core_callback callback,
                                       void *ctx);

/* 0: success, 1: unavailable/disabled/callback in progress,
 * 2: invalid input or operation, 3: stale revision or stopped handle,
 * 4: already started.
 * Start requires a callback and a writable out_handle. It writes zero to a
 * valid out_handle on error and never calls back.
 * Event requires a readable buffer of UTF-8 JSON without a NUL terminator.
 * The input limit is 16 KiB. For all_devices_context, favorites_context,
 * signed-in devices_context, incoming_context and incoming_timers, the input
 * limit is 256 KiB and the reply limit is 1 MiB. While a callback is in
 * progress, valid event and stop calls for its handle return 1.
 * The host can retry after the event returns. */
int32_t md_native_core_start(md_native_core_callback callback, void *ctx,
                             uint64_t *out_handle);
int32_t md_native_core_event(uint64_t handle, const uint8_t *json, size_t len);
int32_t md_native_core_stop(uint64_t handle);

#ifdef __cplusplus
}
#endif

#endif
