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
#include "md_winui/md_drag_overlay_view.h"

namespace flutter {
class BinaryMessenger;
class FlutterViewController;
}  // namespace flutter

// Dynamically loads md_winui.dll once per process and hosts the WinUI 3 shell
// islands (sidebar + top bar + page) in the main window, plus per-HWND alert,
// popup menu, and toast channels in session windows. Any failure degrades
// cleanly to pure Flutter. Compiled with /W4 /WX and _HAS_EXCEPTIONS=0.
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

  static std::string ReadNativeBootstrap(const std::string& request);

  // Serialization helpers for MethodChannel <-> md_winui_call JSON bridge.
  static UINT GetWindowDpi(HWND hwnd);
  static std::string Base64Encode(const uint8_t* data, size_t len);
  static std::string EncodableToJson(const flutter::EncodableValue& value);
  static bool JsonToEncodable(std::string_view json,
                              flutter::EncodableValue* out);

  // Registers the "mydesk/native" channel (capabilities, alert, dismissAlerts,
  // popUpMenu, toast) for a desktop_multi_window session window against the
  // process-wide md_winui.dll runtime. Safe no-op on opt-out or old/missing DLL.
  static bool AttachSessionWindow(flutter::FlutterViewController* controller,
                                  const wchar_t* app_name);

  // Pre-translates Win32 messages for any active WinUI island/dialog/menu in
  // the process (main shell, settings, or session-window alerts/menus).
  static bool PreTranslateGlobalMessage(MSG* msg);

  static md_drag_overlay::RenderView LoadDragOverlayView();

  // Tears down the process-wide md_winui.dll runtime and any remaining session
  // registrations. Safe and idempotent to call on application exit.
  static void ShutdownGlobalRuntime();

  // Attempts to load md_winui.dll (once per process), initialize WinUI 3, and
  // attach the shell islands to |host_hwnd|. Islands start collapsed until
  // SetShellActive(true). Returns false on opt-out or any failure.
  bool Attach(HWND host_hwnd,
              const wchar_t* app_name,
              const char* display_name_utf8 = nullptr);

  // Registers the main-window "mydesk/file_transfer" probe channel
  // ("available") against the process-wide md_winui.dll runtime.
  void AttachFileTransferProbe(flutter::BinaryMessenger* messenger);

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
  bool LayoutShell(HWND host_hwnd,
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

  static void OnRuntimeEvent(const char* event_name,
                             const char* json_payload,
                             void* ctx);
  void EnqueueEvent(const char* event_name, const char* json_payload);

  HWND host_hwnd_ = nullptr;
  HWND sidebar_hwnd_ = nullptr;
  HWND topbar_hwnd_ = nullptr;
  HWND page_hwnd_ = nullptr;
  bool shell_active_ = false;
  bool page_active_ = false;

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
