#ifndef MYDESK_MD_WINUI_HOST_H_
#define MYDESK_MD_WINUI_HOST_H_

#include <windows.h>

#include <flutter/encodable_value.h>

#include <cstddef>
#include <cstdint>
#include <functional>
#include <mutex>
#include <string>
#include <string_view>
#include <vector>

#include "md_winui/md_winui.h"

// Dynamically loads md_winui.dll and hosts the WinUI 3 shell islands (sidebar
// + top bar) beside the Flutter child HWND. Any failure degrades cleanly to
// pure Flutter. Compiled with /W4 /WX and _HAS_EXCEPTIONS=0.
class MdWinuiHost {
 public:
  static constexpr UINT kWmEvent = WM_APP + 0x101;
  static constexpr int kSidebarLogicalWidth = 240;
  static constexpr int kSidebarNarrowLogicalWidth = 200;
  static constexpr int kNarrowWindowLogicalWidth = 880;
  static constexpr int kTopBarLogicalHeight = 48;

  MdWinuiHost() = default;
  ~MdWinuiHost();

  MdWinuiHost(const MdWinuiHost&) = delete;
  MdWinuiHost& operator=(const MdWinuiHost&) = delete;

  // Returns true if %APPDATA%\<app_name>\config\<app_name>_local.toml sets
  // md-native-shell = 'N' under [options].
  static bool IsDisabledByLocalConfig(const wchar_t* app_name);

  // Pure TOML parser helper (exposed for readability and unit checks).
  static bool IsDisabledInLocalToml(const std::string& content);

  // Serialization helpers for MethodChannel <-> md_winui_call JSON bridge.
  static UINT GetWindowDpi(HWND hwnd);
  static std::string Base64Encode(const uint8_t* data, size_t len);
  static std::string EncodableToJson(const flutter::EncodableValue& value);
  static bool JsonToEncodable(std::string_view json,
                              flutter::EncodableValue* out);

  // Attempts to load md_winui.dll, initialize WinUI 3, and attach the shell
  // islands to |host_hwnd|. Islands start collapsed until SetShellActive(true).
  // Returns false on opt-out or any failure without leaving state.
  bool Attach(HWND host_hwnd,
              const wchar_t* app_name,
              const char* display_name_utf8 = nullptr);

  bool IsAttached() const {
    return sidebar_hwnd_ != nullptr && topbar_hwnd_ != nullptr &&
           page_hwnd_ != nullptr;
  }
  bool IsShellActive() const { return shell_active_; }
  void SetShellActive(bool active) { shell_active_ = active; }
  bool IsPageActive() const { return page_active_; }
  void SetPageActive(bool active) { page_active_ = active; }
  bool ShouldHideFlutter() const { return shell_active_ && page_active_; }
  void FocusNativePage();

  // Positions the sidebar and top bar islands (or collapses them to 0x0 when
  // !IsShellActive()) and writes the non-overlapping Flutter client rect to
  // |flutter_rect_out|.
  void LayoutShell(HWND host_hwnd,
                   const RECT& client_rect,
                   RECT* flutter_rect_out);

  bool Call(const char* method,
            const std::string& json_args,
            std::string* json_reply_out = nullptr);

  bool PreTranslateMessage(MSG* msg) const;
  void Shutdown();

  bool IsFocusInIsland() const;
  bool IsScreenPointInIsland(POINT screen_pt) const;

  void SetTakeFocusHandler(std::function<void()> handler);
  void SetShellEventHandler(
      std::function<void(flutter::EncodableValue)> handler);
  void SetSettingsEventHandler(
      std::function<void(flutter::EncodableValue)> handler);
  void SetSheetEventHandler(
      std::function<void(flutter::EncodableValue)> handler);
  void SetAlertResultHandler(
      std::function<void(flutter::EncodableValue)> handler);
  void SetMenuResultHandler(
      std::function<void(flutter::EncodableValue)> handler);

  // Dispatches queued events on the Win32 platform thread (invoked on kWmEvent).
  void DrainEvents();

 private:
  struct PendingEvent {
    std::string name;
    std::string payload;
  };

  static void OnWinuiEvent(const char* event_name,
                           const char* json_payload,
                           void* ctx);

  HMODULE module_ = nullptr;
  HWND host_hwnd_ = nullptr;
  HWND sidebar_hwnd_ = nullptr;
  HWND topbar_hwnd_ = nullptr;
  HWND page_hwnd_ = nullptr;
  bool shell_active_ = false;
  bool page_active_ = false;

  md_winui_init_fn init_fn_ = nullptr;
  md_winui_attach_fn attach_fn_ = nullptr;
  md_winui_topbar_hwnd_fn topbar_hwnd_fn_ = nullptr;
  md_winui_page_hwnd_fn page_hwnd_fn_ = nullptr;
  md_winui_layout_fn layout_fn_ = nullptr;
  md_winui_layout_shell_fn layout_shell_fn_ = nullptr;
  md_winui_layout_page_fn layout_page_fn_ = nullptr;
  md_winui_set_event_callback_fn set_event_callback_fn_ = nullptr;
  md_winui_call_fn call_fn_ = nullptr;
  md_winui_free_fn free_fn_ = nullptr;
  md_winui_pretranslate_fn pretranslate_fn_ = nullptr;
  md_winui_shutdown_fn shutdown_fn_ = nullptr;

  std::mutex events_mutex_;
  std::vector<PendingEvent> pending_events_;

  std::function<void()> take_focus_handler_;
  std::function<void(flutter::EncodableValue)> shell_event_handler_;
  std::function<void(flutter::EncodableValue)> settings_event_handler_;
  std::function<void(flutter::EncodableValue)> sheet_event_handler_;
  std::function<void(flutter::EncodableValue)> alert_result_handler_;
  std::function<void(flutter::EncodableValue)> menu_result_handler_;
};

#endif  // MYDESK_MD_WINUI_HOST_H_
