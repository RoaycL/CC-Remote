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

// Attach a DesktopWindowXamlSource to `host` and populate the W0 sidebar.
// Returns the island child HWND on success, or NULL on failure.
MD_WINUI_API HWND md_winui_attach(HWND host);

// Position and resize the island within `host`'s client area (physical pixels).
MD_WINUI_API void md_winui_layout(int x, int y, int w, int h);

// Register (or clear with NULL) the event callback from WinUI to the host.
MD_WINUI_API void md_winui_set_event_callback(md_winui_event_cb cb, void* ctx);

// Invoke a JSON-encoded method on the WinUI side. Returns a malloc-allocated
// UTF-8 JSON string that the caller must release via md_winui_free(), or NULL
// on allocation failure.
MD_WINUI_API char* md_winui_call(const char* method, const char* json_args);

// Free a buffer returned by md_winui_call(). Safe to call with NULL.
MD_WINUI_API void md_winui_free(void* ptr);

// Pre-translate a Win32 message for the XAML island (Tab, accelerators, IME).
// Returns non-zero if the message was handled and should not be dispatched.
MD_WINUI_API int md_winui_pretranslate(MSG* msg);

// Tear down the island and WinUI 3 runtime state on the UI thread. Idempotent.
MD_WINUI_API void md_winui_shutdown(void);

// Function pointer typedefs for dynamic loading via LoadLibraryW/GetProcAddress.
typedef int (*md_winui_init_fn)(void);
typedef HWND (*md_winui_attach_fn)(HWND host);
typedef void (*md_winui_layout_fn)(int x, int y, int w, int h);
typedef void (*md_winui_set_event_callback_fn)(md_winui_event_cb cb, void* ctx);
typedef char* (*md_winui_call_fn)(const char* method, const char* json_args);
typedef void (*md_winui_free_fn)(void* ptr);
typedef int (*md_winui_pretranslate_fn)(MSG* msg);
typedef void (*md_winui_shutdown_fn)(void);

#ifdef __cplusplus
}
#endif

#endif  // MYDESK_MD_WINUI_H_
