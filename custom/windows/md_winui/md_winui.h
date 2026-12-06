#ifndef MYDESK_MD_WINUI_H_
#define MYDESK_MD_WINUI_H_

#include <windows.h>

#ifdef __cplusplus
extern "C" {
#endif

#ifdef MD_WINUI_EXPORTS
#define MD_WINUI_API __declspec(dllexport)
#else
#define MD_WINUI_API __declspec(dllimport)
#endif

typedef void (*md_winui_event_cb)(const char* event_name,
                                  const char* json_payload,
                                  void* ctx);

// Initialize WinUI 3 (DispatcherQueue + WindowsXamlManager + resources) on the
// calling UI thread. Returns non-zero on success, 0 on failure.
MD_WINUI_API int md_winui_init(void);

// Attach the WinUI shell islands (sidebar + top bar) to `host`. Both start
// collapsed until Dart sends shellUpdate {on: true}.
// Returns the sidebar island child HWND on success, or NULL on failure.
MD_WINUI_API HWND md_winui_attach(HWND host);

// Returns the top bar island child HWND if attached, or NULL.
MD_WINUI_API HWND md_winui_topbar_hwnd(void);

// Returns the native content page island child HWND if attached, or NULL.
MD_WINUI_API HWND md_winui_page_hwnd(void);

// Position and resize the sidebar island (physical pixels; kept for W0 compat).
MD_WINUI_API void md_winui_layout(int x, int y, int w, int h);

// Position and resize both shell islands (physical pixels).
// Passing w <= 0 or h <= 0 collapses and hides that island.
MD_WINUI_API int md_winui_layout_shell(
    int sidebar_x, int sidebar_y, int sidebar_w, int sidebar_h,
    int topbar_x, int topbar_y, int topbar_w, int topbar_h);

// Position and show/hide the native content page island (physical pixels).
// When visible == 0, hides the island without destroying scroll/input state.
MD_WINUI_API int md_winui_layout_page(int x, int y, int w, int h, int visible);

// Register (or clear with NULL) the event callback from WinUI to the host.
MD_WINUI_API void md_winui_set_event_callback(md_winui_event_cb cb, void* ctx);

// Invoke a JSON-encoded method on the WinUI side. Returns a malloc-allocated
// UTF-8 JSON string that the caller must release via md_winui_free(), or NULL
// on allocation failure.
MD_WINUI_API char* md_winui_call(const char* method, const char* json_args);

// Free a buffer returned by md_winui_call(). Safe to call with NULL.
MD_WINUI_API void md_winui_free(void* ptr);

// Pre-translate a Win32 message for the XAML islands (Tab, accelerators, IME).
// Returns non-zero if the message was handled and should not be dispatched.
MD_WINUI_API int md_winui_pretranslate(MSG* msg);

// Tear down the islands and WinUI 3 runtime state on the UI thread. Idempotent.
MD_WINUI_API void md_winui_shutdown(void);

// Runner and DLL must agree on the ABI before WinUI initialization.
#define MD_WINUI_ABI "1"

// Function pointer typedefs for dynamic loading via LoadLibraryW/GetProcAddress.
typedef int (*md_winui_init_fn)(void);
typedef HWND (*md_winui_attach_fn)(HWND host);
typedef HWND (*md_winui_topbar_hwnd_fn)(void);
typedef HWND (*md_winui_page_hwnd_fn)(void);
typedef void (*md_winui_layout_fn)(int x, int y, int w, int h);
typedef int (*md_winui_layout_shell_fn)(
    int sidebar_x, int sidebar_y, int sidebar_w, int sidebar_h,
    int topbar_x, int topbar_y, int topbar_w, int topbar_h);
typedef int (*md_winui_layout_page_fn)(
    int x, int y, int w, int h, int visible);
typedef void (*md_winui_set_event_callback_fn)(md_winui_event_cb cb, void* ctx);
typedef char* (*md_winui_call_fn)(const char* method, const char* json_args);
typedef void (*md_winui_free_fn)(void* ptr);
typedef int (*md_winui_pretranslate_fn)(MSG* msg);
typedef void (*md_winui_shutdown_fn)(void);

#ifdef __cplusplus
}
#endif

#endif  // MYDESK_MD_WINUI_H_
