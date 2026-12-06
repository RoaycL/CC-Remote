#ifndef MYDESK_MD_WINUI_HOST_H_
#define MYDESK_MD_WINUI_HOST_H_

#include <windows.h>

#include <functional>
#include <string>

#include "md_winui/md_winui.h"

// Dynamically loads md_winui.dll and hosts the W0 WinUI 3 XAML Island beside
// the Flutter child HWND. Any failure degrades cleanly to pure Flutter.
class MdWinuiHost {
 public:
  static constexpr int kSidebarLogicalWidth = 240;

  MdWinuiHost() = default;
  ~MdWinuiHost();

  MdWinuiHost(const MdWinuiHost&) = delete;
  MdWinuiHost& operator=(const MdWinuiHost&) = delete;

  // Returns true if %APPDATA%\<app_name>\config\<app_name>_local.toml sets
  // md-native-shell = 'N' under [options].
  static bool IsDisabledByLocalConfig(const wchar_t* app_name);

  // Pure TOML parser helper (exposed for readability and unit checks).
  static bool IsDisabledInLocalToml(const std::string& content);

  // Attempts to load md_winui.dll, initialize WinUI 3, and attach an island to
  // |host_hwnd|. Returns false on opt-out or any failure without leaving state.
  bool Attach(HWND host_hwnd, const wchar_t* app_name);

  void Layout(int x, int y, int width, int height);
  bool PreTranslateMessage(MSG* msg) const;
  void Shutdown();

  bool IsAttached() const { return island_hwnd_ != nullptr; }
  HWND IslandHwnd() const { return island_hwnd_; }

  // Returns the DPI-scaled sidebar width in physical pixels (0 if not attached),
  // clamped to [0, client_width] so the adjacent Flutter view never gets a
  // negative width or overlaps the island.
  int SidebarPixelWidth(HWND host_hwnd, int client_width) const;

  bool IsFocusInIsland() const;
  bool IsScreenPointInIsland(POINT screen_pt) const;

  void SetTakeFocusHandler(std::function<void()> handler);

 private:
  static void OnWinuiEvent(const char* event_name,
                           const char* json_payload,
                           void* ctx);

  HMODULE module_ = nullptr;
  HWND host_hwnd_ = nullptr;
  HWND island_hwnd_ = nullptr;

  md_winui_init_fn init_fn_ = nullptr;
  md_winui_attach_fn attach_fn_ = nullptr;
  md_winui_layout_fn layout_fn_ = nullptr;
  md_winui_set_event_callback_fn set_event_callback_fn_ = nullptr;
  md_winui_call_fn call_fn_ = nullptr;
  md_winui_free_fn free_fn_ = nullptr;
  md_winui_pretranslate_fn pretranslate_fn_ = nullptr;
  md_winui_shutdown_fn shutdown_fn_ = nullptr;

  std::function<void()> take_focus_handler_;
};

#endif  // MYDESK_MD_WINUI_HOST_H_
