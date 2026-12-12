#include "pch.h"

#include <commctrl.h>
#include <cwchar>
#include <delayimp.h>
#include <iterator>
#include <roapi.h>
#include <winrt/Microsoft.UI.Composition.h>
#include <winrt/Microsoft.Windows.ApplicationModel.Resources.h>
#include <winrt/Windows.UI.ViewManagement.h>

#define MD_WINUI_EXPORTS
#include "md_appearance.h"
#include "md_json.h"
#include "md_native_core.h"
#include "md_open_session_icon.h"
#include "md_symbols.h"
#include "md_winui.h"
#include "md_winui_internal.h"
#include "md_drag_overlay_view.h"
#include "md_device_gallery.h"
#include "md_classic_palette.h"
#include "md_incoming_card.h"
#include "resource.h"

#pragma comment(lib, "comctl32.lib")
#pragma comment(lib, "runtimeobject.lib")

namespace {

using namespace md_winui_internal;

namespace MUC = winrt::Microsoft::UI::Content;
namespace MUCSB = winrt::Microsoft::UI::Composition::SystemBackdrops;
namespace MUI = winrt::Microsoft::UI::Input;
namespace MUXH = winrt::Microsoft::UI::Xaml::Hosting;
namespace MUXM = winrt::Microsoft::UI::Xaml::Markup;
namespace MUXTI = winrt::Microsoft::UI::Xaml::XamlTypeInfo;
namespace MRT = winrt::Microsoft::Windows::ApplicationModel::Resources;
namespace WFC = winrt::Windows::Foundation::Collections;
namespace WSS = winrt::Windows::Storage::Streams;

using ContentPreTranslateMessageFn = BOOL(WINAPI*)(const MSG* pmsg);

// Sidebar / TopBar specific colors (shared colors live in md_winui_internal.h).
constexpr WUI::Color kColorNoticeBg{255, 0xFF, 0xF6, 0xE5};
constexpr WUI::Color kColorNoticeBorder{255, 0xF5, 0xDD, 0xB0};
constexpr WUI::Color kColorNoticeIcon{255, 0xB2, 0x6B, 0x00};
constexpr WUI::Color kColorNoticeTitle{255, 0x6B, 0x42, 0x00};
constexpr WUI::Color kColorNoticeBody{255, 0x8A, 0x64, 0x20};
constexpr WUI::Color kColorNoticeBtn{255, 0xE8, 0x99, 0x2A};
constexpr WUI::Color kColorNoticeBtnHover{255, 0xD9, 0x8A, 0x12};
constexpr WUI::Color kColorCaptionFg{0xE6, 0x1B, 0x1B, 0x1B};
constexpr WUI::Color kColorCaptionHover{0x0F, 0x1B, 0x1B, 0x1B};
constexpr WUI::Color kColorCaptionPressed{0x1A, 0x1B, 0x1B, 0x1B};
constexpr WUI::Color kColorCloseHover{255, 0xC4, 0x2B, 0x1C};
constexpr WUI::Color kColorClosePressed{255, 0xC8, 0x3C, 0x31};
constexpr WUI::Color kColorTopBarSep{0x17, 0x00, 0x00, 0x00};

char* AllocUtf8(std::string_view text) {
  char* copy = static_cast<char*>(std::malloc(text.size() + 1));
  if (!copy) {
    return nullptr;
  }
  if (!text.empty()) {
    std::memcpy(copy, text.data(), text.size());
  }
  copy[text.size()] = '\0';
  return copy;
}

// Minimal WinUI 3 Application subclass so WinUI controls can resolve default
// XamlControlsResources and metadata when hosted inside a Win32 XAML Island.
struct MdXamlApplication
    : MUX::ApplicationT<MdXamlApplication, MUXM::IXamlMetadataProvider> {
  MUXM::IXamlType GetXamlType(
      winrt::Windows::UI::Xaml::Interop::TypeName const& type) {
    return provider_.GetXamlType(type);
  }

  MUXM::IXamlType GetXamlType(winrt::hstring const& full_name) {
    return provider_.GetXamlType(full_name);
  }

  winrt::com_array<MUXM::XmlnsDefinition> GetXmlnsDefinitions() {
    return provider_.GetXmlnsDefinitions();
  }

 private:
  MUXTI::XamlControlsXamlMetaDataProvider provider_;
};

struct CachedImage {
  std::string key;
  MUXImaging::BitmapImage bitmap{nullptr};
};

struct IslandLayout {
  winrt::Windows::Graphics::RectInt32 rect{};
  bool visible = false;
  bool valid = false;
};

struct MainCaptionDrag {
  MUX::FrameworkElement area{nullptr};
  MUXI::Pointer pointer{nullptr};
  HWND island = nullptr;
  POINT cursor_origin{};
  POINT window_origin{};
  bool moving = false;
};

struct MainCaptionEvents {
  MUX::UIElement::PointerPressed_revoker pressed;
  MUX::UIElement::PointerMoved_revoker moved;
  MUX::UIElement::PointerReleased_revoker released;
  MUX::UIElement::PointerCanceled_revoker canceled;
  MUX::UIElement::PointerCaptureLost_revoker capture_lost;
};

struct WinuiState {
  HMODULE dll_module = nullptr;

  bool apartment_initialized = false;
  bool initialized = false;
  bool shell_failed = false;
  const char* shell_step = "WinUI initialization";
  HANDLE startup_marker = INVALID_HANDLE_VALUE;
  bool startup_ready_queued = false;
  bool mica_sidebar = false;
  bool mica_topbar = false;
  bool shell_on = false;
  bool hide_flutter = false;
  bool blocked = false;
  double dim = 0.0;

  std::shared_ptr<std::atomic<bool>> lifetime;

  MUD::DispatcherQueueController dispatcher_controller{nullptr};
  MUD::DispatcherQueue dispatcher_queue{nullptr};
  winrt::com_ptr<MdXamlApplication> app;
  MUX::Application::UnhandledException_revoker unhandled_exception_revoker;
  MUXH::WindowsXamlManager xaml_manager{nullptr};

  MUXH::DesktopWindowXamlSource sidebar_source{nullptr};
  MUXH::DesktopWindowXamlSource topbar_source{nullptr};
  MUXH::DesktopWindowXamlSource page_source{nullptr};
  IslandLayout sidebar_layout;
  IslandLayout topbar_layout;
  IslandLayout page_layout;

  // Sidebar elements.
  MUXC::Grid sidebar_root{nullptr};
  MUXC::Grid brand_drag_area{nullptr};
  MUXC::Border brand_icon_host{nullptr};
  MUXC::TextBlock brand_title_text{nullptr};
  MUXC::StackPanel cards_host{nullptr};
  MUXC::Button banner_button{nullptr};
  MUXC::TextBlock banner_title_text{nullptr};
  MUXC::TextBlock banner_subtitle_text{nullptr};
  MUXC::StackPanel sections_host{nullptr};
  MUXC::Border sidebar_dim_overlay{nullptr};
  MUXC::StackPanel settings_footer{nullptr};

  // TopBar elements.
  MUXC::Grid topbar_root{nullptr};
  MUXC::Grid topbar_drag_area{nullptr};
  MUXC::StackPanel left_title_host{nullptr};
  MUXC::Border status_pill{nullptr};
  MUXS::Ellipse status_dot{nullptr};
  MUXC::TextBlock status_text{nullptr};
  MUXC::TextBlock page_title_text{nullptr};
  MUXC::Button peer_more_button{nullptr};
  MUXC::StackPanel tools_host{nullptr};
  MUXC::Button min_button{nullptr};
  MUXC::Button close_button{nullptr};
  MUXC::Border topbar_dim_overlay{nullptr};
  MUXC::Grid gallery_header{nullptr};
  MUXC::TextBox gallery_connect{nullptr};
  MUXC::Button gallery_incoming_banner{nullptr};
  MdJsonValue gallery_banner_model;
  std::string gallery_kind;
  bool gallery_chinese = true;
  bool gallery_port_forward_available = false;

  // Event revokers for persistent controls.
  MUXH::DesktopWindowXamlSource::TakeFocusRequested_revoker sidebar_focus_revoker;
  MUXH::DesktopWindowXamlSource::TakeFocusRequested_revoker topbar_focus_revoker;
  MUXH::DesktopWindowXamlSource::TakeFocusRequested_revoker page_focus_revoker;
  MainCaptionDrag caption_drag;
  MainCaptionEvents brand_drag;
  MainCaptionEvents topbar_drag;
  MainCaptionEvents gallery_drag;
  MUXC::Button::Click_revoker peer_more_revoker;
  MUXC::Button::Click_revoker min_click_revoker;
  MUXC::Button::Click_revoker close_click_revoker;

  // Cached state for diffing and menu popups.
  std::string brand_name = "CC\xE8\xBF\x9C\xE7\xA8\x8B";
  MdJsonValue last_banner;
  MdJsonValue last_notice;
  MdJsonValue last_sections;
  MdJsonValue last_settings;
  struct SidebarRow {
    MdJsonValue data;
    MUXC::Button element{nullptr};
  };
  std::unordered_map<std::string, SidebarRow> sidebar_rows;
  std::string last_topbar_sig;
  MdJsonValue last_peer_menu;
  int64_t top_bar_revision = 0;
  MdJsonValue last_tools;
  std::unordered_map<std::string, CachedImage> images;
  uint64_t next_image_request = 0;
  std::unordered_map<std::string, uint64_t> pending_images;

  HWND host_hwnd = nullptr;
  HWND sidebar_hwnd = nullptr;
  HWND topbar_hwnd = nullptr;
  HWND page_hwnd = nullptr;
  std::unordered_set<HWND> session_windows;

  HMODULE windowing_core_owned = nullptr;
  ContentPreTranslateMessageFn content_pretranslate = nullptr;

  md_winui_event_cb event_cb = nullptr;
  void* event_ctx = nullptr;
};

WinuiState g_state;

std::wstring WinuiLogDirectory() {
  wchar_t appdata[MAX_PATH];
  DWORD len = GetEnvironmentVariableW(L"APPDATA", appdata, MAX_PATH);
  wchar_t exe[MAX_PATH];
  DWORD exe_len = GetModuleFileNameW(nullptr, exe, MAX_PATH);
  if (len == 0 || len >= MAX_PATH || exe_len == 0 || exe_len >= MAX_PATH) {
    return {};
  }
  std::wstring name(exe, exe_len);
  size_t slash = name.find_last_of(L"\\/");
  if (slash != std::wstring::npos) name.erase(0, slash + 1);
  size_t dot = name.find_last_of(L'.');
  if (dot != std::wstring::npos) name.erase(dot);
  if (name.empty()) return {};
  std::wstring dir = std::wstring(appdata, len) + L"\\" + name;
  CreateDirectoryW(dir.c_str(), nullptr);
  dir += L"\\log";
  CreateDirectoryW(dir.c_str(), nullptr);
  return dir;
}

void ClearStartupMarker() noexcept {
  if (g_state.startup_marker == INVALID_HANDLE_VALUE) return;
  HANDLE marker = std::exchange(g_state.startup_marker, INVALID_HANDLE_VALUE);
  FILE_DISPOSITION_INFO remove{TRUE};
  if (!SetFileInformationByHandle(marker, FileDispositionInfo, &remove,
                                  sizeof(remove))) {
    LogHresult("Could not clear WinUI startup marker",
               HRESULT_FROM_WIN32(GetLastError()));
  }
  CloseHandle(marker);
}

bool ArmStartupMarker() {
  if (g_state.startup_marker != INVALID_HANDLE_VALUE) return true;
  const auto dir = WinuiLogDirectory();
  if (dir.empty()) {
    LogDebug("WinUI startup marker directory unavailable. Using Flutter UI.");
    return false;
  }
  // An exclusive handle distinguishes a live startup from an abandoned marker.
  const HANDLE marker =
      CreateFileW((dir + L"\\md_winui.starting").c_str(), DELETE, 0, nullptr,
                  OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  const DWORD error = GetLastError();
  if (marker == INVALID_HANDLE_VALUE) {
    LogHresult(error == ERROR_SHARING_VIOLATION
                   ? "Another WinUI startup is in progress. Using Flutter UI"
                   : "Could not arm WinUI startup marker. Using Flutter UI",
               HRESULT_FROM_WIN32(error));
    return false;
  }
  g_state.startup_marker = marker;
  if (error == ERROR_ALREADY_EXISTS) {
    ClearStartupMarker();
    LogDebug("Previous WinUI startup ended before window ready. "
             "Skipping WinUI for this launch and using Flutter UI.");
    return false;
  }
  return true;
}

void FailShell(const char* source, HRESULT hr) noexcept {
  if (g_state.shell_failed) return;
  g_state.shell_failed = true;
  g_state.shell_on = false;
  g_state.hide_flutter = false;
  char context[256];
  std::snprintf(context, sizeof(context), "%s at %s. Using Flutter UI",
                source, g_state.shell_step);
  LogHresult(context, hr);
  // The runner's WM_SIZE path restores Flutter when native layout returns 0.
  auto host = g_state.host_hwnd;
  RECT client{};
  if (host && GetClientRect(host, &client)) {
    const WPARAM size = IsIconic(host) ? SIZE_MINIMIZED
                        : IsZoomed(host) ? SIZE_MAXIMIZED : SIZE_RESTORED;
    if (!PostMessageW(host, WM_SIZE, size, MAKELPARAM(client.right, client.bottom))) {
      LogHresult("Could not request Flutter layout", HRESULT_FROM_WIN32(GetLastError()));
    }
  }
}

int FilterWinuiException(DWORD code) {
  constexpr DWORD kStatusStowedException = 0xc000027b;
  return code == kStatusStowedException ||
                 code == VcppException(ERROR_SEVERITY_ERROR, ERROR_MOD_NOT_FOUND) ||
                 code == VcppException(ERROR_SEVERITY_ERROR, ERROR_PROC_NOT_FOUND)
             ? EXCEPTION_EXECUTE_HANDLER
             : EXCEPTION_CONTINUE_SEARCH;
}

template <typename Call>
__declspec(noinline) auto GuardWinuiSeh(const Call& call) -> decltype(call()) {
  // A true fail-fast bypasses SEH and leaves the startup marker for the next launch.
  __try {
    return call();
  } __except (FilterWinuiException(GetExceptionCode())) {
    FailShell("WinUI structured exception", static_cast<HRESULT>(GetExceptionCode()));
    return {};
  }
}

template <typename Layout>
int GuardShellLayout(const Layout& layout) {
  if (!g_state.initialized || g_state.shell_failed) return 0;
  return GuardWinuiSeh([&] {
    try {
      layout();
      return g_state.shell_failed ? 0 : 1;
    } catch (const winrt::hresult_error& e) {
      FailShell("WinUI layout failed", e.code());
    } catch (...) {
      FailShell("WinUI layout threw an unexpected exception", E_FAIL);
    }
    return 0;
  });
}

bool WindowReady(HWND session_owner) {
  if (session_owner) {
    if (md_drag_overlay::winui::IsVisible(session_owner)) return true;
    return !g_state.host_hwnd && IsSessionWindowRegistered(session_owner) &&
           IsWindowVisible(session_owner);
  }
  return g_state.shell_on && IsWindowVisible(g_state.host_hwnd) &&
         (g_state.sidebar_layout.visible || g_state.topbar_layout.visible ||
          g_state.page_layout.visible);
}

void QueueWindowReady(HWND session_owner = nullptr) {
  if (g_state.startup_marker == INVALID_HANDLE_VALUE ||
      g_state.shell_failed || g_state.startup_ready_queued ||
      !WindowReady(session_owner)) {
    return;
  }
  // Give WinUI a dispatcher turn for work deferred by the first visible layout.
  g_state.startup_ready_queued = true;
  if (!g_state.dispatcher_queue.TryEnqueue(
          MUD::DispatcherQueuePriority::Low, [lifetime = g_state.lifetime, session_owner] {
            if (!lifetime->load()) return;
            g_state.startup_ready_queued = false;
            if (!g_state.shell_failed && g_state.startup_marker != INVALID_HANDLE_VALUE &&
                WindowReady(session_owner)) {
              ClearStartupMarker();
              LogDebug("Native window ready.");
            }
          })) {
    winrt::throw_hresult(E_FAIL);
  }
}

void BeginAttachStep(const char* step) {
  if (g_state.shell_failed) winrt::throw_hresult(E_ABORT);
  g_state.shell_step = step;
  LogDebug(step);
}

bool InitializeShellIsland(MUXH::DesktopWindowXamlSource& source,
                           winrt::Microsoft::UI::WindowId host_id,
                           const char* construct_step,
                           const char* initialize_step) {
  try {
    BeginAttachStep(construct_step);
    source = MUXH::DesktopWindowXamlSource();
    BeginAttachStep(initialize_step);
    source.Initialize(host_id);
    return !g_state.shell_failed;
  } catch (const winrt::hresult_error& e) {
    FailShell("WinUI island attachment failed", e.code());
  } catch (...) {
    FailShell("WinUI island attachment threw an unexpected exception", E_FAIL);
  }
  return false;
}

void EmitEvent(const char* event_name, std::string_view json_payload) {
  if (!g_state.event_cb || !event_name) {
    return;
  }
  std::string owned(json_payload);
  g_state.event_cb(event_name, owned.c_str(), g_state.event_ctx);
}

void EmitTakeFocus(MUXH::XamlSourceFocusNavigationReason reason_enum) {
  const char* reason = "programmatic";
  switch (reason_enum) {
    case MUXH::XamlSourceFocusNavigationReason::First:
      reason = "first";
      break;
    case MUXH::XamlSourceFocusNavigationReason::Last:
      reason = "last";
      break;
    case MUXH::XamlSourceFocusNavigationReason::Left:
      reason = "left";
      break;
    case MUXH::XamlSourceFocusNavigationReason::Up:
      reason = "up";
      break;
    case MUXH::XamlSourceFocusNavigationReason::Right:
      reason = "right";
      break;
    case MUXH::XamlSourceFocusNavigationReason::Down:
      reason = "down";
      break;
    default:
      break;
  }
  std::string payload = std::string("{\"reason\":\"") + reason + "\"}";
  EmitEvent("takeFocus", payload);
}

bool FocusIslandOnActivation(MUXH::DesktopWindowXamlSource const& source) {
  if (!source) return false;
  const auto content = source.Content();
  const auto root = content ? content.XamlRoot() : nullptr;
  if (!root) return false;

  // NavigateFocus(First) shows keyboard cues. Programmatic can report success
  // for a remembered element while the host HWND still receives the keys.
  auto focused =
      MUXI::FocusManager::GetFocusedElement(root).try_as<MUX::UIElement>();
  if (focused && focused.Focus(MUX::FocusState::Pointer)) return true;
  auto first = MUXI::FocusManager::FindFirstFocusableElement(content)
                   .try_as<MUX::UIElement>();
  return first && first.Focus(MUX::FocusState::Pointer);
}

void HandleIslandTakeFocus(int source_index,
                           MUXH::XamlSourceFocusNavigationReason reason) {
  if (!g_state.hide_flutter) {
    EmitTakeFocus(reason);
    return;
  }
  // All three islands are visible and Flutter is hidden: cycle keyboard focus
  // among sidebar (0) <-> topbar (1) <-> page (2).
  bool backward = (reason == MUXH::XamlSourceFocusNavigationReason::Last ||
                   reason == MUXH::XamlSourceFocusNavigationReason::Left ||
                   reason == MUXH::XamlSourceFocusNavigationReason::Up);
  int next_index = (source_index + (backward ? 2 : 1)) % 3;
  MUXH::DesktopWindowXamlSource targets[3] = {
      g_state.sidebar_source, g_state.topbar_source, g_state.page_source};
  auto nav_reason = backward ? MUXH::XamlSourceFocusNavigationReason::Last
                             : MUXH::XamlSourceFocusNavigationReason::First;
  for (int step = 0; step < 3; ++step) {
    int idx = (next_index + (backward ? (3 - step) : step)) % 3;
    if (!targets[idx] || (g_state.gallery_header && idx == 0)) {
      continue;
    }
    try {
      MUXH::XamlSourceFocusNavigationRequest req(nav_reason);
      if (targets[idx].NavigateFocus(req).WasFocusMoved()) {
        return;
      }
    } catch (...) {
    }
  }
}

bool CaptionPointerPosition(const MainCaptionDrag& drag,
                            MUXI::PointerRoutedEventArgs const& args,
                            POINT* point) {
  if (drag.pointer.PointerDeviceType() == MUI::PointerDeviceType::Mouse) {
    return GetAsyncKeyState(VK_LBUTTON) < 0 && GetCursorPos(point);
  }
  const auto current = args.GetCurrentPoint(nullptr);
  if (!current.IsInContact()) return false;

  POINTER_INFO info{};
  if (GetPointerInfo(drag.pointer.PointerId(), &info)) {
    *point = info.ptPixelLocation;
    return true;
  }
  const auto root = drag.area.XamlRoot();
  if (!root) return false;
  const auto position = current.Position();
  const auto scale = root.RasterizationScale();
  *point = {std::lround(position.X * scale), std::lround(position.Y * scale)};
  return ClientToScreen(drag.island, point);
}

void EndMainCaptionDrag(bool notify_moved = true) {
  auto drag = std::exchange(g_state.caption_drag, {});
  if (!drag.pointer) return;
  try {
    drag.area.ReleasePointerCapture(drag.pointer);
  } catch (const winrt::hresult_error& e) {
    LogHresult("Releasing caption pointer capture", e.code());
  }
  if (notify_moved && drag.moving && IsWindow(g_state.host_hwnd)) {
    SendMessageW(g_state.host_hwnd, WM_EXITSIZEMOVE, 0, 0);
  }
}

void BeginMainCaptionDrag(const MUX::FrameworkElement& area, HWND island,
                          MUXI::PointerRoutedEventArgs const& args) try {
  if (args.Handled() || g_state.caption_drag.pointer || IsShellBlocked() ||
      !g_state.shell_on || !g_state.host_hwnd || IsZoomed(g_state.host_hwnd)) {
    return;
  }
  for (auto source = args.OriginalSource().try_as<MUX::DependencyObject>();
       source && source != area;
       source = MUXMedia::VisualTreeHelper::GetParent(source)) {
    if (source.try_as<MUXCP::ButtonBase>() || source.try_as<MUXC::TextBox>()) return;
  }

  MainCaptionDrag drag{area, args.Pointer(), island};
  const auto pressed = args.GetCurrentPoint(nullptr);
  if (drag.pointer.PointerDeviceType() == MUI::PointerDeviceType::Mouse &&
      (!pressed.Properties().IsLeftButtonPressed() ||
       GetAsyncKeyState(VK_LBUTTON) >= 0)) {
    return;
  }
  const auto root = area.XamlRoot();
  if (!root) return;
  const auto position = pressed.Position();
  const auto scale = root.RasterizationScale();
  drag.cursor_origin = {std::lround(position.X * scale),
                        std::lround(position.Y * scale)};
  RECT window{};
  if (!ClientToScreen(island, &drag.cursor_origin) ||
      !GetWindowRect(g_state.host_hwnd, &window)) {
    return;
  }
  drag.window_origin = {window.left, window.top};
  if (area.CapturePointer(drag.pointer)) {
    g_state.caption_drag = std::move(drag);
    args.Handled(true);
  }
} catch (const winrt::hresult_error& e) {
  EndMainCaptionDrag();
  LogHresult("Starting a main caption drag", e.code());
}

void MoveMainCaptionDrag(MUXI::PointerRoutedEventArgs const& args) try {
  auto& drag = g_state.caption_drag;
  if (!drag.pointer || drag.pointer.PointerId() != args.Pointer().PointerId()) return;

  POINT screen{};
  if (!g_state.shell_on || IsShellBlocked() ||
      !CaptionPointerPosition(drag, args, &screen)) {
    EndMainCaptionDrag();
    return;
  }
  const LONG dx = screen.x - drag.cursor_origin.x;
  const LONG dy = screen.y - drag.cursor_origin.y;
  RECT window{};
  const HWND host = g_state.host_hwnd;
  if (!GetWindowRect(host, &window)) {
    EndMainCaptionDrag();
    return;
  }
  if (!drag.moving) {
    if (std::abs(dx) < GetSystemMetrics(SM_CXDRAG) &&
        std::abs(dy) < GetSystemMetrics(SM_CYDRAG)) return;
    drag.moving = true;
    SendMessageW(host, WM_ENTERSIZEMOVE, 0, 0);
    if (!drag.pointer) return;
  }
  const LONG x = drag.window_origin.x + dx;
  const LONG y = drag.window_origin.y + dy;
  args.Handled(true);
  if (window.left == x && window.top == y) return;
  OffsetRect(&window, x - window.left, y - window.top);
  // window_manager uses the move notifications to save the final window bounds.
  SendMessageW(host, WM_MOVING, 0, reinterpret_cast<LPARAM>(&window));
  if (!drag.pointer) return;
  if (drag.pointer.PointerDeviceType() == MUI::PointerDeviceType::Mouse &&
      GetAsyncKeyState(VK_LBUTTON) >= 0) {
    EndMainCaptionDrag();
    return;
  }
  if (!SetWindowPos(host, nullptr, window.left, window.top, 0, 0,
                    SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE)) {
    LogHresult("Moving the main caption", HRESULT_FROM_WIN32(GetLastError()));
    EndMainCaptionDrag();
  }
} catch (const winrt::hresult_error& e) {
  EndMainCaptionDrag();
  LogHresult("Updating a main caption drag", e.code());
}

MainCaptionEvents AttachMainCaptionDrag(const MUXC::Grid& area, HWND island) {
  auto ended = [](auto const&, MUXI::PointerRoutedEventArgs const& args) {
    const auto& pointer = g_state.caption_drag.pointer;
    if (pointer && pointer.PointerId() == args.Pointer().PointerId()) {
      args.Handled(true);
      EndMainCaptionDrag();
    }
  };
  MainCaptionEvents events;
  events.pressed = area.PointerPressed(
      winrt::auto_revoke, [island](auto const& sender, auto const& args) {
        BeginMainCaptionDrag(sender.template as<MUX::FrameworkElement>(), island,
                             args);
      });
  events.moved = area.PointerMoved(
      winrt::auto_revoke, [](auto const&, auto const& args) {
        MoveMainCaptionDrag(args);
      });
  events.released = area.PointerReleased(winrt::auto_revoke, ended);
  events.canceled = area.PointerCanceled(winrt::auto_revoke, ended);
  events.capture_lost = area.PointerCaptureLost(winrt::auto_revoke, ended);
  return events;
}

LRESULT CALLBACK MainCaptionSubclass(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp,
                                     UINT_PTR id, DWORD_PTR) {
  if (msg == WM_NCDESTROY) {
    RemoveWindowSubclass(hwnd, &MainCaptionSubclass, id);
    EndMainCaptionDrag(false);
  } else if (msg == WM_CANCELMODE ||
             (msg == WM_CAPTURECHANGED &&
              GetAncestor(reinterpret_cast<HWND>(lp), GA_ROOT) != hwnd) ||
             (msg == WM_ACTIVATE && LOWORD(wp) == WA_INACTIVE) ||
             (msg == WM_LBUTTONUP && g_state.caption_drag.pointer &&
              g_state.caption_drag.pointer.PointerDeviceType() ==
                  MUI::PointerDeviceType::Mouse)) {
    EndMainCaptionDrag();
  }
  return DefSubclassProc(hwnd, msg, wp, lp);
}

void RequireActivationFactory(const wchar_t* class_name, REFIID iid) {
  const winrt::hstring name(class_name);
  winrt::com_ptr<::IUnknown> factory;
  winrt::check_hresult(::RoGetActivationFactory(
      static_cast<HSTRING>(winrt::get_abi(name)), iid, factory.put_void()));
}

HMODULE LoadWinuiRuntime() {
  wchar_t path[MAX_PATH];
  const DWORD size = GetModuleFileNameW(g_state.dll_module, path, MAX_PATH);
  if (!size) winrt::throw_last_error();
  if (size >= MAX_PATH) {
    winrt::throw_hresult(HRESULT_FROM_WIN32(ERROR_INSUFFICIENT_BUFFER));
  }
  std::wstring directory(path, size);
  directory.resize(directory.find_last_of(L"\\/"));
  const auto runtime_path = directory + L"\\Microsoft.WindowsAppRuntime.dll";

  // The SDK expands the manifest before parsing it. Its class loader uses
  // LOAD_WITH_ALTERED_SEARCH_PATH, which needs absolute paths with the
  // runner's DLL search policy.
  for (size_t pos = 0; (pos = directory.find(L'&', pos)) != std::wstring::npos;
       pos += 5) {
    directory.replace(pos, 1, L"&amp;");
  }
  constexpr wchar_t kRuntimeDirectory[] = L"CC_REMOTE_WINUI_DIR";
  winrt::check_bool(SetEnvironmentVariableW(kRuntimeDirectory, directory.c_str()));
  const HMODULE runtime = LoadLibraryExW(
      runtime_path.c_str(), nullptr,
      LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32);
  const DWORD error = runtime ? ERROR_SUCCESS : GetLastError();
  if (!SetEnvironmentVariableW(kRuntimeDirectory, nullptr)) {
    LogHresult("Could not clear the WinUI runtime directory",
               HRESULT_FROM_WIN32(GetLastError()));
  }
  winrt::check_hresult(HRESULT_FROM_WIN32(error));
  return runtime;
}

void RequireWinuiPri() {
  const auto path = MRT::ResourceLoader::GetDefaultResourceFilePath();
  WIN32_FILE_ATTRIBUTE_DATA file{};
  const BOOL found = GetFileAttributesExW(path.c_str(), GetFileExInfoStandard, &file);
  const DWORD error = found ? ERROR_INVALID_DATA : GetLastError();
  const bool present = found && !(file.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) &&
                       (file.nFileSizeHigh || file.nFileSizeLow);
  const auto message = "MRT default PRI: " + winrt::to_string(path) +
                       (present ? " (present)" : " (missing or empty)");
  LogDebug(message.c_str());
  if (!present) {
    winrt::throw_hresult(HRESULT_FROM_WIN32(error));
  }
}

void ResolveContentPreTranslate() {
  if (g_state.content_pretranslate) {
    return;
  }
  HMODULE mod = GetModuleHandleW(L"Microsoft.UI.Windowing.Core.dll");
  if (!mod) {
    mod = LoadLibraryExW(L"Microsoft.UI.Windowing.Core.dll", nullptr,
                         LOAD_LIBRARY_SEARCH_APPLICATION_DIR |
                             LOAD_LIBRARY_SEARCH_SYSTEM32);
    g_state.windowing_core_owned = mod;
  }
  if (mod) {
    g_state.content_pretranslate = reinterpret_cast<ContentPreTranslateMessageFn>(
        GetProcAddress(mod, "ContentPreTranslateMessage"));
  }
  if (!g_state.content_pretranslate) {
    LogDebug("ContentPreTranslateMessage could not be resolved.");
  }
}

int CALLBACK FoundFont(const LOGFONTW*, const TEXTMETRICW*, DWORD, LPARAM found) {
  *reinterpret_cast<bool*>(found) = true;
  return 0;
}

const wchar_t* IconFontName() {
  static const wchar_t* name = [] {
    bool found = false;
    HDC dc = GetDC(nullptr);
    if (dc) {
      LOGFONTW font{};
      font.lfCharSet = DEFAULT_CHARSET;
      wcscpy_s(font.lfFaceName, L"Segoe Fluent Icons");
      EnumFontFamiliesExW(dc, &font, FoundFont,
                          reinterpret_cast<LPARAM>(&found), 0);
      ReleaseDC(nullptr, dc);
    }
    return found ? L"Segoe Fluent Icons" : L"Segoe MDL2 Assets";
  }();
  return name;
}

// UU Remote's Windows UI font (system font, Regular and Bold).
constexpr wchar_t kUiFontFamily[] = L"Microsoft YaHei UI";

std::wstring PrepareXaml(std::string_view utf8) {
  if (utf8.size() >= 3 && static_cast<unsigned char>(utf8[0]) == 0xEF &&
      static_cast<unsigned char>(utf8[1]) == 0xBB &&
      static_cast<unsigned char>(utf8[2]) == 0xBF) {
    utf8.remove_prefix(3);
  }
  while (!utf8.empty() &&
         (utf8.front() == ' ' || utf8.front() == '\t' ||
          utf8.front() == '\r' || utf8.front() == '\n')) {
    utf8.remove_prefix(1);
  }
  if (utf8.rfind("<?xml", 0) == 0) {
    size_t close = utf8.find("?>");
    if (close != std::string_view::npos) {
      utf8.remove_prefix(close + 2);
    }
  }
  auto xaml = Utf8ToWide(utf8);
  constexpr std::wstring_view fonts = L"Segoe Fluent Icons, Segoe MDL2 Assets";
  size_t pos = 0;
  while ((pos = xaml.find(fonts, pos)) != std::wstring::npos) {
    xaml.replace(pos, fonts.size(), IconFontName());
    pos += std::wcslen(IconFontName());
  }
  constexpr std::wstring_view ui_font = L"Microsoft YaHei UI";
  pos = 0;
  while ((pos = xaml.find(ui_font, pos)) != std::wstring::npos) {
    xaml.replace(pos, ui_font.size(), kUiFontFamily);
    pos += std::size(kUiFontFamily) - 1;
  }
  return xaml;
}

std::wstring LoadXamlResourceImpl(int resource_id) {
  if (!g_state.dll_module) {
    return {};
  }
  HRSRC res = FindResourceW(g_state.dll_module, MAKEINTRESOURCEW(resource_id),
                            RT_RCDATA);
  if (!res) {
    return {};
  }
  HGLOBAL loaded = LoadResource(g_state.dll_module, res);
  if (!loaded) {
    return {};
  }
  DWORD size = SizeofResource(g_state.dll_module, res);
  const char* data = static_cast<const char*>(LockResource(loaded));
  if (!data || size == 0) {
    return {};
  }
  return PrepareXaml(std::string_view(data, size));
}

MUX::FrameworkElement LoadShellXaml(int resource_id) {
  const auto xaml = LoadXamlResourceImpl(resource_id);
  if (xaml.empty()) winrt::throw_hresult(E_FAIL);
  return LoadEmbeddedXaml(xaml).try_as<MUX::FrameworkElement>();
}

// Forward declarations for image refresh callbacks.
void RebuildTopBarTools(const MdJsonValue& tools);
void ApplyBrandIconBitmap(MUXImaging::BitmapImage const& bitmap);

void DecodeAndCacheImageAsync(std::string name,
                              std::string key,
                              std::vector<uint8_t> bytes) {
  if (!g_state.initialized || !g_state.lifetime) {
    return;
  }
  if (bytes.empty()) {
    g_state.images.erase(name);
    g_state.pending_images.erase(name);
    if (name == "avatar" && g_state.last_tools.IsArray()) {
      RebuildTopBarTools(g_state.last_tools);
    }
    OnPageImageUpdated(name, key);
    return;
  }

  auto cached = g_state.images.find(name);
  if (cached != g_state.images.end() && cached->second.key == key &&
      g_state.pending_images.find(name) == g_state.pending_images.end()) {
    return;
  }
  const auto request = ++g_state.next_image_request;
  g_state.pending_images[name] = request;
  auto alive = g_state.lifetime;
  auto dq = GetDispatcherQueue();
  if (!dq) {
    return;
  }

  try {
    WSS::InMemoryRandomAccessStream stream;
    WSS::DataWriter writer(stream.GetOutputStreamAt(0));
    writer.WriteBytes(
        winrt::array_view<uint8_t const>(bytes.data(), bytes.data() + bytes.size()));
    auto store_op = writer.StoreAsync();
    store_op.Completed([writer, stream, dq, alive, request, name,
                        key = std::move(key)](
                           auto const& op,
                           winrt::Windows::Foundation::AsyncStatus) {
      if (!alive->load()) return;
      try {
        (void)op.GetResults();
        writer.DetachStream();
        stream.Seek(0);
      } catch (...) {
        dq.TryEnqueue([alive, name, request, hr = winrt::to_hresult()]() {
          if (!alive->load()) return;
          auto pending = g_state.pending_images.find(name);
          if (pending == g_state.pending_images.end() ||
              pending->second != request) return;
          g_state.pending_images.erase(pending);
          LogHresult("Could not prepare shell image", hr);
        });
        return;
      }
      dq.TryEnqueue([stream, dq, alive, name, key, request]() {
        if (!alive->load()) return;
        auto pending = g_state.pending_images.find(name);
        if (pending == g_state.pending_images.end() ||
            pending->second != request) return;
        try {
          MUXImaging::BitmapImage bitmap;
          auto decode = bitmap.SetSourceAsync(stream);
          decode.Completed([stream, dq, bitmap, alive, name, key, request](
                               auto const& result, auto) {
            if (!alive->load()) return;
            dq.TryEnqueue([bitmap, result, alive, name, key, request]() {
              if (!alive->load()) return;
              auto pending = g_state.pending_images.find(name);
              if (pending == g_state.pending_images.end() ||
                  pending->second != request) return;
              g_state.pending_images.erase(pending);
              try {
                result.GetResults();
                g_state.images[name] = CachedImage{key, bitmap};
                if (name == "_brand_icon") {
                  ApplyBrandIconBitmap(bitmap);
                  OnRemoteChromeBrandIconUpdated();
                  OnFileTransferBrandIconUpdated();
                } else if (name == "avatar" && g_state.last_tools.IsArray()) {
                  RebuildTopBarTools(g_state.last_tools);
                }
                OnPageImageUpdated(name, key);
              } catch (const winrt::hresult_error& e) {
                LogHresult("BitmapImage::SetSourceAsync failed", e.code());
              }
            });
          });
        } catch (const winrt::hresult_error& e) {
          g_state.pending_images.erase(name);
          LogHresult("Could not start shell image decode", e.code());
        }
      });
    });
  } catch (const winrt::hresult_error& e) {
    g_state.pending_images.erase(name);
    LogHresult("DecodeAndCacheImageAsync failed", e.code());
  } catch (...) {
  }
}

void TryLoadBrandAppIcon() {
  wchar_t exe_path[MAX_PATH] = {};
  DWORD len = GetModuleFileNameW(nullptr, exe_path, MAX_PATH);
  if (len == 0 || len >= MAX_PATH) {
    return;
  }
  std::wstring dir(exe_path, len);
  size_t slash = dir.find_last_of(L"\\/");
  if (slash == std::wstring::npos) {
    return;
  }
  std::wstring icon_path =
      dir.substr(0, slash + 1) + L"data\\flutter_assets\\assets\\icon-windows.png";
  HANDLE file = CreateFileW(icon_path.c_str(), GENERIC_READ,
                            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                            nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) {
    return;
  }
  LARGE_INTEGER size{};
  if (!GetFileSizeEx(file, &size) || size.QuadPart <= 0 ||
      size.QuadPart > 2 * 1024 * 1024) {
    CloseHandle(file);
    return;
  }
  std::vector<uint8_t> bytes(static_cast<size_t>(size.QuadPart));
  DWORD total = 0;
  DWORD target = static_cast<DWORD>(size.QuadPart);
  while (total < target) {
    DWORD chunk = 0;
    if (!ReadFile(file, bytes.data() + total, target - total, &chunk, nullptr) ||
        chunk == 0) {
      break;
    }
    total += chunk;
  }
  CloseHandle(file);
  if (total == target) {
    DecodeAndCacheImageAsync("_brand_icon", "_brand_icon", std::move(bytes));
  }
}

void ApplyBrandIconBitmap(MUXImaging::BitmapImage const& bitmap) {
  if (!g_state.brand_icon_host || !bitmap) {
    return;
  }
  MUXC::Image img;
  img.Source(bitmap);
  img.Width(16.0);
  img.Height(16.0);
  img.Stretch(MUXMedia::Stretch::UniformToFill);
  g_state.brand_icon_host.Background(Brush(kColorTransparent));
  g_state.brand_icon_host.Child(img);
}

// ---------------------------------------------------------------------------
// Fallback UI builders (used only if XamlReader::Load ever fails)
// ---------------------------------------------------------------------------

MUXC::Grid BuildFallbackSidebar() {
  MUXC::Grid root;
  root.Name(L"SidebarRoot");
  root.RequestedTheme(MUX::ElementTheme::Light);
  root.Background(Brush(Classic().chrome));
  root.BorderBrush(Brush(Classic().chromeLine));
  root.BorderThickness(MUX::Thickness{0, 0, 1, 0});

  MUXC::RowDefinition r0;
  r0.Height(MUX::GridLength{48.0, MUX::GridUnitType::Pixel});
  MUXC::RowDefinition r1;
  r1.Height(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
  MUXC::RowDefinition r2;
  r2.Height(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  root.RowDefinitions().Append(r0);
  root.RowDefinitions().Append(r1);
  root.RowDefinitions().Append(r2);

  MUXC::Grid brand_area;
  brand_area.Name(L"BrandDragArea");
  brand_area.Background(Brush(kColorTransparent));
  MUXC::Grid::SetRow(brand_area, 0);

  MUXC::StackPanel brand_row;
  brand_row.Orientation(MUXC::Orientation::Horizontal);
  brand_row.VerticalAlignment(MUX::VerticalAlignment::Center);
  brand_row.Margin(MUX::Thickness{17, 0, 12, 0});
  brand_row.Spacing(11.0);

  MUXC::Border icon_host;
  icon_host.Name(L"BrandIconHost");
  icon_host.Width(16.0);
  icon_host.Height(16.0);
  icon_host.CornerRadius(UniformRadius(3.0));
  icon_host.Background(Brush(kColorAccent));
  icon_host.VerticalAlignment(MUX::VerticalAlignment::Center);

  MUXC::FontIcon glyph;
  glyph.FontFamily(IconFont());
  glyph.Glyph(L"\uE7F4");
  glyph.FontSize(10.0);
  glyph.Foreground(Brush(kColorWhite));
  glyph.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  glyph.VerticalAlignment(MUX::VerticalAlignment::Center);
  icon_host.Child(glyph);

  MUXC::TextBlock title;
  title.Name(L"BrandTitleText");
  title.Text(Utf8ToWide(g_state.brand_name));
  title.FontFamily(UiFont());
  title.FontSize(12.0);
  title.Foreground(Brush(Classic().textPrimary));
  title.VerticalAlignment(MUX::VerticalAlignment::Center);
  title.TextTrimming(MUX::TextTrimming::CharacterEllipsis);

  brand_row.Children().Append(icon_host);
  brand_row.Children().Append(title);
  brand_area.Children().Append(brand_row);
  root.Children().Append(brand_area);

  MUXC::StackPanel cards;
  cards.Name(L"CardsHost");
  cards.Spacing(6.0);
  cards.Margin(MUX::Thickness{6, 4, 6, 4});
  cards.Visibility(MUX::Visibility::Collapsed);
  MUXC::Grid::SetRow(cards, 1);
  root.Children().Append(cards);

  MUXC::ScrollViewer scroll;
  scroll.VerticalScrollBarVisibility(MUXC::ScrollBarVisibility::Auto);
  scroll.HorizontalScrollBarVisibility(MUXC::ScrollBarVisibility::Disabled);
  MUXC::StackPanel sections;
  sections.Name(L"SectionsHost");
  sections.Margin(MUX::Thickness{3, 6, 6, 16});
  scroll.Content(sections);
  MUXC::Grid::SetRow(scroll, 2);
  root.Children().Append(scroll);

  MUXC::Border dim;
  dim.Name(L"SidebarDimOverlay");
  dim.Background(Brush(WUI::Color{255, 0, 0, 0}));
  dim.Opacity(0.0);
  dim.Visibility(MUX::Visibility::Collapsed);
  MUXC::Grid::SetRow(dim, 0);
  MUXC::Grid::SetRowSpan(dim, 3);
  root.Children().Append(dim);

  return root;
}

MUXC::Grid BuildFallbackTopBar() {
  MUXC::Grid root;
  root.Name(L"TopBarRoot");
  root.RequestedTheme(MUX::ElementTheme::Light);
  root.Background(Brush(Classic().chrome));
  root.BorderBrush(Brush(Classic().chromeLine));
  root.BorderThickness(MUX::Thickness{0, 0, 0, 1});

  MUXC::Grid drag;
  drag.Name(L"TopBarDragArea");
  drag.Background(Brush(kColorTransparent));

  MUXC::ColumnDefinition c0;
  c0.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  MUXC::ColumnDefinition c1;
  c1.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
  drag.ColumnDefinitions().Append(c0);
  drag.ColumnDefinitions().Append(c1);

  MUXC::StackPanel left;
  left.Name(L"LeftTitleHost");
  left.Orientation(MUXC::Orientation::Horizontal);
  left.VerticalAlignment(MUX::VerticalAlignment::Center);
  left.Margin(MUX::Thickness{32, 0, 12, 0});
  left.Spacing(8.0);
  MUXC::Grid::SetColumn(left, 0);

  MUXC::Border pill;
  pill.Name(L"StatusPill");
  pill.Height(22.0);
  pill.CornerRadius(UniformRadius(11.0));
  pill.Padding(MUX::Thickness{9, 0, 9, 0});
  pill.Background(Brush(Classic().pillGrey));
  pill.VerticalAlignment(MUX::VerticalAlignment::Center);
  pill.Visibility(MUX::Visibility::Collapsed);

  MUXC::StackPanel pill_row;
  pill_row.Orientation(MUXC::Orientation::Horizontal);
  pill_row.VerticalAlignment(MUX::VerticalAlignment::Center);
  pill_row.Spacing(5.0);

  MUXS::Ellipse dot;
  dot.Name(L"StatusDot");
  dot.Width(6.0);
  dot.Height(6.0);
  dot.Fill(Brush(kColorOnline));
  dot.VerticalAlignment(MUX::VerticalAlignment::Center);
  dot.Visibility(MUX::Visibility::Collapsed);

  MUXC::TextBlock status_txt;
  status_txt.Name(L"StatusText");
  status_txt.FontFamily(UiFont());
  status_txt.FontSize(12.0);
  status_txt.FontWeight(kWeightMedium);
  status_txt.Foreground(Brush(Classic().textMuted));
  status_txt.VerticalAlignment(MUX::VerticalAlignment::Center);

  pill_row.Children().Append(dot);
  pill_row.Children().Append(status_txt);
  pill.Child(pill_row);

  MUXC::TextBlock title;
  title.Name(L"PageTitleText");
  title.FontFamily(UiFont());
  title.FontSize(16.0);
  title.FontWeight(kWeightSemiBold);
  title.Foreground(Brush(Classic().textPrimary));
  title.VerticalAlignment(MUX::VerticalAlignment::Center);
  title.TextTrimming(MUX::TextTrimming::CharacterEllipsis);

  MUXC::Button more;
  more.Name(L"PeerMoreButton");
  more.Width(28.0);
  more.Height(28.0);
  more.Padding(MUX::Thickness{0, 0, 0, 0});
  more.CornerRadius(UniformRadius(6.0));
  more.VerticalAlignment(MUX::VerticalAlignment::Center);
  more.Visibility(MUX::Visibility::Collapsed);
  MUXC::FontIcon more_icon;
  more_icon.FontFamily(IconFont());
  more_icon.Glyph(L"\uE712");
  more_icon.FontSize(14.0);
  more_icon.Foreground(Brush(Classic().textSecondary));
  more.Content(more_icon);

  left.Children().Append(pill);
  left.Children().Append(title);
  left.Children().Append(more);
  drag.Children().Append(left);

  MUXC::StackPanel right;
  right.Orientation(MUXC::Orientation::Horizontal);
  right.VerticalAlignment(MUX::VerticalAlignment::Stretch);
  MUXC::Grid::SetColumn(right, 1);

  MUXC::StackPanel tools;
  tools.Name(L"ToolsHost");
  tools.Orientation(MUXC::Orientation::Horizontal);
  tools.VerticalAlignment(MUX::VerticalAlignment::Stretch);

  MUXC::Grid sep_slot;
  sep_slot.Width(8.0);
  MUXC::Border sep;
  sep.Width(1.0);
  sep.Height(20.0);
  sep.Background(Brush(kColorTopBarSep));
  sep.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  sep.VerticalAlignment(MUX::VerticalAlignment::Center);
  sep_slot.Children().Append(sep);

  MUXC::Button min_btn;
  min_btn.Name(L"MinimizeButton");
  min_btn.Width(48.0);
  min_btn.Height(47.0);
  min_btn.Padding(MUX::Thickness{0, 0, 0, 0});
  min_btn.CornerRadius(UniformRadius(0.0));
  MUXC::FontIcon min_icon;
  min_icon.FontFamily(IconFont());
  min_icon.Glyph(L"\uE921");
  min_icon.FontSize(10.0);
  min_btn.Content(min_icon);

  MUXC::Button close_btn;
  close_btn.Name(L"CloseButton");
  close_btn.Width(48.0);
  close_btn.Height(47.0);
  close_btn.Padding(MUX::Thickness{0, 0, 0, 0});
  close_btn.CornerRadius(UniformRadius(0.0));
  MUXC::FontIcon close_icon;
  close_icon.FontFamily(IconFont());
  close_icon.Glyph(L"\uE8BB");
  close_icon.FontSize(10.0);
  close_btn.Content(close_icon);

  right.Children().Append(tools);
  right.Children().Append(sep_slot);
  right.Children().Append(min_btn);
  right.Children().Append(close_btn);
  drag.Children().Append(right);
  root.Children().Append(drag);

  MUXC::Border dim;
  dim.Name(L"TopBarDimOverlay");
  dim.Background(Brush(WUI::Color{255, 0, 0, 0}));
  dim.Opacity(0.0);
  dim.Visibility(MUX::Visibility::Collapsed);
  root.Children().Append(dim);

  return root;
}

// PopulateMenuItems and ShowMenuFlyoutAt are defined in namespace md_winui_internal below.

// ---------------------------------------------------------------------------
// Sidebar rendering (banner, notice, collapsible sections & device/assist items)
// ---------------------------------------------------------------------------

MUXMedia::LinearGradientBrush MakeHorizontalGradient(WUI::Color start,
                                                     WUI::Color end) {
  MUXMedia::LinearGradientBrush grad;
  grad.StartPoint(winrt::Windows::Foundation::Point{0.0f, 0.5f});
  grad.EndPoint(winrt::Windows::Foundation::Point{1.0f, 0.5f});
  MUXMedia::GradientStop s0;
  s0.Color(start);
  s0.Offset(0.0);
  MUXMedia::GradientStop s1;
  s1.Color(end);
  s1.Offset(1.0);
  grad.GradientStops().Append(s0);
  grad.GradientStops().Append(s1);
  return grad;
}

MUX::UIElement BuildBannerCard(const MdJsonValue& banner) {
  // UU Windows 4.50 ControlledMessageCard (controlled_mini_bk_{normal,hover,clicked}.svg):
  // 228x88, radius 4, horizontal #318AFF -> #4D9AFF gradient, 1px #0F000000 normal border,
  // hover +10% white & 2px #0B66DD border, pressed +3% black & 2px #0B66DD border.
  auto grad = MakeHorizontalGradient(kColorControlledStart, kColorControlledEnd);
  auto grad_hover =
      MakeHorizontalGradient(kColorControlledHoverStart, kColorControlledHoverEnd);
  auto grad_pressed = MakeHorizontalGradient(kColorControlledPressedStart,
                                             kColorControlledPressedEnd);

  MUXC::Button btn;
  btn.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
  btn.HorizontalContentAlignment(MUX::HorizontalAlignment::Stretch);
  btn.VerticalContentAlignment(MUX::VerticalAlignment::Stretch);
  btn.Padding(MUX::Thickness{0, 0, 0, 0});
  btn.BorderThickness(MUX::Thickness{1, 1, 1, 1});
  btn.CornerRadius(UniformRadius(4.0));
  btn.Background(grad);
  auto normal_border = Brush(Classic().softBorder);
  auto hot_border = Brush(kColorControlledBlue);
  btn.BorderBrush(normal_border);
  auto res = btn.Resources();
  res.Insert(winrt::box_value(L"ButtonBackgroundPointerOver"), grad_hover);
  res.Insert(winrt::box_value(L"ButtonBackgroundPressed"), grad_pressed);
  res.Insert(winrt::box_value(L"ButtonBorderBrushPointerOver"), hot_border);
  res.Insert(winrt::box_value(L"ButtonBorderBrushPressed"), hot_border);

  SetTooltipIfNonEmpty(btn, banner.GetString("tooltip"));

  MUXC::Grid inner;
  inner.Height(86.0);

  // Subtle watermark monitor glyph on bottom-right (controlled_decorate white 0.15).
  MUXC::FontIcon watermark;
  watermark.FontFamily(IconFont());
  watermark.Glyph(MdMapSfSymbol("display"));
  watermark.FontSize(46.0);
  watermark.Foreground(Brush(WUI::Color{0x26, 0xFF, 0xFF, 0xFF}));
  watermark.HorizontalAlignment(MUX::HorizontalAlignment::Right);
  watermark.VerticalAlignment(MUX::VerticalAlignment::Bottom);
  watermark.Margin(MUX::Thickness{0, 0, 4, -8});
  watermark.IsHitTestVisible(false);
  inner.Children().Append(watermark);

  // Inner 1px ring shown on hover/press to achieve UU's 2px #0B66DD outline.
  MUXC::Border hot_ring;
  hot_ring.BorderBrush(hot_border);
  hot_ring.BorderThickness(MUX::Thickness{1, 1, 1, 1});
  hot_ring.CornerRadius(UniformRadius(3.0));
  hot_ring.Visibility(MUX::Visibility::Collapsed);
  hot_ring.IsHitTestVisible(false);
  inner.Children().Append(hot_ring);

  // Top-right expand icon.
  MUXC::FontIcon expand_icon;
  expand_icon.FontFamily(IconFont());
  expand_icon.Glyph(MdMapSfSymbol("arrow.up.left.and.arrow.down.right"));
  expand_icon.FontSize(12.0);
  expand_icon.Foreground(Brush(kColorWhite));
  expand_icon.HorizontalAlignment(MUX::HorizontalAlignment::Right);
  expand_icon.VerticalAlignment(MUX::VerticalAlignment::Top);
  expand_icon.Margin(MUX::Thickness{0, 10, 10, 0});
  expand_icon.IsHitTestVisible(false);
  inner.Children().Append(expand_icon);

  MUXC::StackPanel text_col;
  text_col.VerticalAlignment(MUX::VerticalAlignment::Center);
  text_col.Spacing(6.0);
  text_col.Margin(MUX::Thickness{14, 12, 30, 12});

  // UU Windows ControlledMessageCard (@0x408f5f0 & @0x408f650): 16px Bold / 12px.
  MUXC::TextBlock title;
  title.Text(Utf8ToWide(banner.GetString("title")));
  title.FontFamily(UiFont());
  title.FontSize(16.0);
  title.FontWeight(kWeightBold);
  title.Foreground(Brush(kColorWhite));
  title.TextTrimming(MUX::TextTrimming::CharacterEllipsis);

  MUXC::TextBlock subtitle;
  subtitle.Text(Utf8ToWide(banner.GetString("subtitle")));
  subtitle.FontFamily(UiFont());
  subtitle.FontSize(12.0);
  subtitle.Foreground(Brush(WUI::Color{0xEB, 0xFF, 0xFF, 0xFF}));
  subtitle.TextTrimming(MUX::TextTrimming::CharacterEllipsis);

  text_col.Children().Append(title);
  text_col.Children().Append(subtitle);
  inner.Children().Append(text_col);

  btn.Content(inner);
  auto weak_ring = winrt::make_weak(hot_ring);
  btn.PointerEntered([weak_ring](winrt::Windows::Foundation::IInspectable const&,
                                 MUXI::PointerRoutedEventArgs const&) {
    if (auto ring = weak_ring.get()) {
      ring.Visibility(MUX::Visibility::Visible);
    }
  });
  btn.PointerExited([weak_ring](winrt::Windows::Foundation::IInspectable const&,
                                MUXI::PointerRoutedEventArgs const&) {
    if (auto ring = weak_ring.get()) {
      ring.Visibility(MUX::Visibility::Collapsed);
    }
  });
  const auto revision = banner.GetInt("nativeCoreInputRevision");
  const bool rust = revision > 0 && banner.GetInt("nativeCoreRevision") == revision;
  const bool bootstrap = banner.GetBool("bootstrapIncoming");
  btn.Click([revision, rust, bootstrap](winrt::Windows::Foundation::IInspectable const&,
                             MUX::RoutedEventArgs const&) {
    if (bootstrap) {
      SendBootstrapIncomingAction(revision, "banner");
    } else if (revision > 0) {
      SendNativeCoreIncomingAction(revision, rust, "banner");
    } else {
      EmitShellEvent("banner");
    }
  });

  g_state.banner_button = btn;
  g_state.banner_title_text = title;
  g_state.banner_subtitle_text = subtitle;
  return btn;
}

MUX::UIElement BuildNoticeCard(const MdJsonValue& notice) {
  MUXC::Border card;
  card.Background(Brush(kColorNoticeBg));
  card.BorderBrush(Brush(kColorNoticeBorder));
  card.BorderThickness(MUX::Thickness{1, 1, 1, 1});
  card.CornerRadius(UniformRadius(8.0));
  card.Padding(MUX::Thickness{12, 11, 12, 10});

  MUXC::StackPanel col;
  col.Spacing(6.0);

  MUXC::StackPanel hdr;
  hdr.Orientation(MUXC::Orientation::Horizontal);
  hdr.Spacing(6.0);

  MUXC::FontIcon icon;
  icon.FontFamily(IconFont());
  icon.Glyph(MdMapSfSymbol("arrow.down.circle"));
  icon.FontSize(13.0);
  icon.Foreground(Brush(kColorNoticeIcon));
  icon.VerticalAlignment(MUX::VerticalAlignment::Center);

  MUXC::TextBlock title;
  title.Text(Utf8ToWide(notice.GetString("title")));
  title.FontFamily(UiFont());
  title.FontSize(13.0);
  title.FontWeight(kWeightSemiBold);
  title.Foreground(Brush(kColorNoticeTitle));
  title.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  title.VerticalAlignment(MUX::VerticalAlignment::Center);

  hdr.Children().Append(icon);
  hdr.Children().Append(title);
  col.Children().Append(hdr);

  MUXC::TextBlock body;
  body.Text(Utf8ToWide(notice.GetString("body")));
  body.FontFamily(UiFont());
  body.FontSize(11.5);
  body.Foreground(Brush(kColorNoticeBody));
  body.TextWrapping(MUX::TextWrapping::Wrap);
  col.Children().Append(body);

  bool busy = notice.GetBool("busy", false);
  MUXC::StackPanel actions;
  actions.Orientation(MUXC::Orientation::Horizontal);
  actions.Spacing(6.0);
  actions.Margin(MUX::Thickness{0, 3, 0, 0});

  auto make_btn = [&](std::string action_id, std::string label, bool primary) {
    MUXC::Button b;
    b.Height(26.0);
    b.Padding(MUX::Thickness{11, 0, 11, 0});
    b.CornerRadius(UniformRadius(13.0));
    b.IsEnabled(!busy);
    if (primary) {
      StyleFlatButton(b, kColorNoticeBtn, kColorNoticeBtnHover,
                      kColorNoticeBtnHover, kColorWhite, kColorWhite, kColorWhite);
    } else {
      StyleFlatButton(b, kColorTransparent, WUI::Color{0x14, 0, 0, 0},
                      WUI::Color{0x20, 0, 0, 0}, kColorNoticeBody,
                      kColorNoticeBody, kColorNoticeBody);
    }
    MUXC::TextBlock t;
    t.Text(Utf8ToWide(label));
    t.FontFamily(UiFont());
    t.FontSize(12.0);
    t.FontWeight(kWeightSemiBold);
    t.VerticalAlignment(MUX::VerticalAlignment::Center);
    b.Content(t);
    b.Click([action_id](winrt::Windows::Foundation::IInspectable const&,
                        MUX::RoutedEventArgs const&) {
      EmitShellEvent("notice", &action_id);
    });
    return b;
  };

  actions.Children().Append(
      make_btn("reload", notice.GetString("reload"), true));
  actions.Children().Append(make_btn("later", notice.GetString("later"), false));
  col.Children().Append(actions);
  card.Child(col);
  return card;
}

std::wstring_view SidebarSectionPath(std::string_view symbol) {
  // The two macOS section headers use SF Symbols. Use the corresponding
  // laptop/phone and two-person outlines from Flutter's Material Icons.
  if (symbol == "macbook.and.iphone") {  // devices, outlined
    return L"M4 6h18V4H4c-1.1 0-2 .9-2 2v11H0v3h14v-3H4V6zm19 2h-6c-.55 0-1 .45-1 1v10"
           L"c0 .55.45 1 1 1h6c.55 0 1-.45 1-1V9c0-.55-.45-1-1-1zm-1 9h-4v-7h4v7z";
  }
  if (symbol == "person.2") {  // people_outline
    return L"M9 13.75c-2.34 0-7 1.17-7 3.5V19h14v-1.75c0-2.33-4.66-3.5-7-3.5z"
           L"M4.34 17c.84-.58 2.87-1.25 4.66-1.25s3.82.67 4.66 1.25H4.34z"
           L"M9 12c1.93 0 3.5-1.57 3.5-3.5S10.93 5 9 5 5.5 6.57 5.5 8.5 7.07 12 9 12z"
           L"m0-5c.83 0 1.5.67 1.5 1.5S9.83 10 9 10s-1.5-.67-1.5-1.5S8.17 7 9 7z"
           L"m7.04 6.81c1.16.84 1.96 1.96 1.96 3.44V19h4v-1.75c0-2.02-3.5-3.17-5.96-3.44z"
           L"M15 12c1.93 0 3.5-1.57 3.5-3.5S16.93 5 15 5c-.54 0-1.04.13-1.5.35.63.89 1 1.98 1 3.15"
           L"s-.37 2.26-1 3.15c.46.22.96.35 1.5.35z";
  }
  return {};
}

MUXC::Viewbox MakeSidebarPathIcon(std::wstring_view data, WUI::Color color) {
  if (data.empty()) return nullptr;
  try {
    std::wstring xaml = L"<Path xmlns=\"http://schemas.microsoft.com/winfx/2006/xaml/presentation\" "
                        L"Width=\"24\" Height=\"24\" Stretch=\"None\" Data=\"";
    xaml.append(data);
    xaml += L"\"/>";
    auto path = MUXM::XamlReader::Load(xaml).as<MUXS::Path>();
    path.Fill(Brush(color));
    MUXC::Viewbox icon;
    icon.Width(16.0);
    icon.Height(16.0);
    icon.Child(path);
    return icon;
  } catch (const winrt::hresult_error&) {
    return nullptr;
  }
}

MUXC::Button BuildSectionHeaderRow(const MdJsonValue& section, bool first) {
  std::string section_id = section.GetString("id");
  bool open = section.GetBool("open", true);

  MUXC::Button btn;
  btn.Height(36.0);
  btn.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
  btn.HorizontalContentAlignment(MUX::HorizontalAlignment::Stretch);
  btn.VerticalContentAlignment(MUX::VerticalAlignment::Center);
  btn.Padding(MUX::Thickness{0, 0, 0, 0});
  btn.Margin(MUX::Thickness{0, first ? 2.0 : 12.0, 0, 2.0});
  btn.CornerRadius(UniformRadius(4.0));
  StyleFlatButton(btn, kColorTransparent, kColorTransparent, Classic().pressed,
                  Classic().textPrimary, Classic().textPrimary, Classic().textPrimary);

  MUXC::Grid row;
  MUXC::ColumnDefinition c_icon;
  c_icon.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
  MUXC::ColumnDefinition c_title;
  c_title.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  MUXC::ColumnDefinition c_chev;
  c_chev.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
  row.ColumnDefinitions().Append(c_icon);
  row.ColumnDefinitions().Append(c_title);
  row.ColumnDefinitions().Append(c_chev);

  const auto symbol = section.GetString("symbol");
  MUX::FrameworkElement icon = MakeSidebarPathIcon(SidebarSectionPath(symbol), Classic().textPrimary);
  if (!icon) {
    MUXC::FontIcon glyph;
    glyph.FontFamily(IconFont());
    glyph.Glyph(MdMapSfSymbol(symbol, section.GetString("fallback")));
    glyph.FontSize(16.0);
    glyph.Foreground(Brush(Classic().textPrimary));
    icon = glyph;
  }
  icon.Margin(MUX::Thickness{13, 0, 9, 0});
  icon.VerticalAlignment(MUX::VerticalAlignment::Center);
  MUXC::Grid::SetColumn(icon, 0);

  MUXC::TextBlock title;
  title.Text(Utf8ToWide(section.GetString("title")));
  title.FontFamily(UiFont());
  title.FontSize(14.0);
  title.FontWeight(kWeightMedium);
  title.Foreground(Brush(Classic().textPrimary));
  title.VerticalAlignment(MUX::VerticalAlignment::Center);
  title.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  MUXC::Grid::SetColumn(title, 1);

  MUXC::FontIcon chev;
  chev.FontFamily(IconFont());
  chev.Glyph(MdMapSfSymbol(open ? "chevron.up" : "chevron.down"));
  chev.FontSize(11.0);
  chev.Foreground(Brush(Classic().textSecondary));
  chev.Margin(MUX::Thickness{6, 0, 8, 0});
  chev.VerticalAlignment(MUX::VerticalAlignment::Center);
  MUXC::Grid::SetColumn(chev, 2);

  row.Children().Append(icon);
  row.Children().Append(title);
  row.Children().Append(chev);

  btn.Content(row);
  btn.Click([section_id](winrt::Windows::Foundation::IInspectable const& sender,
                         MUX::RoutedEventArgs const&) {
    const auto revision = winrt::unbox_value_or<int64_t>(
        sender.as<MUXC::Button>().Tag(), 0);
    if (revision) {
      SendNativeCoreAction(NativeCoreSurface::Devices, revision, section_id);
    } else {
      EmitShellEvent("toggle", &section_id);
    }
  });
  return btn;
}

MUX::FrameworkElement BuildSidebarItemIcon(const MdJsonValue& item,
                                           std::string_view kind,
                                           bool online) {
  std::string avatar_key = item.GetString("avatar");
  if (avatar_key.empty()) {
    avatar_key = item.GetString("image");
  }
  if (!avatar_key.empty()) {
    if (auto bmp = FindCachedImage(avatar_key)) {
      MUXS::Ellipse circle;
      circle.Width(20.0);
      circle.Height(20.0);
      MUXMedia::ImageBrush img_brush;
      img_brush.ImageSource(bmp);
      img_brush.Stretch(MUXMedia::Stretch::UniformToFill);
      circle.Fill(img_brush);
      circle.VerticalAlignment(MUX::VerticalAlignment::Center);
      return circle;
    }
  }

  MUXC::Grid slot;
  slot.Width(20.0);
  slot.Height(20.0);
  slot.VerticalAlignment(MUX::VerticalAlignment::Center);
  const auto symbol = item.GetString("symbol", "desktopcomputer");
  if (kind == "device") {
    MUXC::Border tile;
    tile.Width(18.0);
    tile.Height(18.0);
    tile.CornerRadius(UniformRadius(4.0));
    tile.Background(Brush(online ? kColorAccent : kColorOfflineTile));
    tile.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    tile.VerticalAlignment(MUX::VerticalAlignment::Center);
    tile.Child(MakePlatformGlyph(symbol, 12.0, kColorWhite));
    slot.Children().Append(tile);
  } else {
    const auto id = item.GetString("id");
    const auto name = kind == "grid" ? "lucide-layout-grid" :
        id == "assist" ? "lucide-screen-share" :
        id == "favorites" ? "lucide-bookmark" : "";
    if (auto icon = MakeSidebarPathIcon(OpenSessionPath(name), kColorAccent)) {
      icon.HorizontalAlignment(MUX::HorizontalAlignment::Center);
      icon.VerticalAlignment(MUX::VerticalAlignment::Center);
      slot.Children().Append(icon);
    } else {
      slot.Children().Append(MakePlatformGlyph(symbol, 14.0, kColorAccent));
    }
  }
  return slot;
}

MUX::FrameworkElement BuildControlledBadge(int64_t count,
                                           std::string_view tooltip) {
  // UU Windows 4.50 device/devicelist/controlled_cnt_1.svg:
  // 26x16 outlined tag, radius 4 (rx=3.5 stroke), white 30% fill, 1px #0B66DD border/fg.
  MUXC::Border badge;
  badge.MinWidth(26.0);
  badge.Height(16.0);
  badge.Padding(MUX::Thickness{4, 0, 4, 0});
  badge.CornerRadius(UniformRadius(4.0));
  badge.Background(Brush(kColorControlledBadgeBg));
  badge.BorderBrush(Brush(kColorControlledBlue));
  badge.BorderThickness(MUX::Thickness{1, 1, 1, 1});
  badge.VerticalAlignment(MUX::VerticalAlignment::Center);
  badge.Margin(MUX::Thickness{6, 0, 0, 0});
  SetTooltipIfNonEmpty(badge, tooltip);

  MUXC::StackPanel row;
  row.Orientation(MUXC::Orientation::Horizontal);
  row.Spacing(3.0);
  row.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  row.VerticalAlignment(MUX::VerticalAlignment::Center);

  MUXC::FontIcon icon;
  icon.FontFamily(IconFont());
  icon.Glyph(MdMapSfSymbol("rectangle.on.rectangle"));
  icon.FontSize(9.5);
  icon.Foreground(Brush(kColorControlledBlue));
  icon.VerticalAlignment(MUX::VerticalAlignment::Center);

  MUXC::TextBlock text;
  text.Text(std::to_wstring(count));
  text.FontFamily(UiFont());
  text.FontSize(11.0);
  text.FontWeight(kWeightSemiBold);
  text.Foreground(Brush(kColorControlledBlue));
  text.VerticalAlignment(MUX::VerticalAlignment::Center);

  row.Children().Append(icon);
  row.Children().Append(text);
  badge.Child(row);
  return badge;
}

MUXC::Button BuildSidebarItemRow(const MdJsonValue& item) {
  std::string item_id = item.GetString("id");
  std::string kind = item.GetString("kind", "device");
  bool selected = item.GetBool("selected", false);
  bool online = item.GetBool("online", false);
  bool dimmed = item.GetBool("dim", false);
  int64_t badge_count = item.GetInt("badge", 0);

  MUXC::Button btn;
  btn.Height(36.0);
  btn.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
  btn.HorizontalContentAlignment(MUX::HorizontalAlignment::Stretch);
  btn.VerticalContentAlignment(MUX::VerticalAlignment::Center);
  btn.Padding(MUX::Thickness{0, 0, 8, 0});
  btn.Margin(MUX::Thickness{0, 2, 0, 2});
  btn.CornerRadius(UniformRadius(4.0));
  StyleFlatButton(btn, selected ? Classic().selected : kColorTransparent,
                  selected ? Classic().selected : kColorTransparent, Classic().pressed,
                  Classic().textPrimary, Classic().textPrimary, Classic().textPrimary);
  SetTooltipIfNonEmpty(btn, item.GetString("tooltip"));

  // UU Windows layout: 38px lead slot (3x16 blue selection marker at left,
  // 6x6 green online dot at x=22), 20px icon, 14px gap, label, optional badge.
  MUXC::Grid row;
  MUXC::ColumnDefinition c_lead;
  c_lead.Width(MUX::GridLength{38.0, MUX::GridUnitType::Pixel});
  MUXC::ColumnDefinition c_icon;
  c_icon.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
  MUXC::ColumnDefinition c_label;
  c_label.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  MUXC::ColumnDefinition c_badge;
  c_badge.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
  row.ColumnDefinitions().Append(c_lead);
  row.ColumnDefinitions().Append(c_icon);
  row.ColumnDefinitions().Append(c_label);
  row.ColumnDefinitions().Append(c_badge);

  MUXC::Grid lead;
  lead.Width(38.0);
  lead.Height(36.0);
  MUXC::Grid::SetColumn(lead, 0);

  MUXC::Border pill;
  pill.Width(3.0);
  pill.Height(16.0);
  pill.CornerRadius(UniformRadius(1.5));
  pill.Background(Brush(kColorAccent));
  pill.HorizontalAlignment(MUX::HorizontalAlignment::Left);
  pill.VerticalAlignment(MUX::VerticalAlignment::Center);
  pill.Visibility(selected ? MUX::Visibility::Visible : MUX::Visibility::Collapsed);
  lead.Children().Append(pill);
  if (kind == "device" && online) {
    MUXS::Ellipse dot;
    dot.Width(6.0);
    dot.Height(6.0);
    dot.Fill(Brush(kColorOnline));
    dot.HorizontalAlignment(MUX::HorizontalAlignment::Left);
    dot.VerticalAlignment(MUX::VerticalAlignment::Center);
    dot.Margin(MUX::Thickness{22, 0, 0, 0});
    lead.Children().Append(dot);
  }
  row.Children().Append(lead);

  MUX::FrameworkElement icon_el = BuildSidebarItemIcon(item, kind, online);
  MUXC::Grid::SetColumn(icon_el, 1);
  row.Children().Append(icon_el);

  MUXC::TextBlock label;
  label.Text(Utf8ToWide(item.GetString("label")));
  label.FontFamily(UiFont());
  label.FontSize(14.0);
  label.FontWeight(kWeightMedium);
  label.Foreground(Brush(dimmed ? Classic().textMuted : Classic().textPrimary));
  label.Margin(MUX::Thickness{14, 0, 0, 0});
  label.VerticalAlignment(MUX::VerticalAlignment::Center);
  label.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  MUXC::Grid::SetColumn(label, 2);
  row.Children().Append(label);

  if (badge_count > 0) {
    MUX::FrameworkElement badge_el =
        BuildControlledBadge(badge_count, item.GetString("badgeTooltip"));
    MUXC::Grid::SetColumn(badge_el, 3);
    row.Children().Append(badge_el);
  }

  btn.Content(row);
  const auto surface = kind == "tile" ? NativeCoreSurface::Assist
                                      : NativeCoreSurface::Devices;
  btn.Click([item_id, surface](
                winrt::Windows::Foundation::IInspectable const& sender,
                MUX::RoutedEventArgs const&) {
    const auto revision = winrt::unbox_value_or<int64_t>(
        sender.as<MUXC::Button>().Tag(), 0);
    if (revision) {
      SendNativeCoreAction(surface, revision, item_id);
    } else {
      EmitShellEvent("nav", &item_id);
    }
  });
  return btn;
}

void UpdateSidebarItemSelection(MUXC::Button const& btn, bool selected) {
  auto normal = btn.Background().as<MUXMedia::SolidColorBrush>();
  const auto color = selected ? Classic().selected : kColorTransparent;
  if (normal.Color() == color) return;

  normal.Color(color);
  btn.Resources().Lookup(winrt::box_value(L"ButtonBackgroundPointerOver"))
      .as<MUXMedia::SolidColorBrush>().Color(color);
  auto row = btn.Content().as<MUXC::Grid>();
  auto lead = row.Children().GetAt(0).as<MUXC::Grid>();
  lead.Children().GetAt(0).Visibility(
      selected ? MUX::Visibility::Visible : MUX::Visibility::Collapsed);
}

// UU Windows: 设置 is pinned under the device list, below a full-width
// 1 px rule, drawn like a section header (16 px icon 13 in, label 9 after,
// 14 px medium) without a chevron. Mirrors the Flutter sidebar footer.
MUXC::StackPanel BuildSettingsFooter() {
  MUXC::StackPanel footer;
  footer.Visibility(MUX::Visibility::Collapsed);
  MUXC::Border rule;
  rule.Height(1.0);
  rule.Background(Brush(WUI::Color{255, 0xE1, 0xE4, 0xE8}));
  footer.Children().Append(rule);
  return footer;
}

MUX::UIElement BuildSettingsButton(const MdJsonValue& settings) {
  const bool selected = settings.GetBool("selected", false);
  MUXC::Button btn;
  btn.Height(36.0);
  btn.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
  btn.HorizontalContentAlignment(MUX::HorizontalAlignment::Stretch);
  btn.VerticalContentAlignment(MUX::VerticalAlignment::Center);
  btn.Padding(MUX::Thickness{0, 0, 0, 0});
  btn.Margin(MUX::Thickness{3, 10, 6, 8});
  btn.CornerRadius(UniformRadius(4.0));
  StyleFlatButton(btn, selected ? Classic().selected : kColorTransparent,
                  selected ? Classic().selected : kColorTransparent, Classic().pressed,
                  Classic().textPrimary, Classic().textPrimary, Classic().textPrimary);

  MUXC::StackPanel row;
  row.Orientation(MUXC::Orientation::Horizontal);
  MUXC::FontIcon icon;
  icon.FontFamily(IconFont());
  icon.Glyph(MdMapSfSymbol("gearshape"));
  icon.FontSize(16.0);
  icon.Foreground(Brush(Classic().textPrimary));
  icon.Margin(MUX::Thickness{13, 0, 9, 0});
  icon.VerticalAlignment(MUX::VerticalAlignment::Center);
  MUXC::TextBlock title;
  title.Text(Utf8ToWide(settings.GetString("label")));
  title.FontFamily(UiFont());
  title.FontSize(14.0);
  title.FontWeight(kWeightMedium);
  title.Foreground(Brush(Classic().textPrimary));
  title.VerticalAlignment(MUX::VerticalAlignment::Center);
  title.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  row.Children().Append(icon);
  row.Children().Append(title);
  btn.Content(row);
  btn.Click([](winrt::Windows::Foundation::IInspectable const&,
               MUX::RoutedEventArgs const&) {
    const std::string id = "settings";
    EmitShellEvent("nav", &id);
  });
  return btn;
}

void UpdateSettingsFooter(const MdJsonValue& settings) {
  if (!g_state.settings_footer) return;
  if (!g_state.last_settings.IsNull() && settings == g_state.last_settings) {
    return;
  }
  g_state.last_settings = settings;
  auto children = g_state.settings_footer.Children();
  while (children.Size() > 1) children.RemoveAtEnd();
  if (!settings.IsObject()) {
    g_state.settings_footer.Visibility(MUX::Visibility::Collapsed);
    return;
  }
  children.Append(BuildSettingsButton(settings));
  g_state.settings_footer.Visibility(MUX::Visibility::Visible);
}

void UpdateSidebar(const MdJsonValue& state) {
  if (!g_state.cards_host || !g_state.sections_host) {
    return;
  }

  const MdJsonValue empty;
  auto get = [&](std::string_view key) -> const MdJsonValue& {
    if (const auto* value = state.Find(key)) return *value;
    return empty;
  };
  const auto& banner = get("banner");
  const auto& notice = get("notice");
  const bool incoming_banner_only = state.Find("nativeCoreIncoming") &&
      state.Find("full") && !state.Find("sections");
  if (!incoming_banner_only) UpdateSettingsFooter(get("settings"));
  if (g_state.last_sections.IsNull() ||
      !(banner == g_state.last_banner && notice == g_state.last_notice)) {
    if (banner.IsObject() && g_state.last_banner.IsObject() &&
        notice == g_state.last_notice && g_state.banner_button &&
        banner.GetInt("nativeCoreInputRevision") ==
            g_state.last_banner.GetInt("nativeCoreInputRevision") &&
        banner.GetInt("nativeCoreRevision") ==
            g_state.last_banner.GetInt("nativeCoreRevision") &&
        banner.GetBool("bootstrapIncoming") == g_state.last_banner.GetBool("bootstrapIncoming") &&
        g_state.banner_title_text && g_state.banner_subtitle_text) {
      g_state.banner_title_text.Text(Utf8ToWide(banner.GetString("title")));
      g_state.banner_subtitle_text.Text(
          Utf8ToWide(banner.GetString("subtitle")));
      SetTooltipIfNonEmpty(g_state.banner_button, banner.GetString("tooltip"));
    } else {
      g_state.banner_button = nullptr;
      g_state.banner_title_text = nullptr;
      g_state.banner_subtitle_text = nullptr;
      auto cards = g_state.cards_host.Children();
      cards.Clear();
      if (banner.IsObject()) cards.Append(BuildBannerCard(banner));
      if (notice.IsObject()) cards.Append(BuildNoticeCard(notice));
      g_state.cards_host.Visibility(cards.Size() ? MUX::Visibility::Visible
                                                 : MUX::Visibility::Collapsed);
    }
    g_state.last_banner = banner;
    g_state.last_notice = notice;
  }

  if (incoming_banner_only) return;
  const auto& sections = get("sections");
  if (sections == g_state.last_sections) return;
  auto children = g_state.sections_host.Children();
  decltype(g_state.sidebar_rows) next;
  uint32_t index = 0;
  auto add = [&](std::string key, MdJsonValue data, auto build, bool item = false) {
    const auto revision = HasNativeCore() ? data.GetInt("nativeCoreRevision") : 0;
    const bool selected = item && data.GetBool("selected");
    // Keep the button's pointer and focus state across action and selection updates.
    data.object_val.erase("nativeCoreRevision");
    if (item) data.object_val.erase("selected");
    auto old = g_state.sidebar_rows.find(key);
    MUXC::Button element{nullptr};
    const bool reuse = old != g_state.sidebar_rows.end() &&
                       old->second.data == data && next.find(key) == next.end();
    if (reuse) {
      element = old->second.element;
      if (item) UpdateSidebarItemSelection(element, selected);
    } else {
      element = build();
    }
    if (revision != winrt::unbox_value_or<int64_t>(element.Tag(), 0)) {
      element.Tag(revision ? winrt::box_value(revision) : nullptr);
    }
    if (index >= children.Size() || children.GetAt(index) != element) {
      uint32_t old_index = 0;
      if (reuse && children.IndexOf(element, old_index)) {
        children.RemoveAt(old_index);
      }
      if (old != g_state.sidebar_rows.end() && element != old->second.element &&
          index < children.Size() && children.GetAt(index) == old->second.element) {
        children.SetAt(index, element);
      } else {
        children.InsertAt(index, element);
      }
    }
    next.insert_or_assign(std::move(key),
                          WinuiState::SidebarRow{std::move(data), element});
    ++index;
  };

  bool first = true;
  for (const auto& sec : sections.array_val) {
    if (!sec.IsObject()) continue;
    const std::string key = sec.GetString("id");
    MdJsonValue header;
    header.type = MdJsonValue::Type::kObject;
    for (const auto& field : sec.object_val) {
      if (field.first != "items") header.object_val.insert(field);
    }
    add((first ? "first:" : "header:") + key, std::move(header),
        [&]() { return BuildSectionHeaderRow(sec, first); });
    first = false;
    const auto* items = sec.Find("items");
    if (!sec.GetBool("open", true) || !items || !items->IsArray()) continue;
    for (const auto& item : items->array_val) {
      if (!item.IsObject()) continue;
      add("row:" + key + ":" + item.GetString("id"), item,
          [&]() { return BuildSidebarItemRow(item); }, true);
    }
  }
  while (children.Size() > index) children.RemoveAtEnd();
  g_state.sidebar_rows = std::move(next);
  g_state.last_sections = sections;
}

// ---------------------------------------------------------------------------
// TopBar rendering (status pill, title, peer menu, tool buttons, caption btns)
// ---------------------------------------------------------------------------

void RebuildTopBarTools(const MdJsonValue& tools) {
  if (!g_state.tools_host) {
    return;
  }
  g_state.tools_host.Children().Clear();
  if (!tools.IsArray()) {
    return;
  }

  for (const auto& tool : tools.array_val) {
    if (!tool.IsObject()) {
      continue;
    }
    std::string tool_id = tool.GetString("id");
    const auto revision = tool.GetInt("nativeCoreRevision");
    std::string symbol = tool.GetString("symbol", "circle");
    std::string fallback = tool.GetString("fallback");
    std::string tooltip = tool.GetString("tooltip");
    bool has_badge = tool.GetBool("badge", false);
    const MdJsonValue* menu_ptr = tool.Find("menu");
    MdJsonValue menu_copy =
        (menu_ptr && menu_ptr->IsArray()) ? *menu_ptr : MdJsonValue{};

    // UU Windows titlebar buttons are 48x48 flat targets.
    MUXC::Button btn;
    btn.Width(48.0);
    btn.Height(47.0);
    btn.Padding(MUX::Thickness{0, 0, 0, 0});
    btn.CornerRadius(UniformRadius(0.0));
    btn.VerticalAlignment(MUX::VerticalAlignment::Stretch);
    StyleFlatButton(btn, kColorTransparent, kColorCaptionHover,
                    kColorCaptionPressed, Classic().textPrimary, Classic().textPrimary,
                    Classic().textPrimary);
    SetTooltipIfNonEmpty(btn, tooltip);

    MUXC::Grid inner;
    inner.Width(48.0);
    inner.Height(47.0);

    // Render circular avatar if available via shellImage (explicit key or "avatar"
    // slot for the signed-in account button).
    MUXImaging::BitmapImage avatar_bmp{nullptr};
    std::string img_key = tool.GetString("avatar");
    if (img_key.empty()) {
      img_key = tool.GetString("image");
    }
    if (!img_key.empty()) {
      avatar_bmp = FindCachedImage(img_key);
    } else if (tool_id == "account" && !tool.Find("avatar")) {
      avatar_bmp = FindCachedImage("avatar");
    }

    if (avatar_bmp) {
      MUXS::Ellipse circle;
      circle.Width(22.0);
      circle.Height(22.0);
      circle.HorizontalAlignment(MUX::HorizontalAlignment::Center);
      circle.VerticalAlignment(MUX::VerticalAlignment::Center);
      MUXMedia::ImageBrush img_brush;
      img_brush.ImageSource(avatar_bmp);
      img_brush.Stretch(MUXMedia::Stretch::UniformToFill);
      circle.Fill(img_brush);
      inner.Children().Append(circle);
    } else {
      MUXC::FontIcon icon;
      icon.FontFamily(IconFont());
      icon.Glyph(MdMapSfSymbol(symbol, fallback));
      icon.FontSize(16.0);
      icon.Foreground(Brush(Classic().textPrimary));
      icon.HorizontalAlignment(MUX::HorizontalAlignment::Center);
      icon.VerticalAlignment(MUX::VerticalAlignment::Center);
      inner.Children().Append(icon);
    }

    if (has_badge) {
      MUXS::Ellipse dot;
      dot.Width(7.0);
      dot.Height(7.0);
      dot.Fill(Brush(kColorDanger));
      dot.HorizontalAlignment(MUX::HorizontalAlignment::Right);
      dot.VerticalAlignment(MUX::VerticalAlignment::Top);
      dot.Margin(MUX::Thickness{0, 12, 12, 0});
      inner.Children().Append(dot);
    }

    btn.Content(inner);

    if (menu_copy.IsArray() && !menu_copy.array_val.empty()) {
      btn.Click([tool_id, menu_copy, revision](
                    winrt::Windows::Foundation::IInspectable const& sender,
                    MUX::RoutedEventArgs const&) {
        if (auto anchor = sender.try_as<MUX::FrameworkElement>()) {
          ShowMenuFlyoutAt(
              anchor, menu_copy, MUXCP::FlyoutPlacementMode::BottomEdgeAlignedRight,
              [tool_id, revision](int64_t chosen_id) {
                DispatchTopBarAction(revision, tool_id, &chosen_id);
              });
        }
      });
    } else {
      btn.Click([tool_id, revision](winrt::Windows::Foundation::IInspectable const&,
                          MUX::RoutedEventArgs const&) {
        DispatchTopBarAction(revision, tool_id);
      });
    }

    g_state.tools_host.Children().Append(btn);
  }
}

void UpdateTopBar(const MdJsonValue& state) {
  const MdJsonValue* page = state.Find("page");
  // UU Windows places the device status pill, title and ⋮ inside DevicePage
  // (MdPeerHeader) while keeping the top bar left side clean.
  bool is_device_page =
      page && page->IsObject() && page->GetString("kind") == "device";

  std::string sig = is_device_page ? "1|" : "0|";
  if (const MdJsonValue* bar = state.Find("bar")) {
    sig += MdJsonStringify(*bar);
  }
  if (const auto* tools = state.Find("tools"); tools && tools->IsArray()) {
    if (!(*tools == g_state.last_tools)) {
      RebuildTopBarTools(*tools);
      g_state.last_tools = *tools;
    }
  } else if (!g_state.last_tools.IsNull()) {
    RebuildTopBarTools(MdJsonValue{});
    g_state.last_tools.Clear();
  }
  const MdJsonValue* bar = state.Find("bar");
  g_state.top_bar_revision = bar ? bar->GetInt("nativeCoreRevision") : 0;
  if (sig == g_state.last_topbar_sig) {
    return;
  }
  g_state.last_topbar_sig = std::move(sig);

  if (bar && bar->IsObject()) {
    for (const auto& [button, key] : {
             std::pair{g_state.min_button, "minimize"},
             std::pair{g_state.close_button, "close"}}) {
      if (!button) continue;
      const auto label = bar->GetString(key);
      if (!label.empty()) {
        SetTooltipIfNonEmpty(button, label);
        winrt::Microsoft::UI::Xaml::Automation::AutomationProperties::SetName(
            button, Utf8ToWide(label));
      }
    }
  }
  if (bar && bar->IsObject() && !is_device_page) {
    const MdJsonValue* status = bar->Find("status");
    bool has_status = status && status->IsString() && !status->string_val.empty();
    if (g_state.status_pill) {
      g_state.status_pill.Visibility(has_status ? MUX::Visibility::Visible
                                                : MUX::Visibility::Collapsed);
      if (has_status) {
        bool online = (status->string_val == "online");
        g_state.status_pill.Background(
            Brush(online ? kColorPillDark : Classic().pillGrey));
        if (g_state.status_dot) {
          g_state.status_dot.Visibility(online ? MUX::Visibility::Visible
                                               : MUX::Visibility::Collapsed);
        }
        if (g_state.status_text) {
          g_state.status_text.Text(Utf8ToWide(bar->GetString("statusText")));
          g_state.status_text.Foreground(
              Brush(online ? kColorWhite : Classic().textMuted));
        }
      }
    }

    if (g_state.page_title_text) {
      g_state.page_title_text.Text(Utf8ToWide(bar->GetString("title")));
      bool dimmed = bar->GetBool("dim", false);
      g_state.page_title_text.Foreground(
          Brush(dimmed ? Classic().textSecondary : Classic().textPrimary));
    }

    const MdJsonValue* peer_menu = bar->Find("peerMenu");
    bool has_peer_menu =
        peer_menu && peer_menu->IsArray() && !peer_menu->array_val.empty();
    g_state.last_peer_menu = has_peer_menu ? *peer_menu : MdJsonValue{};
    if (g_state.peer_more_button) {
      g_state.peer_more_button.Visibility(
          has_peer_menu ? MUX::Visibility::Visible : MUX::Visibility::Collapsed);
      SetTooltipIfNonEmpty(g_state.peer_more_button,
                           bar->GetString("peerMenuTooltip"));
    }
  } else {
    if (g_state.status_pill) {
      g_state.status_pill.Visibility(MUX::Visibility::Collapsed);
    }
    if (g_state.page_title_text) {
      g_state.page_title_text.Text(L"");
    }
    g_state.last_peer_menu = MdJsonValue{};
    if (g_state.peer_more_button) {
      g_state.peer_more_button.Visibility(MUX::Visibility::Collapsed);
    }
  }
}

// Only replay the chrome model. Do not restart sessions, reissue commands
// or reattach the island when the system appearance changes.
void RefreshClassicChrome() {
  const auto& c = Classic();
  if (!g_state.topbar_root || !g_state.sidebar_root) return;
  g_state.sidebar_root.Background(Brush(g_state.mica_sidebar ? kColorTransparent : c.chrome));
  g_state.topbar_root.Background(Brush(g_state.mica_topbar ? kColorTransparent : c.chrome));
  g_state.sidebar_root.BorderBrush(Brush(c.chromeLine));
  g_state.topbar_root.BorderBrush(Brush(c.chromeLine));
  if (g_state.brand_title_text) g_state.brand_title_text.Foreground(Brush(c.textPrimary));
  if (g_state.page_title_text) g_state.page_title_text.Foreground(Brush(c.textPrimary));
  if (g_state.peer_more_button) {
    StyleFlatButton(g_state.peer_more_button, kColorTransparent, c.hover,
                    c.pressed, c.textSecondary, c.textPrimary, c.textPrimary);
    if (auto icon = g_state.peer_more_button.Content().try_as<MUXC::FontIcon>()) {
      icon.Foreground(Brush(c.textSecondary));
    }
  }
  const auto caption = IsDarkAppearance() ? c.textPrimary : kColorCaptionFg;
  StyleFlatButton(g_state.min_button, kColorTransparent, c.hover, c.pressed,
                  caption, caption, caption);
  StyleFlatButton(g_state.close_button, kColorTransparent, kColorCloseHover,
                  kColorClosePressed, caption, kColorWhite, kColorWhite);
  if (g_state.last_tools.IsArray()) RebuildTopBarTools(g_state.last_tools);
  if (g_state.last_sections.IsArray()) {
    MdJsonValue state;
    state.type = MdJsonValue::Type::kObject;
    state.object_val["sections"] = g_state.last_sections;
    state.object_val["settings"] = g_state.last_settings;
    state.object_val["banner"] = g_state.last_banner;
    state.object_val["notice"] = g_state.last_notice;
    g_state.sidebar_rows.clear();
    g_state.last_sections.Clear();
    g_state.last_settings.Clear();
    UpdateSidebar(state);
  }
}

bool GalleryCommandAvailable() {
  return g_state.gallery_header && g_state.hide_flutter && !IsShellBlocked() &&
         IsWindowVisible(g_state.host_hwnd);
}

void ShowGalleryAccountMenu(const MUX::FrameworkElement& anchor) {
  if (!GalleryCommandAvailable()) return;
  MUXC::MenuFlyout flyout;
  flyout.Placement(MUXCP::FlyoutPlacementMode::BottomEdgeAlignedRight);
  flyout.ShouldConstrainToRootBounds(false);
  for (const auto& tool : g_state.last_tools.array_val) {
    const auto id = tool.GetString("id");
    const auto label = tool.GetString("tooltip");
    if (id.empty() || label.empty()) continue;
    const auto revision = tool.GetInt("nativeCoreRevision");
    if (const auto* menu = tool.Find("menu"); menu && !menu->array_val.empty()) {
      MUXC::MenuFlyoutSubItem sub;
      sub.Text(Utf8ToWide(label));
      PopulateMenuItems(sub.Items(), *menu, [id, revision](int64_t choice) {
        if (GalleryCommandAvailable()) DispatchTopBarAction(revision, id, &choice);
      });
      flyout.Items().Append(sub);
    } else {
      MUXC::MenuFlyoutItem item;
      item.Text(Utf8ToWide(label));
      item.Click([id, revision](auto const&, auto const&) {
        if (GalleryCommandAvailable()) DispatchTopBarAction(revision, id);
      });
      flyout.Items().Append(item);
    }
  }
  if (!g_state.last_settings.IsNull()) {
    const std::string id = "settings";
    MUXC::MenuFlyoutItem settings;
    settings.Text(Utf8ToWide(g_state.last_settings.GetString("label")));
    settings.Click([id](auto const&, auto const&) {
      if (GalleryCommandAvailable()) EmitShellEvent("nav", &id);
    });
    flyout.Items().Append(settings);
  }
  if (flyout.Items().Size()) flyout.ShowAt(anchor);
}

MUXC::Grid BuildDeviceGalleryHeader(std::string_view kind, bool chinese,
                                   const MdJsonValue* bar, bool port_forward_available) {
  const auto& palette = GalleryColors();
  MUXC::Grid header;
  header.Name(L"DeviceGalleryHeader");
  header.Background(Brush(palette.background));
  header.Padding(MUX::Thickness{22.5, 0, 28, 0});
  for (const auto unit : {MUX::GridUnitType::Auto, MUX::GridUnitType::Star,
                         MUX::GridUnitType::Auto}) {
    MUXC::ColumnDefinition col;
    col.Width({1, unit});
    header.ColumnDefinitions().Append(col);
  }

  MUXC::StackPanel left;
  left.Orientation(MUXC::Orientation::Horizontal);
  left.VerticalAlignment(MUX::VerticalAlignment::Center);
  MUXC::StackPanel caption;
  caption.Orientation(MUXC::Orientation::Horizontal);
  const auto add_caption = [&](std::string_view label, WUI::Color color, WPARAM command) {
    auto button = MakeGalleryButton("", 30, kColorTransparent, 7);
    button.Width(18);
    button.Padding(MUX::Thickness{0, 0, 0, 0});
    MUXS::Ellipse dot;
    dot.Width(11);
    dot.Height(11);
    dot.Fill(Brush(color));
    button.Content(dot);
    SetGalleryButtonLabel(button, label);
    button.Click([command](auto const&, auto const&) {
      if (!GalleryCommandAvailable()) return;
      const auto host = g_state.host_hwnd;
      if (command == SC_CLOSE) {
        PostMessageW(host, WM_CLOSE, 0, 0);
      } else {
        PostMessageW(host, WM_SYSCOMMAND,
                     command == SC_MAXIMIZE && IsZoomed(host) ? SC_RESTORE : command, 0);
      }
    });
    caption.Children().Append(button);
  };
  add_caption(bar ? bar->GetString("close", chinese ? "关闭" : "Close")
                  : (chinese ? "关闭" : "Close"),
              WUI::Color{255, 0xff, 0x5f, 0x57}, SC_CLOSE);
  add_caption(bar ? bar->GetString("minimize", chinese ? "最小化" : "Minimize")
                  : (chinese ? "最小化" : "Minimize"),
              WUI::Color{255, 0xfe, 0xbc, 0x2e}, SC_MINIMIZE);
  add_caption(chinese ? "最大化或还原" : "Maximize or restore",
              WUI::Color{255, 0x28, 0xc8, 0x40}, SC_MAXIMIZE);
  left.Children().Append(caption);

  MUXC::TextBlock brand;
  brand.Text(Utf8ToWide(g_state.brand_name));
  brand.FontFamily(UiFont());
  brand.FontSize(16);
  brand.FontWeight(kWeightBold);
  brand.Foreground(Brush(palette.ink));
  brand.VerticalAlignment(MUX::VerticalAlignment::Center);
  brand.Margin(MUX::Thickness{26, 0, 44, 0});
  left.Children().Append(brand);

  MUXC::StackPanel tabs;
  tabs.Orientation(MUXC::Orientation::Horizontal);
  tabs.Padding(MUX::Thickness{3, 3, 3, 3});
  tabs.CornerRadius(UniformRadius(10));
  tabs.Background(Brush(palette.surface));
  const auto add_tab = [&](std::string_view label, std::string id, bool selected = false) {
    auto tab = MakeGalleryButton(label, 32, selected ? palette.card : kColorTransparent);
    tab.Padding(MUX::Thickness{16, 0, 16, 0});
    tab.FontWeight(selected ? kWeightBold : kWeightNormal);
    tab.Foreground(Brush(selected ? palette.ink : palette.muted));
    tab.IsEnabled(!id.empty());
    if (selected) {
      MUX::Automation::AutomationProperties::SetItemStatus(
          tab, chinese ? L"已选中" : L"Selected");
    } else if (!id.empty()) {
      tab.Click([id = std::move(id)](auto const&, auto const&) {
        if (GalleryCommandAvailable()) EmitShellEvent("nav", &id);
      });
    }
    tabs.Children().Append(tab);
  };
  add_tab(chinese ? "我的设备" : "My devices", "all", kind == "allDevices");
  add_tab(chinese ? "远程协助" : "Remote assistance", "assist", kind == "assist");
  add_tab(chinese ? "收藏" : "Favorites", "favorites", kind == "favorites");
  add_tab(chinese ? "端口映射" : "Port forwarding",
          port_forward_available ? "portForward" : "", kind == "portForward");
  left.Children().Append(tabs);
  header.Children().Append(left);

  MUXC::Grid right;
  right.Height(36);
  right.Margin(MUX::Thickness{20, 0, 20, 0});
  right.VerticalAlignment(MUX::VerticalAlignment::Center);
  MUXC::Grid field_host;
  field_host.Width(250);
  field_host.HorizontalAlignment(MUX::HorizontalAlignment::Right);
  right.Children().Append(field_host);
  right.SizeChanged([field_host](auto const&, const MUX::SizeChangedEventArgs& args) {
    field_host.Width(std::min(250.0, static_cast<double>(args.NewSize().Width)));
  });
  MUXC::TextBox field;
  g_state.gallery_connect = field;
  field.Name(L"DeviceGalleryConnect");
  field.FontFamily(UiFont());
  field.FontSize(14);
  field.Height(36);
  field.MinWidth(0);
  field.MinHeight(0);
  field.Padding(MUX::Thickness{34, 5, 8, 3});
  field.CornerRadius(UniformRadius(10));
  field.VerticalContentAlignment(MUX::VerticalAlignment::Center);
  field.BorderThickness(MUX::Thickness{1, 1, 1, 1});
  ApplyGalleryTextBoxPalette(field);
  const auto placeholder = chinese ? L"输入设备 ID，回车连接" : L"Enter a device ID to connect";
  field.PlaceholderText(placeholder);
  MUX::Automation::AutomationProperties::SetName(field, placeholder);
  field.KeyDown([](auto const& sender, MUXI::KeyRoutedEventArgs const& args) {
    if (args.Key() != winrt::Windows::System::VirtualKey::Enter) return;
    args.Handled(true);
    if (!GalleryCommandAvailable()) return;
    const auto text = sender.template as<MUXC::TextBox>().Text();
    BeginDeviceGalleryAssist(WideToUtf8(std::wstring_view(text)));
  });
  field_host.Children().Append(field);
  auto search = MakeGalleryIcon(15,
      L"M11.25 6.875a4.375 4.375 0 1 1 -8.75 0a4.375 4.375 0 1 1 8.75 0"
      L"M12.5 12.5L10 10", palette.muted, 1.25);
  search.HorizontalAlignment(MUX::HorizontalAlignment::Left);
  search.Margin(MUX::Thickness{13, 0, 0, 0});
  search.IsHitTestVisible(false);
  field_host.Children().Append(search);
  MUXC::Grid::SetColumn(right, 1);
  header.Children().Append(right);

  auto account = MakeGalleryButton("", 36, palette.mint, 18);
  account.Width(36);
  account.Padding(MUX::Thickness{0, 0, 0, 0});
  MUXC::FontIcon person;
  person.FontFamily(IconFont());
  person.Glyph(MdMapSfSymbol("person.crop.circle"));
  person.FontSize(14);
  person.Foreground(Brush(palette.green));
  account.Content(person);
  SetGalleryButtonLabel(account, chinese ? "账号与菜单" : "Account and menu");
  account.Click([](auto const& sender, auto const&) {
    ShowGalleryAccountMenu(sender.template as<MUXC::Button>());
  });
  MUXC::Grid::SetColumn(account, 2);
  header.Children().Append(account);
  return header;
}

void RemoveDeviceGalleryHeader() {
  if (!g_state.gallery_header) return;
  EndMainCaptionDrag();
  g_state.gallery_drag = {};
  auto children = g_state.topbar_root.Children();
  uint32_t index = 0;
  if (children.IndexOf(g_state.gallery_header, index)) children.RemoveAt(index);
  g_state.gallery_connect = nullptr;
  g_state.gallery_header = nullptr;
  g_state.topbar_root.BorderThickness({0, 0, 0, 1});
}

void ReplaceDeviceGalleryHeader(const MdJsonValue* bar) {
  RemoveDeviceGalleryHeader();
  auto header = BuildDeviceGalleryHeader(g_state.gallery_kind, g_state.gallery_chinese,
                                         bar, g_state.gallery_port_forward_available);
  g_state.topbar_root.BorderThickness({});
  RegisterAppearanceRoot(header, [weak = winrt::make_weak(header)](bool) {
    if (!g_state.gallery_header || weak.get() != g_state.gallery_header) return;
    const auto field = g_state.gallery_connect;
    const auto draft = field ? field.Text() : winrt::hstring{};
    const bool focused = field && field.FocusState() != MUX::FocusState::Unfocused;
    ReplaceDeviceGalleryHeader(nullptr);
    if (auto restored = g_state.gallery_connect) {
      restored.Text(draft);
      if (focused) restored.Focus(MUX::FocusState::Programmatic);
    }
  });
  g_state.topbar_root.Children().InsertAt(1, header);
  g_state.gallery_drag = AttachMainCaptionDrag(header, g_state.topbar_hwnd);
  g_state.gallery_header = header;
}

void UpdateGalleryIncomingBanner(const MdJsonValue& state) {
  if (!g_state.topbar_root) return;
  const auto* full = state.Find("full");
  const auto* banner = state.Find("banner");
  if (g_state.gallery_header && !banner && full &&
      full->GetString("kind") == "incoming") return;
  MdJsonValue model;
  if (g_state.gallery_header && banner && banner->IsObject()) {
    model = *banner;
    if (full && full->GetString("kind") == "incoming") {
      if (const auto* collapse = full->Find("collapse")) {
        model.object_val["tooltip"] = *collapse;
      }
    }
  }
  if (model == g_state.gallery_banner_model) return;
  auto children = g_state.topbar_root.Children();
  uint32_t index = 0;
  if (g_state.gallery_incoming_banner &&
      children.IndexOf(g_state.gallery_incoming_banner, index)) {
    children.RemoveAt(index);
  }
  g_state.gallery_incoming_banner = nullptr;
  g_state.gallery_banner_model = std::move(model);
  const auto& shown = g_state.gallery_banner_model;
  if (!shown.IsObject()) return;

  auto button = BuildIncomingBannerPill(shown, shown.GetString("tooltip"));
  const auto revision = shown.GetInt("nativeCoreInputRevision");
  const bool rust = revision > 0 && shown.GetInt("nativeCoreRevision") == revision;
  const bool bootstrap = shown.GetBool("bootstrapIncoming");
  button.Click([revision, rust, bootstrap](auto const&, auto const&) {
    if (!GalleryCommandAvailable()) return;
    if (bootstrap) {
      SendBootstrapIncomingAction(revision, "banner");
    } else if (revision > 0) {
      SendNativeCoreIncomingAction(revision, rust, "banner");
    } else {
      EmitShellEvent("banner");
    }
  });
  children.InsertAt(children.Size() - 1, button);
  g_state.gallery_incoming_banner = button;
}

void UpdateDeviceGalleryChrome(const MdJsonValue& state, bool hide_flutter) {
  const auto* page = state.Find("page");
  const auto* sections = state.Find("sections");
  const auto* full = state.Find("full");
  const bool incoming = full && full->GetString("kind") == "incoming";
  if (hide_flutter && incoming && !page && g_state.gallery_header) return;
  const auto kind = page ? page->GetString("kind") : std::string{};
  bool devices_open = false;
  bool assist_open = false;
  if (sections && sections->IsArray()) {
    for (const auto& section : sections->array_val) {
      const auto id = section.GetString("id");
      if (id == "devices") devices_open = section.GetBool("open", true);
      if (id == "assist") assist_open = section.GetBool("open", true);
    }
  }
  const bool use_gallery = state.GetString("uiStyle", "gallery") == "gallery";
  const bool show = use_gallery && hide_flutter && IsDeviceGalleryPage(kind) &&
                    (!full || incoming) && !state.Find("notice") &&
                    devices_open && assist_open;
  const auto* bar = state.Find("bar");
  const auto* context = state.Find("nativeCore");
  const bool port_forward_available = state.GetBool("portForwardAvailable");
  const bool chinese = context ? context->GetString("locale", "zhCN") == "zhCN"
                               : !bar || bar->GetString("close") != "Close";
  const bool was_shown = g_state.gallery_header != nullptr;
  if (was_shown == show &&
      (!show || (g_state.gallery_chinese == chinese && g_state.gallery_kind == kind &&
                 g_state.gallery_port_forward_available == port_forward_available))) {
    return;
  }
  if (!g_state.topbar_root || !g_state.topbar_drag_area) return;

  if (show) {
    g_state.gallery_chinese = chinese;
    g_state.gallery_kind = kind;
    g_state.gallery_port_forward_available = port_forward_available;
    ReplaceDeviceGalleryHeader(bar);
  } else {
    RemoveDeviceGalleryHeader();
    g_state.gallery_kind.clear();
  }
  g_state.topbar_drag_area.Visibility(show ? MUX::Visibility::Collapsed
                                          : MUX::Visibility::Visible);
  if (!show) UpdateGalleryIncomingBanner(MdJsonValue{});

  // The runner skips a layout when the native page's visibility is unchanged.
  if (was_shown == show) return;
  const auto host = g_state.host_hwnd;
  RECT client{};
  if (host && GetClientRect(host, &client)) {
    const WPARAM size = IsIconic(host) ? SIZE_MINIMIZED
                        : IsZoomed(host) ? SIZE_MAXIMIZED : SIZE_RESTORED;
    if (!PostMessageW(host, WM_SIZE, size, MAKELPARAM(client.right, client.bottom))) {
      winrt::throw_last_error();
    }
  }
}

int DeviceGalleryHeaderPixels(int client_height) {
  const UINT dpi = GetDpiForWindow(g_state.host_hwnd);
  return std::min(client_height, MulDiv(static_cast<int>(kGalleryHeaderHeight),
                                        static_cast<int>(dpi ? dpi : 96), 96));
}

void UpdateDimOverlays() {
  bool native_modal = IsMainModalDialogOpen();
  bool blocked = g_state.blocked || native_modal;
  if (blocked || !g_state.shell_on) EndMainCaptionDrag();
  double target_dim = native_modal ? std::max(g_state.dim, 0.25) : g_state.dim;
  if (GetMainWindowModalSource()) target_dim = 0.0;
  bool show = g_state.shell_on && (blocked || target_dim > 0.001);
  double opacity = show ? target_dim : 0.0;
  if (opacity < 0.0) opacity = 0.0;
  if (opacity > 1.0) opacity = 1.0;

  auto apply = [&](MUXC::Border const& overlay) {
    if (!overlay) return;
    overlay.Opacity(opacity);
    overlay.IsHitTestVisible(blocked);
    overlay.Visibility(show ? MUX::Visibility::Visible
                            : MUX::Visibility::Collapsed);
  };
  apply(g_state.sidebar_dim_overlay);
  apply(g_state.topbar_dim_overlay);
}

bool TryApplyBackdrop(MUXH::DesktopWindowXamlSource const& source,
                      MUXC::Grid const& root_grid) {
  bool mica_active = false;
  try {
    if (MdWindowsBuild() >= 22000 && MUCSB::MicaController::IsSupported()) {
      MUXMedia::MicaBackdrop mica;
      mica.Kind(MUCSB::MicaKind::Base);
      source.SystemBackdrop(mica);
      mica_active = true;
    }
  } catch (...) {
    LogDebug("MicaBackdrop unavailable; using solid chrome.");
  }
  if (root_grid) {
    root_grid.Background(Brush(mica_active ? kColorTransparent : Classic().chrome));
  }
  return mica_active;
}

void LayoutOneSource(MUXH::DesktopWindowXamlSource const& source,
                     IslandLayout& layout,
                     int x, int y, int w, int h, bool visible = true) {
  if (!source) winrt::throw_hresult(E_FAIL);
  auto bridge = source.SiteBridge();
  if (!bridge) winrt::throw_hresult(E_FAIL);

  const bool has_area = w > 0 && h > 0;
  const auto rect = has_area ? winrt::Windows::Graphics::RectInt32{x, y, w, h}
                             : winrt::Windows::Graphics::RectInt32{};
  visible = visible && has_area;
  if (has_area &&
      (!layout.valid || layout.rect.X != rect.X || layout.rect.Y != rect.Y ||
       layout.rect.Width != rect.Width || layout.rect.Height != rect.Height)) {
    bridge.MoveAndResize(rect);
  }
  if (!layout.valid || layout.visible != visible) {
    if (visible) {
      bridge.Show();
    } else {
      bridge.Hide();
    }
  }
  layout = {rect, visible, true};
}

void DetachIslands() {
  EndMainCaptionDrag();
  if (g_state.host_hwnd) {
    RemoveWindowSubclass(g_state.host_hwnd, &MainCaptionSubclass, 0);
  }
  DetachNativeCore();
  ShutdownRemotePanels();
  ShutdownFileTransfers();
  ShutdownTerminals();
  ShutdownRemoteChromes();
  ShutdownDialogs();
  ShutdownSettingsWindow();
  DetachPageHost();

  g_state.sidebar_focus_revoker.revoke();
  g_state.topbar_focus_revoker.revoke();
  g_state.page_focus_revoker.revoke();
  g_state.brand_drag = {};
  g_state.topbar_drag = {};
  g_state.gallery_drag = {};
  g_state.gallery_connect = nullptr;
  g_state.gallery_header = nullptr;
  g_state.gallery_kind.clear();
  g_state.gallery_incoming_banner = nullptr;
  g_state.gallery_banner_model.Clear();
  g_state.peer_more_revoker.revoke();
  g_state.min_click_revoker.revoke();
  g_state.close_click_revoker.revoke();

  g_state.sidebar_root = nullptr;
  g_state.brand_drag_area = nullptr;
  g_state.brand_icon_host = nullptr;
  g_state.brand_title_text = nullptr;
  g_state.cards_host = nullptr;
  g_state.banner_button = nullptr;
  g_state.banner_title_text = nullptr;
  g_state.banner_subtitle_text = nullptr;
  g_state.sections_host = nullptr;
  g_state.sidebar_dim_overlay = nullptr;
  g_state.settings_footer = nullptr;

  g_state.topbar_root = nullptr;
  g_state.topbar_drag_area = nullptr;
  g_state.left_title_host = nullptr;
  g_state.status_pill = nullptr;
  g_state.status_dot = nullptr;
  g_state.status_text = nullptr;
  g_state.page_title_text = nullptr;
  g_state.peer_more_button = nullptr;
  g_state.tools_host = nullptr;
  g_state.min_button = nullptr;
  g_state.close_button = nullptr;
  g_state.topbar_dim_overlay = nullptr;

  g_state.sidebar_layout = {};
  g_state.topbar_layout = {};
  g_state.page_layout = {};
  g_state.last_banner.Clear();
  g_state.last_notice.Clear();
  g_state.last_sections.Clear();
  g_state.last_settings.Clear();
  g_state.sidebar_rows.clear();
  g_state.last_topbar_sig.clear();
  g_state.last_peer_menu.Clear();
  g_state.top_bar_revision = 0;
  g_state.last_tools.Clear();
  g_state.images.clear();
  g_state.pending_images.clear();

  if (g_state.page_source) {
    try {
      g_state.page_source.Content(nullptr);
      g_state.page_source.Close();
    } catch (...) {
    }
    g_state.page_source = nullptr;
  }
  if (g_state.topbar_source) {
    try {
      g_state.topbar_source.Content(nullptr);
      g_state.topbar_source.Close();
    } catch (...) {
    }
    g_state.topbar_source = nullptr;
  }
  if (g_state.sidebar_source) {
    try {
      g_state.sidebar_source.Content(nullptr);
      g_state.sidebar_source.Close();
    } catch (...) {
    }
    g_state.sidebar_source = nullptr;
  }

  g_state.host_hwnd = nullptr;
  g_state.sidebar_hwnd = nullptr;
  g_state.topbar_hwnd = nullptr;
  g_state.page_hwnd = nullptr;
  g_state.mica_sidebar = false;
  g_state.mica_topbar = false;
  g_state.shell_on = false;
  g_state.hide_flutter = false;
  g_state.blocked = false;
  g_state.dim = 0.0;
}

}  // namespace

namespace md_winui_internal {

namespace {

namespace WUVM = winrt::Windows::UI::ViewManagement;

struct AppearanceRoot {
  winrt::weak_ref<MUX::FrameworkElement> root;
  std::function<void(bool)> on_changed;
};

struct AppearanceState {
  MUX::ElementTheme preference = MUX::ElementTheme::Default;
  bool dark = false;
  WUVM::UISettings settings{nullptr};
  WUVM::UISettings::ColorValuesChanged_revoker colors_changed;
  std::vector<AppearanceRoot> roots;
};

AppearanceState g_appearance;

MUX::ElementTheme EffectiveElementTheme() {
  return g_appearance.dark ? MUX::ElementTheme::Dark : MUX::ElementTheme::Light;
}

void RefreshAppearance() {
  bool dark = g_appearance.preference == MUX::ElementTheme::Dark;
  if (g_appearance.preference == MUX::ElementTheme::Default && g_appearance.settings) {
    const auto fg = g_appearance.settings.GetColorValue(WUVM::UIColorType::Foreground);
    dark = 2 * fg.R + 5 * fg.G + fg.B > 8 * 128;
  }
  if (g_appearance.dark == dark) return;
  g_appearance.dark = dark;
  auto& roots = g_appearance.roots;
  roots.erase(std::remove_if(roots.begin(), roots.end(),
                             [](auto const& entry) { return !entry.root.get(); }), roots.end());
  const auto registered = roots;
  for (const auto& entry : registered) {
    if (auto root = entry.root.get()) {
      try {
        root.RequestedTheme(EffectiveElementTheme());
        if (entry.on_changed) entry.on_changed(dark);
      } catch (const winrt::hresult_error& e) {
        LogHresult("Apply WinUI appearance to root", e.code());
      }
    }
  }
}

void StartAppearance() {
  try {
    g_appearance.settings = WUVM::UISettings();
    g_appearance.colors_changed = g_appearance.settings.ColorValuesChanged(
        winrt::auto_revoke, [queue = GetDispatcherQueue(), lifetime = GetLifetime()]
        (auto const&, auto const&) {
          if (!lifetime || !lifetime->load() || !queue) return;
          try {
            queue.TryEnqueue([lifetime] {
              if (!lifetime->load()) return;
              try {
                RefreshAppearance();
              } catch (const winrt::hresult_error& e) {
                LogHresult("Read Windows appearance", e.code());
              }
            });
          } catch (const winrt::hresult_error& e) {
            LogHresult("Dispatch Windows appearance change", e.code());
          }
        });
    RefreshAppearance();
  } catch (const winrt::hresult_error& e) {
    LogHresult("Initialize Windows appearance", e.code());
  }
}

void SetAppearance(std::string_view mode) {
  if (mode == "dark") g_appearance.preference = MUX::ElementTheme::Dark;
  else if (mode == "light") g_appearance.preference = MUX::ElementTheme::Light;
  else g_appearance.preference = MUX::ElementTheme::Default;
  RefreshAppearance();
}

void StopAppearance() {
  g_appearance.colors_changed.revoke();
  g_appearance.settings = nullptr;
  g_appearance.roots.clear();
  g_appearance.preference = MUX::ElementTheme::Default;
  g_appearance.dark = false;
}

}  // namespace

bool IsDarkAppearance() {
  return g_appearance.dark;
}

void RegisterAppearanceRoot(MUX::FrameworkElement const& root,
                            std::function<void(bool)> on_changed) {
  if (!root) return;
  root.RequestedTheme(EffectiveElementTheme());
  auto& roots = g_appearance.roots;
  roots.erase(std::remove_if(roots.begin(), roots.end(),
                             [](auto const& entry) { return !entry.root.get(); }), roots.end());
  const auto found = std::find_if(roots.begin(), roots.end(),
                                 [&](auto const& entry) { return entry.root.get() == root; });
  if (found == roots.end()) {
    roots.push_back({winrt::make_weak(root), std::move(on_changed)});
  } else if (on_changed) {
    found->on_changed = std::move(on_changed);
  }
}

// Also appended to the host's %APPDATA%\<exe name>\log\md_winui.log, so a
// failure reason (e.g. the HRESULT of md_winui_init) reaches the user's log.
static void AppendToHostLog(const char* message) {
  const auto dir = WinuiLogDirectory();
  if (dir.empty()) return;
  HANDLE file = CreateFileW((dir + L"\\md_winui.log").c_str(), FILE_APPEND_DATA,
                            FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr,
                            OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) return;
  SYSTEMTIME now{};
  GetLocalTime(&now);
  char line[640];
  int n = std::snprintf(line, sizeof(line),
                        "%04u-%02u-%02u %02u:%02u:%02u.%03u pid=%lu dll: %s\r\n",
                        now.wYear, now.wMonth, now.wDay, now.wHour, now.wMinute,
                        now.wSecond, now.wMilliseconds,
                        static_cast<unsigned long>(GetCurrentProcessId()), message);
  if (n > 0) {
    DWORD written = 0;
    WriteFile(file, line,
              static_cast<DWORD>(n < static_cast<int>(sizeof(line))
                                     ? n
                                     : sizeof(line) - 1),
              &written, nullptr);
  }
  CloseHandle(file);
}

void LogDebug(const char* message) {
  OutputDebugStringA("md_winui: ");
  OutputDebugStringA(message);
  OutputDebugStringA("\n");
  try {
    AppendToHostLog(message);
  } catch (...) {
    OutputDebugStringA("md_winui: could not append to the WinUI log.\n");
  }
}

void LogHresult(const char* context, HRESULT hr) {
  char buf[256];
  std::snprintf(buf, sizeof(buf), "%s (hr=0x%08lX)", context,
                static_cast<unsigned long>(hr));
  LogDebug(buf);
}

std::wstring Utf8ToWide(std::string_view utf8) {
  if (utf8.empty()) {
    return {};
  }
  int needed = MultiByteToWideChar(CP_UTF8, 0, utf8.data(),
                                   static_cast<int>(utf8.size()), nullptr, 0);
  if (needed <= 0) {
    return {};
  }
  std::wstring wide(static_cast<size_t>(needed), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
                      wide.data(), needed);
  return wide;
}

std::string WideToUtf8(std::wstring_view wide) {
  if (wide.empty()) {
    return {};
  }
  int needed = WideCharToMultiByte(CP_UTF8, 0, wide.data(),
                                   static_cast<int>(wide.size()), nullptr, 0,
                                   nullptr, nullptr);
  if (needed <= 0) {
    return {};
  }
  std::string utf8(static_cast<size_t>(needed), '\0');
  WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()),
                      utf8.data(), needed, nullptr, nullptr);
  return utf8;
}

MUXMedia::FontFamily UiFont() {
  return MUXMedia::FontFamily(kUiFontFamily);
}

const wchar_t* GdiUiFontName() { return L"Microsoft YaHei UI"; }

MUXMedia::FontFamily IconFont() {
  return MUXMedia::FontFamily(IconFontName());
}

MUXMedia::SolidColorBrush Brush(WUI::Color c) {
  return MUXMedia::SolidColorBrush(c);
}

MUX::CornerRadius UniformRadius(double r) {
  return MUX::CornerRadius{r, r, r, r};
}

void SetTooltipIfNonEmpty(MUX::DependencyObject const& target,
                          std::string_view text) {
  if (text.empty()) {
    return;
  }
  MUXC::ToolTipService::SetToolTip(
      target, winrt::box_value(winrt::hstring(Utf8ToWide(text))));
}

void StyleFlatButton(MUXC::Button const& btn,
                     WUI::Color normal_bg,
                     WUI::Color hover_bg,
                     WUI::Color pressed_bg,
                     WUI::Color normal_fg,
                     WUI::Color hover_fg,
                     WUI::Color pressed_fg) {
  auto clear = Brush(kColorTransparent);
  btn.Background(Brush(normal_bg));
  btn.Foreground(Brush(normal_fg));
  btn.BorderBrush(clear);
  btn.BorderThickness(MUX::Thickness{0, 0, 0, 0});
  auto res = btn.Resources();
  res.Insert(winrt::box_value(L"ButtonBackgroundPointerOver"), Brush(hover_bg));
  res.Insert(winrt::box_value(L"ButtonBackgroundPressed"), Brush(pressed_bg));
  res.Insert(winrt::box_value(L"ButtonForegroundPointerOver"), Brush(hover_fg));
  res.Insert(winrt::box_value(L"ButtonForegroundPressed"), Brush(pressed_fg));
  res.Insert(winrt::box_value(L"ButtonBorderBrushPointerOver"), clear);
  res.Insert(winrt::box_value(L"ButtonBorderBrushPressed"), clear);
}

void PopulateMenuItems(WFC::IVector<MUXC::MenuFlyoutItemBase> const& target,
                       const MdJsonValue& nodes,
                       const std::function<void(int64_t)>& on_pick) {
  if (!nodes.IsArray()) {
    return;
  }
  // UU Windows QMenu items: 14px text (GameViewer.exe QSS, docs/T159).
  auto style_item = [](auto const& item, bool destructive) {
    item.FontFamily(UiFont());
    item.FontSize(14.0);
    if (destructive) {
      item.Foreground(Brush(kColorDanger));
      auto res = item.Resources();
      res.Insert(winrt::box_value(L"MenuFlyoutItemForegroundPointerOver"),
                 Brush(kColorDanger));
      res.Insert(winrt::box_value(L"MenuFlyoutItemForegroundPressed"),
                 Brush(kColorDanger));
    }
  };

  auto menu_icon = [](auto const& node) -> MUXC::IconElement {
    if (auto custom = MakeOpenSessionIcon(node.GetString("openIcon"))) {
      return custom;
    }
    const auto symbol = node.GetString("symbol");
    if (symbol.empty()) return nullptr;
    MUXC::FontIcon icon;
    icon.FontFamily(IconFont());
    icon.Glyph(MdMapSfSymbol(symbol, node.GetString("fallback")));
    return icon;
  };

  for (const auto& node : nodes.array_val) {
    if (!node.IsObject()) {
      continue;
    }
    std::string t = node.GetString("t", "item");
    if (t == "sep") {
      target.Append(MUXC::MenuFlyoutSeparator{});
      continue;
    }
    if (t == "header") {
      MUXC::MenuFlyoutItem hdr;
      hdr.Text(Utf8ToWide(node.GetString("label")));
      hdr.FontFamily(UiFont());
      hdr.FontSize(12.0);
      hdr.FontWeight(kWeightSemiBold);
      hdr.IsEnabled(false);
      hdr.Foreground(Brush(kColorTextMuted));
      target.Append(hdr);
      continue;
    }
    if (t == "sub") {
      MUXC::MenuFlyoutSubItem sub;
      sub.Text(Utf8ToWide(node.GetString("label")));
      sub.FontFamily(UiFont());
      sub.FontSize(14.0);
      if (auto icon = menu_icon(node)) sub.Icon(icon);
      if (const MdJsonValue* children = node.Find("children")) {
        PopulateMenuItems(sub.Items(), *children, on_pick);
      }
      target.Append(sub);
      continue;
    }

    int64_t item_id = node.GetInt("id", -1);
    std::string label = node.GetString("label");
    std::string subtitle = node.GetString("subtitle");
    if (!subtitle.empty()) {
      label += "  (";
      label += subtitle;
      label += ")";
    }
    bool enabled = node.GetBool("enabled", true);
    bool checked = node.GetBool("checked", false);
    bool destructive = node.GetBool("destructive", false);
    std::string hint = node.GetString("hint");

    if (checked) {
      MUXC::ToggleMenuFlyoutItem item;
      item.Text(Utf8ToWide(label));
      item.IsEnabled(enabled);
      item.IsChecked(true);
      style_item(item, destructive);
      if (auto icon = menu_icon(node)) item.Icon(icon);
      if (!hint.empty()) {
        item.KeyboardAcceleratorTextOverride(Utf8ToWide(hint));
      }
      item.Click([on_pick, item_id](winrt::Windows::Foundation::IInspectable const&,
                                    MUX::RoutedEventArgs const&) {
        on_pick(item_id);
      });
      target.Append(item);
    } else {
      MUXC::MenuFlyoutItem item;
      item.Text(Utf8ToWide(label));
      item.IsEnabled(enabled);
      style_item(item, destructive);
      if (auto icon = menu_icon(node)) item.Icon(icon);
      if (!hint.empty()) {
        item.KeyboardAcceleratorTextOverride(Utf8ToWide(hint));
      }
      item.Click([on_pick, item_id](winrt::Windows::Foundation::IInspectable const&,
                                    MUX::RoutedEventArgs const&) {
        on_pick(item_id);
      });
      target.Append(item);
    }
  }
}

void ShowMenuFlyoutAt(MUX::FrameworkElement const& anchor,
                      const MdJsonValue& nodes,
                      MUXCP::FlyoutPlacementMode placement,
                      std::function<void(int64_t)> on_pick) {
  if (!anchor || !nodes.IsArray() || nodes.array_val.empty() ||
      IsShellBlocked()) {
    return;
  }
  try {
    MUXC::MenuFlyout flyout;
    flyout.Placement(placement);
    flyout.ShouldConstrainToRootBounds(false);
    PopulateMenuItems(flyout.Items(), nodes, on_pick);
    flyout.ShowAt(anchor);
  } catch (const winrt::hresult_error& e) {
    LogHresult("ShowMenuFlyoutAt failed", e.code());
  } catch (...) {
  }
}

void EmitShellEvent(std::string_view type,
                    const std::string* id,
                    const int64_t* int_value) {
  if (g_state.blocked) {
    return;
  }
  std::string json = "{\"type\":\"";
  json += MdJsonEscape(type);
  json += "\"";
  if (id) {
    json += ",\"id\":\"";
    json += MdJsonEscape(*id);
    json += "\"";
  }
  if (int_value) {
    json += ",\"value\":";
    json += std::to_string(*int_value);
  }
  json += "}";
  EmitEvent("shellEvent", json);
}

void EmitShellEventString(std::string_view type,
                          std::string_view id,
                          std::string_view value) {
  if (g_state.blocked) {
    return;
  }
  std::string json = "{\"type\":\"";
  json += MdJsonEscape(type);
  json += "\",\"id\":\"";
  json += MdJsonEscape(id);
  json += "\",\"value\":\"";
  json += MdJsonEscape(value);
  json += "\"}";
  EmitEvent("shellEvent", json);
}

void EmitShellEventBool(std::string_view type,
                        std::string_view id,
                        bool value) {
  if (g_state.blocked) {
    return;
  }
  std::string json = "{\"type\":\"";
  json += MdJsonEscape(type);
  json += "\",\"id\":\"";
  json += MdJsonEscape(id);
  json += "\",\"value\":";
  json += value ? "true}" : "false}";
  EmitEvent("shellEvent", json);
}

void EmitShellEventRawValue(std::string_view type,
                            std::string_view id,
                            std::string_view raw_json_value) {
  if (g_state.blocked) {
    return;
  }
  std::string json = "{\"type\":\"";
  json += MdJsonEscape(type);
  json += "\",\"id\":\"";
  json += MdJsonEscape(id);
  json += "\",\"value\":";
  json += raw_json_value;
  json.push_back('}');
  EmitEvent("shellEvent", json);
}

void RenderNativeCoreSidebar(const MdJsonValue& state) {
  UpdateSidebar(state);
}

void RenderNativeCoreContent(const MdJsonValue& state) {
  UpdateSidebar(state);
  if (state.Find("nativeCoreAccount") || state.Find("nativeCoreTopBar")) UpdateTopBar(state);
  UpdateNativePage(state);
}

void InvalidateNativeCoreContent() {
  g_state.last_sections.Clear();
  InvalidateNativeCorePage();
}

void EmitNativeCoreShellFailed() {
  EmitEvent("shellEvent", R"({"type":"nativeCoreShellFailed"})");
}

MUXC::ItemsRepeater MakeVirtualRows(
    std::function<MUX::UIElement(size_t)> build_row) {
  MUXC::ItemsRepeater rows;
  rows.Layout(MUXC::StackLayout{});
  rows.ItemTemplate(MUXM::XamlReader::Load(
      LR"(<DataTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation">
            <ContentPresenter HorizontalContentAlignment="Stretch"/>
          </DataTemplate>)").as<MUX::DataTemplate>());
  rows.ElementPrepared(
      [build_row = std::move(build_row)](auto const&, auto const& args) {
        args.Element().template as<MUXC::ContentPresenter>().Content(
            build_row(static_cast<size_t>(args.Index())));
      });
  rows.ElementClearing([](auto const&, auto const& args) {
    args.Element().template as<MUXC::ContentPresenter>().Content(nullptr);
  });
  return rows;
}

void SetVirtualRowCount(MUXC::ItemsRepeater const& rows, size_t count) {
  using winrt::Windows::Foundation::IInspectable;
  std::vector<IInspectable> items;
  items.reserve(count);
  for (size_t i = 0; i < count; ++i) {
    items.push_back(winrt::box_value(static_cast<uint32_t>(i)));
  }
  rows.ItemsSource(winrt::single_threaded_vector<IInspectable>(std::move(items)));
}

MUXImaging::BitmapImage FindCachedImage(std::string_view key_or_name) {
  if (key_or_name.empty()) {
    return nullptr;
  }
  auto by_name = g_state.images.find(std::string(key_or_name));
  if (by_name != g_state.images.end() && by_name->second.bitmap) {
    return by_name->second.bitmap;
  }
  for (const auto& kv : g_state.images) {
    if (kv.second.key == key_or_name && kv.second.bitmap) {
      return kv.second.bitmap;
    }
  }
  return nullptr;
}

MUD::DispatcherQueue GetDispatcherQueue() {
  if (g_state.dispatcher_queue) return g_state.dispatcher_queue;
  return g_state.dispatcher_controller
             ? g_state.dispatcher_controller.DispatcherQueue()
             : nullptr;
}

std::shared_ptr<std::atomic<bool>> GetLifetime() {
  return g_state.lifetime;
}

bool IsShellBlocked() {
  return g_state.blocked || IsMainModalDialogOpen();
}

bool IsDeviceGalleryActive() {
  return g_state.gallery_header != nullptr;
}

bool IsDeviceGalleryChinese() {
  return g_state.gallery_chinese;
}

bool IsDeviceGalleryDark() {
  return !g_state.gallery_kind.empty() && IsDarkAppearance();
}

HMODULE GetDllModule() {
  return g_state.dll_module;
}

HWND GetHostHwnd() {
  return g_state.host_hwnd;
}

std::wstring LoadXamlResource(int resource_id) {
  return LoadXamlResourceImpl(resource_id);
}

__declspec(noinline) static void LoadXamlObject(
    const winrt::hstring* xaml, winrt::Windows::Foundation::IInspectable* out) {
  *out = MUXM::XamlReader::Load(*xaml);
}

static bool TryLoadXamlObject(
    const winrt::hstring* xaml, winrt::Windows::Foundation::IInspectable* out) {
  __try {
    LoadXamlObject(xaml, out);
    return true;
  } __except (GetExceptionCode() == VcppException(ERROR_SEVERITY_ERROR,
                                                 ERROR_MOD_NOT_FOUND) ||
                       GetExceptionCode() == VcppException(ERROR_SEVERITY_ERROR,
                                                          ERROR_PROC_NOT_FOUND)
                   ? EXCEPTION_EXECUTE_HANDLER
                   : EXCEPTION_CONTINUE_SEARCH) {
    return false;
  }
}

winrt::Windows::Foundation::IInspectable LoadEmbeddedXaml(
    const std::wstring& xaml) {
  const winrt::hstring text{xaml};
  winrt::Windows::Foundation::IInspectable result{nullptr};
  if (!TryLoadXamlObject(&text, &result)) {
    LogDebug("Embedded XAML could not load a WinUI dependency.");
    struct MissingXamlDependency {};
    throw MissingXamlDependency{};
  }
  return result;
}

void EmitSettingsEvent(std::string_view id, std::string_view raw_json_value) {
  if (id.empty()) {
    return;
  }
  std::string json = "{\"id\":\"";
  json += MdJsonEscape(id);
  json.push_back('"');
  if (!raw_json_value.empty()) {
    json += ",\"value\":";
    json += raw_json_value;
  }
  json.push_back('}');
  EmitEvent("settingsEvent", json);
}

void EmitSheetEvent(std::string_view sheet_token,
                    std::string_view id,
                    std::string_view raw_json_value) {
  if (sheet_token.empty() || id.empty()) {
    return;
  }
  std::string json = "{\"sheet\":\"";
  json += MdJsonEscape(sheet_token);
  json += "\",\"id\":\"";
  json += MdJsonEscape(id);
  json.push_back('"');
  if (!raw_json_value.empty()) {
    json += ",\"value\":";
    json += raw_json_value;
  }
  json.push_back('}');
  EmitEvent("sheetEvent", json);
}

void EmitSessionSheetEvent(HWND owner_hwnd,
                           std::string_view sheet_token,
                           std::string_view id,
                           std::string_view raw_json_value) {
  if (!owner_hwnd || sheet_token.empty() || id.empty()) {
    return;
  }
  std::string json = "{\"ownerHwnd\":";
  json += std::to_string(
      static_cast<int64_t>(reinterpret_cast<uintptr_t>(owner_hwnd)));
  json += ",\"sheet\":\"";
  json += MdJsonEscape(sheet_token);
  json += "\",\"id\":\"";
  json += MdJsonEscape(id);
  json.push_back('"');
  if (!raw_json_value.empty()) {
    json += ",\"value\":";
    json += raw_json_value;
  }
  json.push_back('}');
  EmitEvent("sessionSheetEvent", json);
}

void EmitAlertResult(HWND owner_hwnd,
                     int64_t request_id,
                     bool ok,
                     int button,
                     std::string_view text,
                     bool checked) {
  std::string json = "{\"requestId\":";
  json += std::to_string(request_id);
  if (owner_hwnd) {
    json += ",\"ownerHwnd\":";
    json += std::to_string(
        static_cast<int64_t>(reinterpret_cast<uintptr_t>(owner_hwnd)));
  }
  json += ",\"ok\":";
  json += ok ? "true" : "false";
  if (ok) {
    json += ",\"button\":";
    json += std::to_string(button);
    json += ",\"text\":\"";
    json += MdJsonEscape(text);
    json += "\",\"checked\":";
    json += checked ? "true" : "false";
  }
  json.push_back('}');
  EmitEvent("alertResult", json);
}

void EmitMenuResult(HWND owner_hwnd,
                    int64_t request_id,
                    bool ok,
                    const int64_t* chosen_id) {
  std::string json = "{\"requestId\":";
  json += std::to_string(request_id);
  if (owner_hwnd) {
    json += ",\"ownerHwnd\":";
    json += std::to_string(
        static_cast<int64_t>(reinterpret_cast<uintptr_t>(owner_hwnd)));
  }
  json += ",\"ok\":";
  json += ok ? "true" : "false";
  if (ok) {
    json += ",\"chosen\":";
    if (chosen_id) {
      json += std::to_string(*chosen_id);
    } else {
      json += "null";
    }
  }
  json.push_back('}');
  EmitEvent("menuResult", json);
}

void EmitRemoteChromeAction(HWND owner_hwnd,
                            int64_t seq,
                            std::string_view session_id,
                            std::string_view action) {
  std::string json = "{\"ownerHwnd\":";
  json += std::to_string(
      static_cast<int64_t>(reinterpret_cast<uintptr_t>(owner_hwnd)));
  json += ",\"seq\":";
  json += std::to_string(seq);
  json += ",\"sessionID\":\"";
  json += MdJsonEscape(session_id);
  json += "\",\"action\":\"";
  json += MdJsonEscape(action);
  json += "\"}";
  EmitEvent("remoteChromeAction", json);
}

void EmitTerminalAction(HWND owner, std::string_view tab_key,
                        std::string_view action, std::string_view command) {
  std::string json = "{\"ownerHwnd\":";
  json += std::to_string(reinterpret_cast<uintptr_t>(owner));
  json += ",\"tabKey\":\"" + MdJsonEscape(tab_key) + "\"";
  json += ",\"action\":\"" + MdJsonEscape(action) + "\"";
  if (!command.empty()) json += ",\"commandId\":\"" + MdJsonEscape(command) + "\"";
  json.push_back('}');
  EmitEvent("terminalAction", json);
}

void EmitRemoteChromeMenuResult(HWND owner_hwnd,
                                int64_t request_id,
                                const int64_t* chosen_id) {
  std::string json = "{\"ownerHwnd\":";
  json += std::to_string(
      static_cast<int64_t>(reinterpret_cast<uintptr_t>(owner_hwnd)));
  json += ",\"requestId\":";
  json += std::to_string(request_id);
  json += ",\"chosen\":";
  if (chosen_id) {
    json += std::to_string(*chosen_id);
  } else {
    json += "null";
  }
  json.push_back('}');
  EmitEvent("remoteChromeMenuResult", json);
}

void EmitRemoteChromePanelResult(HWND owner_hwnd,
                                 int64_t request_id,
                                 bool ok,
                                 const int64_t* chosen_id) {
  std::string json = "{\"ownerHwnd\":";
  json += std::to_string(
      static_cast<int64_t>(reinterpret_cast<uintptr_t>(owner_hwnd)));
  json += ",\"requestId\":";
  json += std::to_string(request_id);
  json += ",\"ok\":";
  json += ok ? "true" : "false";
  if (ok) {
    json += ",\"chosen\":";
    if (chosen_id) {
      json += std::to_string(*chosen_id);
    } else {
      json += "null";
    }
  }
  json.push_back('}');
  EmitEvent("remoteChromePanelResult", json);
}

void EmitRemoteChromeCanvasFocus(HWND owner_hwnd, bool focused) {
  std::string json = "{\"ownerHwnd\":";
  json += std::to_string(
      static_cast<int64_t>(reinterpret_cast<uintptr_t>(owner_hwnd)));
  json += ",\"focused\":";
  json += focused ? "true" : "false";
  json.push_back('}');
  EmitEvent("remoteChromeCanvasFocus", json);
}

void EmitFileTransferReadDir(HWND owner_hwnd,
                             std::string_view session_id,
                             bool local,
                             std::string_view request_id,
                             std::string_view path,
                             std::string_view current,
                             bool include_hidden,
                             std::string_view navigation) {
  std::string json = "{\"ownerHwnd\":";
  json += std::to_string(
      static_cast<int64_t>(reinterpret_cast<uintptr_t>(owner_hwnd)));
  json += ",\"sessionID\":\"";
  json += MdJsonEscape(session_id);
  json += "\",\"local\":";
  json += local ? "true" : "false";
  json += ",\"requestID\":\"";
  json += MdJsonEscape(request_id);
  json += "\",\"path\":\"";
  json += MdJsonEscape(path);
  json += "\",\"current\":\"";
  json += MdJsonEscape(current);
  json += "\",\"includeHidden\":";
  json += include_hidden ? "true" : "false";
  json += ",\"navigation\":\"";
  json += MdJsonEscape(navigation);
  json += "\"}";
  EmitEvent("fileTransferReadDir", json);
}

void EmitFileTransferCommitDir(HWND owner_hwnd,
                               std::string_view session_id,
                               bool local,
                               std::string_view path,
                               bool include_hidden) {
  std::string json = "{\"ownerHwnd\":";
  json += std::to_string(
      static_cast<int64_t>(reinterpret_cast<uintptr_t>(owner_hwnd)));
  json += ",\"sessionID\":\"";
  json += MdJsonEscape(session_id);
  json += "\",\"local\":";
  json += local ? "true" : "false";
  json += ",\"path\":\"";
  json += MdJsonEscape(path);
  json += "\",\"includeHidden\":";
  json += include_hidden ? "true" : "false";
  json.push_back('}');
  EmitEvent("fileTransferCommitDir", json);
}

void EmitFileTransferSendFiles(HWND owner_hwnd,
                               std::string_view session_id,
                               bool local,
                               std::string_view entries_json) {
  std::string json = "{\"ownerHwnd\":";
  json += std::to_string(
      static_cast<int64_t>(reinterpret_cast<uintptr_t>(owner_hwnd)));
  json += ",\"sessionID\":\"";
  json += MdJsonEscape(session_id);
  json += "\",\"local\":";
  json += local ? "true" : "false";
  json += ",\"entries\":";
  json += entries_json.empty() ? "[]" : std::string(entries_json);
  json.push_back('}');
  EmitEvent("fileTransferSendFiles", json);
}

void EmitFileTransferJobAction(HWND owner_hwnd,
                               std::string_view session_id,
                               std::string_view action,
                               const int64_t* action_id) {
  std::string json = "{\"ownerHwnd\":";
  json += std::to_string(
      static_cast<int64_t>(reinterpret_cast<uintptr_t>(owner_hwnd)));
  json += ",\"sessionID\":\"";
  json += MdJsonEscape(session_id);
  json += "\",\"action\":\"";
  json += MdJsonEscape(action);
  json.push_back('"');
  if (action_id) {
    json += ",\"actionID\":";
    json += std::to_string(*action_id);
  }
  json.push_back('}');
  EmitEvent("fileTransferJobAction", json);
}

void EnsureBrandIconLoaded() {
  if (!FindCachedImage("_brand_icon") &&
      g_state.pending_images.find("_brand_icon") ==
          g_state.pending_images.end()) {
    TryLoadBrandAppIcon();
  }
}

void EnsureContentPreTranslateResolved() {
  ResolveContentPreTranslate();
}

bool IsSessionWindowRegistered(HWND owner_hwnd) {
  return owner_hwnd != nullptr &&
         g_state.session_windows.find(owner_hwnd) !=
             g_state.session_windows.end();
}

MUX::XamlRoot GetMainPageXamlRoot() {
  if (!g_state.shell_on || !g_state.hide_flutter || !g_state.page_hwnd ||
      !IsWindowVisible(g_state.page_hwnd) || !g_state.page_source) {
    return nullptr;
  }
  try {
    if (auto content = g_state.page_source.Content()) {
      return content.XamlRoot();
    }
  } catch (...) {
  }
  return nullptr;
}

bool GetVisibleMenuAnchor(MUX::FrameworkElement* out_element, HWND* out_hwnd) {
  if (!out_element || !out_hwnd || !g_state.shell_on) {
    return false;
  }
  try {
    if (g_state.hide_flutter && g_state.page_hwnd &&
        IsWindowVisible(g_state.page_hwnd) && g_state.page_source) {
      if (auto fe =
              g_state.page_source.Content().try_as<MUX::FrameworkElement>()) {
        if (fe.XamlRoot()) {
          *out_element = fe;
          *out_hwnd = g_state.page_hwnd;
          return true;
        }
      }
    }
    if (g_state.topbar_hwnd && IsWindowVisible(g_state.topbar_hwnd) &&
        g_state.topbar_root && g_state.topbar_root.XamlRoot()) {
      *out_element = g_state.topbar_root;
      *out_hwnd = g_state.topbar_hwnd;
      return true;
    }
    if (g_state.sidebar_hwnd && IsWindowVisible(g_state.sidebar_hwnd) &&
        g_state.sidebar_root && g_state.sidebar_root.XamlRoot()) {
      *out_element = g_state.sidebar_root;
      *out_hwnd = g_state.sidebar_hwnd;
      return true;
    }
  } catch (...) {
  }
  return false;
}

void NotifyMainModalStateChanged() {
  UpdateDimOverlays();
  OnMainShellBlockingChanged(g_state.shell_on,
                             g_state.blocked || IsMainModalDialogOpen());
}

}  // namespace md_winui_internal

BOOL APIENTRY DllMain(HMODULE module, DWORD reason, LPVOID /*reserved*/) {
  if (reason == DLL_PROCESS_ATTACH) {
    g_state.dll_module = module;
    DisableThreadLibraryCalls(module);
  }
  return TRUE;
}

extern "C" {

static int InitializeWinui() {
  auto& step = g_state.shell_step;
  step = "WinUI startup marker";
  try {
    if (!ArmStartupMarker()) {
      g_state.shell_failed = true;
      return 0;
    }
    step = "initialize the WinRT STA";
    winrt::init_apartment(winrt::apartment_type::single_threaded);
    g_state.apartment_initialized = true;
    step = "Windows App SDK WinRT registration";
    static const HMODULE runtime = LoadWinuiRuntime();
    (void)runtime;
    step = "MRT default PRI";
    RequireWinuiPri();
    // Dispatcher and XAML callbacks can outlive asynchronous queue shutdown.
    HMODULE pinned_module = nullptr;
    step = "pin md_winui.dll";
    winrt::check_bool(GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                                           GET_MODULE_HANDLE_EX_FLAG_PIN,
                                       reinterpret_cast<LPCWSTR>(&g_state),
                                       &pinned_module));
    (void)pinned_module;

    g_state.lifetime = std::make_shared<std::atomic<bool>>(true);
    step = "Microsoft.UI.Dispatching.DispatcherQueue::GetForCurrentThread";
    LogDebug(step);
    try {
      g_state.dispatcher_queue = MUD::DispatcherQueue::GetForCurrentThread();
    } catch (const winrt::hresult_error& e) {
      LogHresult(step, e.code());
    }
    if (!g_state.dispatcher_queue) {
      step = "Microsoft.UI.Dispatching.DispatcherQueueController::CreateOnCurrentThread";
      LogDebug(step);
      g_state.dispatcher_controller =
          MUD::DispatcherQueueController::CreateOnCurrentThread();
      if (g_state.dispatcher_controller) {
        g_state.dispatcher_queue = g_state.dispatcher_controller.DispatcherQueue();
      }
    }
    if (!g_state.dispatcher_queue) winrt::throw_hresult(E_UNEXPECTED);
    LogDebug("Microsoft.UI.Dispatching.DispatcherQueue ready.");

    // The manager creates a default Application if none exists. Register our
    // metadata provider first so the manager uses it to load WinUI resources.
    step = "Application";
    LogDebug(step);
    if (!MUX::Application::Current()) {
      g_state.app = winrt::make_self<MdXamlApplication>();
    }

    step = "WindowsXamlManager::InitializeForCurrentThread";
    LogDebug(step);
    g_state.xaml_manager = MUXH::WindowsXamlManager::InitializeForCurrentThread();
    if (!g_state.xaml_manager) winrt::throw_hresult(E_FAIL);

    step = "Application.XamlMetadataProvider";
    auto app = MUX::Application::Current();
    if (!app) winrt::throw_hresult(E_FAIL);
    (void)app.as<MUXM::IXamlMetadataProvider>();
    step = "Application.UnhandledException registration";
    g_state.unhandled_exception_revoker = app.UnhandledException(
        winrt::auto_revoke, [](auto const&, MUX::UnhandledExceptionEventArgs const& args) noexcept {
          try {
            FailShell("Application.UnhandledException", args.Exception());
            args.Handled(true);
          } catch (const winrt::hresult_error& e) {
            FailShell("Application.UnhandledException", e.code());
            LogHresult("Application.UnhandledException handler failed", e.code());
          } catch (...) {
            FailShell("Application.UnhandledException handler failed", E_FAIL);
          }
        });
    // AcrylicBrush is a WinRT class used in the compiled framework theme.
    step = "AcrylicBrush activation factory";
    (void)winrt::get_activation_factory<MUXMedia::AcrylicBrush>();
    // Setting this before WindowsXamlManager exists crashes inside
    // Microsoft.UI.Xaml.dll on some builds (26300). Islands set their own
    // RequestedTheme so it can change after the Application starts.
    step = "Application.RequestedTheme";
    try {
      app.RequestedTheme(MUX::ApplicationTheme::Light);
    } catch (winrt::hresult_error const& e) {
      char buf[120];
      std::snprintf(buf, sizeof(buf),
                    "Application theme not set (hr=0x%08X); page roots set it.",
                    static_cast<unsigned>(e.code().value));
      LogDebug(buf);
    }
    step = "XamlControlsResources";
    LogDebug("Loading XamlControlsResources.");
    app.Resources().MergedDictionaries().Append(MUXC::XamlControlsResources());
    step = "resources";
    app.Resources().Insert(winrt::box_value(L"ContentControlThemeFontFamily"),
                           UiFont());

    step = "ContentPreTranslate";
    ResolveContentPreTranslate();
    if (g_state.shell_failed) return 0;
    // XAML calls RoGetActivationFactory directly while constructing an island.
    step = "RoGetActivationFactory for Microsoft.UI.Composition.CompositionEasingFunction";
    LogDebug(step);
    RequireActivationFactory(
        L"Microsoft.UI.Composition.CompositionEasingFunction",
        winrt::guid_of<
            winrt::Microsoft::UI::Composition::ICompositionEasingFunctionStatics>());
    step = "RoGetActivationFactory for Microsoft.UI.Xaml.Hosting.DesktopWindowXamlSource";
    LogDebug(step);
    RequireActivationFactory(
        L"Microsoft.UI.Xaml.Hosting.DesktopWindowXamlSource",
        __uuidof(IActivationFactory));
    StartAppearance();
    g_state.initialized = true;
    LogDebug("Initialized WinUI 3 runtime (W1).");
    return 1;
  } catch (const winrt::hresult_error& e) {
    FailShell("md_winui_init failed", e.code());
  } catch (...) {
    FailShell("md_winui_init threw an unexpected exception", E_FAIL);
  }
  return 0;
}

MD_WINUI_API int md_winui_init(void) {
  if (g_state.shell_failed) return 0;
  if (g_state.initialized) return 1;
  const int result = GuardWinuiSeh(InitializeWinui);
  if (!result && g_state.startup_marker != INVALID_HANDLE_VALUE) {
    md_winui_shutdown();
  }
  return result;
}

static HWND AttachShell(HWND host) {
  try {
    BeginAttachStep("prepare WinUI islands");
    if (!ArmStartupMarker()) {
      FailShell("md_winui_attach could not start", E_ABORT);
      return nullptr;
    }
    BeginAttachStep("verify WinUI island thread");
    if (!g_state.dispatcher_queue || !g_state.xaml_manager) {
      winrt::throw_hresult(E_UNEXPECTED);
    }
    if (!g_state.dispatcher_queue.HasThreadAccess() ||
        GetWindowThreadProcessId(host, nullptr) != GetCurrentThreadId()) {
      winrt::throw_hresult(RPC_E_WRONG_THREAD);
    }
    DetachIslands();
    g_state.session_windows.clear();
    BeginAttachStep("GetWindowIdFromWindow for the Flutter host");
    winrt::Microsoft::UI::WindowId host_id =
        winrt::Microsoft::UI::GetWindowIdFromWindow(host);

    // 1. Create and populate Sidebar island.
    auto& sidebar_source = g_state.sidebar_source;
    if (!InitializeShellIsland(sidebar_source, host_id,
                               "Sidebar DesktopWindowXamlSource construction",
                               "Sidebar DesktopWindowXamlSource::Initialize")) {
      return nullptr;
    }

    BeginAttachStep("load Sidebar.xaml");
    auto sidebar_fe = LoadShellXaml(IDR_SIDEBAR_XAML);
    if (!sidebar_fe) {
      sidebar_fe = BuildFallbackSidebar();
    }

    BeginAttachStep("configure Sidebar root");
    g_state.sidebar_root = sidebar_fe.try_as<MUXC::Grid>();

    g_state.brand_drag_area =
        sidebar_fe.FindName(L"BrandDragArea").try_as<MUXC::Grid>();
    g_state.brand_icon_host =
        sidebar_fe.FindName(L"BrandIconHost").try_as<MUXC::Border>();
    g_state.brand_title_text =
        sidebar_fe.FindName(L"BrandTitleText").try_as<MUXC::TextBlock>();
    g_state.cards_host =
        sidebar_fe.FindName(L"CardsHost").try_as<MUXC::StackPanel>();
    g_state.sections_host =
        sidebar_fe.FindName(L"SectionsHost").try_as<MUXC::StackPanel>();
    g_state.sidebar_dim_overlay =
        sidebar_fe.FindName(L"SidebarDimOverlay").try_as<MUXC::Border>();

    if (!g_state.sidebar_root || !g_state.sections_host || !g_state.brand_drag_area) {
      winrt::throw_hresult(E_FAIL);
    }
    {
      // Settings footer row, added in code so Sidebar.xaml and the fallback
      // tree share it.
      MUXC::RowDefinition footer_row;
      footer_row.Height(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
      g_state.sidebar_root.RowDefinitions().Append(footer_row);
      const auto footer_index =
          static_cast<int32_t>(g_state.sidebar_root.RowDefinitions().Size()) - 1;
      g_state.settings_footer = BuildSettingsFooter();
      MUXC::Grid::SetRow(g_state.settings_footer, footer_index);
      auto children = g_state.sidebar_root.Children();
      uint32_t dim_index = 0;
      if (g_state.sidebar_dim_overlay &&
          children.IndexOf(g_state.sidebar_dim_overlay, dim_index)) {
        children.InsertAt(dim_index, g_state.settings_footer);
        MUXC::Grid::SetRowSpan(g_state.sidebar_dim_overlay, footer_index + 1);
      } else {
        children.Append(g_state.settings_footer);
      }
    }
    if (g_state.brand_title_text) {
      g_state.brand_title_text.Text(Utf8ToWide(g_state.brand_name));
      g_state.brand_title_text.FontFamily(UiFont());
      g_state.brand_title_text.FontWeight(kWeightMedium);
    }
    g_state.sidebar_focus_revoker = sidebar_source.TakeFocusRequested(
        winrt::auto_revoke,
        [](MUXH::DesktopWindowXamlSource const&,
           MUXH::DesktopWindowXamlSourceTakeFocusRequestedEventArgs const&
               args) { HandleIslandTakeFocus(0, args.Request().Reason()); });

    BeginAttachStep("Sidebar DesktopWindowXamlSource::Content");
    sidebar_source.Content(sidebar_fe);
    // SystemBackdrop needs the XamlRoot created by setting the island content.
    g_state.mica_sidebar =
        TryApplyBackdrop(sidebar_source, g_state.sidebar_root);
    BeginAttachStep("Sidebar SiteBridge and initial hide");
    auto sidebar_bridge = sidebar_source.SiteBridge();
    if (!sidebar_bridge) winrt::throw_hresult(E_FAIL);
    HWND sidebar_hwnd =
        winrt::Microsoft::UI::GetWindowFromWindowId(sidebar_bridge.WindowId());
    if (!IsWindow(sidebar_hwnd)) winrt::throw_hresult(E_FAIL);
    sidebar_bridge.Hide();

    // 2. Create and populate TopBar island.
    auto& topbar_source = g_state.topbar_source;
    if (!InitializeShellIsland(topbar_source, host_id,
                               "TopBar DesktopWindowXamlSource construction",
                               "TopBar DesktopWindowXamlSource::Initialize")) {
      return nullptr;
    }

    BeginAttachStep("load TopBar.xaml");
    auto topbar_fe = LoadShellXaml(IDR_TOPBAR_XAML);
    if (!topbar_fe) {
      topbar_fe = BuildFallbackTopBar();
    }

    BeginAttachStep("configure TopBar root");
    g_state.topbar_root = topbar_fe.try_as<MUXC::Grid>();

    g_state.topbar_drag_area =
        topbar_fe.FindName(L"TopBarDragArea").try_as<MUXC::Grid>();
    g_state.left_title_host =
        topbar_fe.FindName(L"LeftTitleHost").try_as<MUXC::StackPanel>();
    g_state.status_pill =
        topbar_fe.FindName(L"StatusPill").try_as<MUXC::Border>();
    g_state.status_dot =
        topbar_fe.FindName(L"StatusDot").try_as<MUXS::Ellipse>();
    g_state.status_text =
        topbar_fe.FindName(L"StatusText").try_as<MUXC::TextBlock>();
    g_state.page_title_text =
        topbar_fe.FindName(L"PageTitleText").try_as<MUXC::TextBlock>();
    g_state.peer_more_button =
        topbar_fe.FindName(L"PeerMoreButton").try_as<MUXC::Button>();
    g_state.tools_host =
        topbar_fe.FindName(L"ToolsHost").try_as<MUXC::StackPanel>();
    g_state.min_button =
        topbar_fe.FindName(L"MinimizeButton").try_as<MUXC::Button>();
    g_state.close_button =
        topbar_fe.FindName(L"CloseButton").try_as<MUXC::Button>();
    g_state.topbar_dim_overlay =
        topbar_fe.FindName(L"TopBarDimOverlay").try_as<MUXC::Border>();

    if (!g_state.topbar_root || !g_state.topbar_drag_area ||
        !g_state.tools_host || !g_state.min_button || !g_state.close_button) {
      winrt::throw_hresult(E_FAIL);
    }
    if (g_state.peer_more_button) {
      StyleFlatButton(g_state.peer_more_button, kColorTransparent, Classic().hover,
                      Classic().pressed, Classic().textSecondary, Classic().textPrimary,
                      Classic().textPrimary);
      if (auto icon = g_state.peer_more_button.Content().try_as<MUX::UIElement>()) {
        MUXMedia::RotateTransform rot;
        rot.Angle(90.0);
        icon.RenderTransformOrigin(winrt::Windows::Foundation::Point{0.5f, 0.5f});
        icon.RenderTransform(rot);
      }
      g_state.peer_more_revoker = g_state.peer_more_button.Click(
          winrt::auto_revoke,
          [](winrt::Windows::Foundation::IInspectable const&,
             MUX::RoutedEventArgs const&) {
            ShowMenuFlyoutAt(
                g_state.peer_more_button, g_state.last_peer_menu,
                MUXCP::FlyoutPlacementMode::BottomEdgeAlignedLeft,
                [revision = g_state.top_bar_revision](int64_t chosen_id) {
                  DispatchTopBarAction(revision, "peerMenu", &chosen_id);
                });
          });
    }

    if (g_state.min_button) {
      StyleFlatButton(g_state.min_button, kColorTransparent, kColorCaptionHover,
                      kColorCaptionPressed, kColorCaptionFg, kColorCaptionFg,
                      kColorCaptionFg);
      MUXC::ToolTipService::SetToolTip(
          g_state.min_button, winrt::box_value(L"\u6700\u5C0F\u5316"));
      g_state.min_click_revoker = g_state.min_button.Click(
          winrt::auto_revoke,
          [](winrt::Windows::Foundation::IInspectable const&,
             MUX::RoutedEventArgs const&) {
            if (g_state.host_hwnd) {
              ShowWindow(g_state.host_hwnd, SW_MINIMIZE);
            }
          });
    }

    if (g_state.close_button) {
      StyleFlatButton(g_state.close_button, kColorTransparent, kColorCloseHover,
                      kColorClosePressed, kColorCaptionFg, kColorWhite,
                      kColorWhite);
      MUXC::ToolTipService::SetToolTip(
          g_state.close_button, winrt::box_value(L"\u5173\u95ED"));
      g_state.close_click_revoker = g_state.close_button.Click(
          winrt::auto_revoke,
          [](winrt::Windows::Foundation::IInspectable const&,
             MUX::RoutedEventArgs const&) {
            if (g_state.host_hwnd) {
              PostMessageW(g_state.host_hwnd, WM_CLOSE, 0, 0);
            }
          });
    }

    g_state.topbar_focus_revoker = topbar_source.TakeFocusRequested(
        winrt::auto_revoke,
        [](MUXH::DesktopWindowXamlSource const&,
           MUXH::DesktopWindowXamlSourceTakeFocusRequestedEventArgs const&
               args) { HandleIslandTakeFocus(1, args.Request().Reason()); });

    BeginAttachStep("TopBar DesktopWindowXamlSource::Content");
    topbar_source.Content(topbar_fe);
    g_state.mica_topbar = TryApplyBackdrop(topbar_source, g_state.topbar_root);
    BeginAttachStep("TopBar SiteBridge and initial hide");
    auto topbar_bridge = topbar_source.SiteBridge();
    if (!topbar_bridge) winrt::throw_hresult(E_FAIL);
    HWND topbar_hwnd =
        winrt::Microsoft::UI::GetWindowFromWindowId(topbar_bridge.WindowId());
    if (!IsWindow(topbar_hwnd)) winrt::throw_hresult(E_FAIL);
    topbar_bridge.Hide();

    // 3. Create and populate PageHost island (W2 native pages).
    auto& page_source = g_state.page_source;
    if (!InitializeShellIsland(page_source, host_id,
                               "PageHost DesktopWindowXamlSource construction",
                               "PageHost DesktopWindowXamlSource::Initialize")) {
      return nullptr;
    }

    BeginAttachStep("load PageHost.xaml");
    auto page_fe = LoadShellXaml(IDR_PAGEHOST_XAML);
    if (!page_fe) {
      page_fe = BuildFallbackPageHost();
    }

    BeginAttachStep("configure PageHost root");
    InitPageHost(page_fe);

    g_state.page_focus_revoker = page_source.TakeFocusRequested(
        winrt::auto_revoke,
        [](MUXH::DesktopWindowXamlSource const&,
           MUXH::DesktopWindowXamlSourceTakeFocusRequestedEventArgs const&
               args) { HandleIslandTakeFocus(2, args.Request().Reason()); });

    BeginAttachStep("PageHost DesktopWindowXamlSource::Content");
    page_source.Content(page_fe);
    BeginAttachStep("PageHost SiteBridge and initial hide");
    auto page_bridge = page_source.SiteBridge();
    if (!page_bridge) winrt::throw_hresult(E_FAIL);
    HWND page_hwnd =
        winrt::Microsoft::UI::GetWindowFromWindowId(page_bridge.WindowId());
    if (!IsWindow(page_hwnd)) winrt::throw_hresult(E_FAIL);
    page_bridge.Hide();

    BeginAttachStep("finalize WinUI island attachment");
    g_state.host_hwnd = host;
    g_state.sidebar_hwnd = sidebar_hwnd;
    g_state.topbar_hwnd = topbar_hwnd;
    g_state.page_hwnd = page_hwnd;
    if (!SetWindowSubclass(host, &MainCaptionSubclass, 0, 0)) {
      winrt::throw_hresult(E_FAIL);
    }
    g_state.brand_drag = AttachMainCaptionDrag(g_state.brand_drag_area, sidebar_hwnd);
    g_state.topbar_drag = AttachMainCaptionDrag(g_state.topbar_drag_area, topbar_hwnd);

    RegisterAppearanceRoot(g_state.sidebar_root);
    RegisterAppearanceRoot(g_state.topbar_root, [weak = winrt::make_weak(g_state.topbar_root)](bool) {
      if (weak.get() == g_state.topbar_root) RefreshClassicChrome();
    });
    RefreshClassicChrome();
    TryLoadBrandAppIcon();
    ResolveContentPreTranslate();
    if (g_state.shell_failed) return nullptr;
    LogDebug("Attached W2 Sidebar + TopBar + PageHost XAML Islands (collapsed until shellUpdate).");
    return sidebar_hwnd;
  } catch (const winrt::hresult_error& e) {
    FailShell("md_winui_attach failed", e.code());
  } catch (...) {
    FailShell("md_winui_attach threw an unexpected exception", E_FAIL);
  }

  return nullptr;
}

MD_WINUI_API HWND md_winui_attach(HWND host) {
  if (!g_state.initialized || g_state.shell_failed || !host || !IsWindow(host)) {
    return nullptr;
  }
  return GuardWinuiSeh([&] { return AttachShell(host); });
}

MD_WINUI_API HWND md_winui_topbar_hwnd(void) {
  return g_state.shell_failed ? nullptr : g_state.topbar_hwnd;
}

MD_WINUI_API HWND md_winui_page_hwnd(void) {
  return g_state.shell_failed ? nullptr : g_state.page_hwnd;
}

MD_WINUI_API void md_winui_layout(int x, int y, int w, int h) {
  GuardShellLayout([&] {
    g_state.shell_step = "Sidebar layout";
    LayoutOneSource(g_state.sidebar_source, g_state.sidebar_layout, x, y, w, h);
  });
}

MD_WINUI_API int md_winui_layout_shell(int sidebar_x,
                                        int sidebar_y,
                                        int sidebar_w,
                                        int sidebar_h,
                                        int topbar_x,
                                        int topbar_y,
                                        int topbar_w,
                                        int topbar_h) {
  return GuardShellLayout([&] {
    if (g_state.gallery_header) {
      g_state.shell_step = "device gallery header layout";
      LayoutOneSource(g_state.sidebar_source, g_state.sidebar_layout, 0, 0, 0, 0);
      LayoutOneSource(g_state.topbar_source, g_state.topbar_layout,
                      sidebar_x, topbar_y, sidebar_w + topbar_w,
                      DeviceGalleryHeaderPixels(sidebar_h));
      return;
    }
    g_state.shell_step = "Sidebar layout";
    LayoutOneSource(g_state.sidebar_source, g_state.sidebar_layout, sidebar_x,
                    sidebar_y, sidebar_w, sidebar_h);
    if (g_state.shell_failed) return;
    g_state.shell_step = "TopBar layout";
    LayoutOneSource(g_state.topbar_source, g_state.topbar_layout, topbar_x,
                    topbar_y, topbar_w, topbar_h);
  });
}

MD_WINUI_API int md_winui_layout_page(int x, int y, int w, int h, int visible) {
  return GuardShellLayout([&] {
    if (visible && g_state.gallery_header) {
      RECT client{};
      if (!GetClientRect(g_state.host_hwnd, &client)) winrt::throw_last_error();
      x = client.left;
      y = DeviceGalleryHeaderPixels(client.bottom - client.top);
      w = client.right - client.left;
      h = client.bottom - y;
    }
    g_state.shell_step = "PageHost layout";
    LayoutOneSource(g_state.page_source, g_state.page_layout,
                    x, y, w, h, visible != 0);
    QueueWindowReady();
  });
}

MD_WINUI_API void md_winui_set_event_callback(md_winui_event_cb cb, void* ctx) {
  g_state.event_cb = cb;
  g_state.event_ctx = cb ? ctx : nullptr;
}

static char* CallWinui(std::string_view name, const char* json_args) {
  const bool shell_call = name == "shellUpdate" || name == "shellConfig";
  try {
    if (name == "shellAvailable") {
      bool ready = !g_state.shell_failed && g_state.sidebar_hwnd != nullptr &&
                   g_state.topbar_hwnd != nullptr &&
                   g_state.page_hwnd != nullptr;
      return AllocUtf8(ready ? "true" : "false");
    }

    if (name == "capabilities") {
      bool ready = !g_state.shell_failed && g_state.sidebar_hwnd != nullptr &&
                   g_state.topbar_hwnd != nullptr &&
                   g_state.page_hwnd != nullptr;
      if (!ready) {
        return AllocUtf8("{}");
      }
      return AllocUtf8(
          "{\"sheet\":true,\"alert\":true,\"menu\":true,\"toast\":true,"
          "\"incoming\":true}");
    }

    if (name == "appearanceUpdate") {
      MdJsonValue args;
      if (!g_state.initialized || !json_args || !MdJsonParse(json_args, &args) ||
          !args.IsObject()) return AllocUtf8("false");
      auto mode = args.GetString("mode");
      if (mode != "system" && mode != "light" && mode != "dark") {
        return AllocUtf8("false");
      }
      SetAppearance(mode);
      return AllocUtf8("true");
    }

    if (name == "shellConfig") {
      if (g_state.shell_failed) return nullptr;
      MdJsonValue args;
      if (json_args && MdJsonParse(json_args, &args) && args.IsObject()) {
        std::string app_name = args.GetString("appName");
        if (!app_name.empty()) {
          g_state.brand_name = app_name;
          if (g_state.brand_title_text) {
            g_state.brand_title_text.Text(Utf8ToWide(g_state.brand_name));
          }
        }
      }
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "shellImage") {
      if (!g_state.sidebar_hwnd) {
        return AllocUtf8("{\"ok\":false,\"error\":\"not_attached\"}");
      }
      MdJsonValue args;
      if (!json_args || !MdJsonParse(json_args, &args) || !args.IsObject()) {
        return AllocUtf8("{\"ok\":false,\"error\":\"invalid_json\"}");
      }
      std::string key = args.GetString("key");
      std::string img_name = args.GetString("name");
      std::string b64 = args.GetString("bytes");
      if (img_name.empty()) {
        return AllocUtf8("{\"ok\":false,\"error\":\"missing_name\"}");
      }
      std::vector<uint8_t> decoded;
      if (!MdBase64Decode(b64, &decoded)) {
        return AllocUtf8("{\"ok\":false,\"error\":\"invalid_base64\"}");
      }
      DecodeAndCacheImageAsync(std::move(img_name), std::move(key),
                               std::move(decoded));
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "shellIncomingTimers") {
      MdJsonValue args;
      if (g_state.page_hwnd && json_args &&
          MdJsonParse(json_args, &args) && args.IsObject()) {
        if (args.Find("nativeCoreIncoming")) {
          UpdateNativeCoreIncomingTimers(args);
        } else {
          UpdateIncomingTimers(args);
        }
      }
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "shellUpdate") {
      if (!g_state.sidebar_hwnd || !g_state.topbar_hwnd || !g_state.page_hwnd) {
        return AllocUtf8("{\"ok\":false,\"error\":\"not_attached\"}");
      }
      MdJsonValue state;
      if (!json_args || !MdJsonParse(json_args, &state) || !state.IsObject()) {
        return AllocUtf8("{\"ok\":false,\"error\":\"invalid_json\"}");
      }
      if (g_state.shell_failed) {
        if (state.GetBool("layoutFailed", false)) {
          DeactivateNativeCore();
          OnMainShellDeactivated(true);
          EndMainCaptionDrag();
        }
        return nullptr;
      }
      bool enable = state.GetBool("on", false);
      const MdJsonValue* page = state.Find("page");
      bool has_page = page && page->IsObject();
      const MdJsonValue* full = state.Find("full");
      bool has_full = full && full->IsObject();
      bool has_incoming =
          has_full && full->GetString("kind") == "incoming";
      if (enable && has_full && !has_incoming) {
        DeactivateNativeCore();
        return AllocUtf8("{\"ok\":false,\"error\":\"unsupported_full\"}");
      }
      bool blocked = enable && state.GetBool("blocked", false);
      bool hide_flutter = enable && (has_page || has_incoming) && !blocked &&
                          state.GetBool("hideFlutter", false);

      bool prev_hide_flutter = g_state.hide_flutter;
      g_state.shell_on = enable;
      g_state.blocked = blocked;
      g_state.hide_flutter = hide_flutter;
      g_state.dim = enable ? state.GetDouble("dim", 0.0) : 0.0;

      if (enable) {
        if (prev_hide_flutter && !hide_flutter) {
          OnMainShellDeactivated();
        }
        auto app_name = state.GetString("appName");
        if (!app_name.empty() && g_state.brand_name != app_name) {
          g_state.brand_name = std::move(app_name);
          if (g_state.brand_title_text) {
            g_state.brand_title_text.Text(Utf8ToWide(g_state.brand_name));
          }
        }
        UpdateDeviceGalleryChrome(state, hide_flutter);
        auto render = [&](const MdJsonValue& content) {
          UpdateGalleryIncomingBanner(content);
          if (!has_incoming || content.Find("sections") || content.Find("banner")) {
            UpdateSidebar(content);
          } else if (g_state.banner_subtitle_text) {
            auto sub = full->GetString("subtitle");
            if (!sub.empty()) {
              g_state.banner_subtitle_text.Text(Utf8ToWide(sub));
            }
          }
          if (!has_incoming || content.Find("bar") != nullptr) {
            UpdateTopBar(content);
          } else if (const auto* tools = content.Find("tools");
                     tools && tools->IsArray() && !(*tools == g_state.last_tools)) {
            RebuildTopBarTools(*tools);
            g_state.last_tools = *tools;
          }
          UpdateNativePage(content);
        };
        if (HasNativeCore() || state.Find("nativeCore") || state.Find("nativeCoreIncoming")) {
          UpdateNativeCore(state, render);
        } else {
          render(state);
        }
      } else {
        UpdateDeviceGalleryChrome(state, false);
        DeactivateNativeCore();
        OnMainShellDeactivated(state.GetBool("layoutFailed", false));
        UpdateNativePage(MdJsonValue{});
      }
      UpdateDimOverlays();
      OnMainShellBlockingChanged(g_state.shell_on,
                                 g_state.blocked || IsMainModalDialogOpen());

      return AllocUtf8(enable ? "{\"ok\":true,\"on\":true}"
                              : "{\"ok\":true,\"on\":false}");
    }

    auto parse_owner_hwnd = [](const MdJsonValue& args,
                               bool* out_specified = nullptr) -> HWND {
      if (out_specified) {
        *out_specified = false;
      }
      if (!args.IsObject()) {
        return nullptr;
      }
      const MdJsonValue* v = args.Find("ownerHwnd");
      if (!v || !v->IsNumber()) {
        return nullptr;
      }
      if (out_specified) {
        *out_specified = true;
      }
      int64_t raw = v->AsInt(0);
      if (raw == 0) {
        return nullptr;
      }
      return reinterpret_cast<HWND>(static_cast<uintptr_t>(raw));
    };

    auto resolve_target_hwnd = [&](const MdJsonValue& args) -> HWND {
      bool specified = false;
      HWND explicit_hwnd = parse_owner_hwnd(args, &specified);
      if (!specified) {
        return g_state.host_hwnd;
      }
      if (!explicit_hwnd || !IsWindow(explicit_hwnd)) {
        return nullptr;
      }
      if (explicit_hwnd == g_state.host_hwnd ||
          g_state.session_windows.find(explicit_hwnd) !=
              g_state.session_windows.end()) {
        return explicit_hwnd;
      }
      return nullptr;
    };

    auto resolve_sheet_owner = [&](const MdJsonValue& args) -> HWND {
      HWND owner = parse_owner_hwnd(args);
      return owner && IsWindow(owner) &&
                     g_state.session_windows.count(owner) &&
                     IsRemoteChromePanelsEnabled(owner)
                 ? owner
                 : nullptr;
    };

    if (name == "sheetShow" || name == "sessionSheetShow") {
      if (!g_state.initialized) {
        return AllocUtf8("false");
      }
      MdJsonValue state;
      if (!json_args || !MdJsonParse(json_args, &state) || !state.IsObject()) {
        return AllocUtf8("false");
      }
      if (name == "sessionSheetShow" ||
          (state.Find("ownerHwnd") && (!g_state.host_hwnd || parse_owner_hwnd(state) != g_state.host_hwnd))) {
        HWND owner = resolve_sheet_owner(state);
        return AllocUtf8(owner && ShowSessionFormSheet(owner, state) ? "true" : "false");
      }
      if (!g_state.host_hwnd) {
        return AllocUtf8("false");
      }
      return AllocUtf8(ShowFormSheet(state) ? "true" : "false");
    }

    if (name == "sheetUpdate" || name == "sessionSheetUpdate") {
      if (!g_state.initialized) {
        return AllocUtf8("{\"ok\":false,\"error\":\"not_initialized\"}");
      }
      MdJsonValue state;
      if (!json_args || !MdJsonParse(json_args, &state) || !state.IsObject()) {
        return AllocUtf8("{\"ok\":false,\"error\":\"invalid_json\"}");
      }
      if (name == "sessionSheetUpdate" ||
          (state.Find("ownerHwnd") && (!g_state.host_hwnd || parse_owner_hwnd(state) != g_state.host_hwnd))) {
        HWND owner = resolve_sheet_owner(state);
        if (!owner) return AllocUtf8("{\"ok\":false}");
        UpdateSessionFormSheet(owner, state);
        return AllocUtf8("{\"ok\":true}");
      }
      UpdateFormSheet(state);
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "sheetClose" || name == "sessionSheetClose") {
      MdJsonValue args;
      if (json_args) {
        MdJsonParse(json_args, &args);
      }
      if (name == "sessionSheetClose" ||
          (args.Find("ownerHwnd") && (!g_state.host_hwnd || parse_owner_hwnd(args) != g_state.host_hwnd))) {
        HWND owner = resolve_sheet_owner(args);
        return AllocUtf8(owner && CloseSessionFormSheet(owner, args) ? "true" : "false");
      }
      return AllocUtf8(CloseFormSheet(args) ? "true" : "false");
    }

    if (name == "sessionRegister") {
      if (!g_state.initialized) {
        return AllocUtf8("{\"ok\":false,\"error\":\"not_initialized\"}");
      }
      MdJsonValue args;
      if (!json_args || !MdJsonParse(json_args, &args) || !args.IsObject()) {
        return AllocUtf8("{\"ok\":false,\"error\":\"invalid_json\"}");
      }
      HWND owner = parse_owner_hwnd(args);
      if (!owner || !IsWindow(owner) || owner == g_state.host_hwnd) {
        return AllocUtf8("{\"ok\":false,\"error\":\"invalid_hwnd\"}");
      }
      g_state.session_windows.insert(owner);
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "sessionUnregister") {
      MdJsonValue args;
      if (json_args && MdJsonParse(json_args, &args) && args.IsObject()) {
        HWND owner = parse_owner_hwnd(args);
        if (owner) {
          g_state.session_windows.erase(owner);
          DetachFileTransfer(owner);
          DetachTerminal(owner, false);
          DetachRemoteChrome(owner);
          CleanupWindowDialogs(owner);
        }
      }
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "terminalAttach" || name == "terminalUpdate" ||
        name == "terminalDetach") {
      MdJsonValue args;
      if (!json_args || !MdJsonParse(json_args, &args) || !args.IsObject()) {
        return AllocUtf8("{\"ok\":false}");
      }
      HWND owner = parse_owner_hwnd(args);
      if (!IsSessionWindowRegistered(owner)) return AllocUtf8("{\"ok\":false}");
      if (name == "terminalDetach") {
        DetachTerminal(owner, true);
        return AllocUtf8("{\"ok\":true}");
      }
      const auto* snapshot = args.Find("snapshot");
      if (!snapshot) return AllocUtf8("{\"ok\":false}");
      if (name == "terminalUpdate") {
        return AllocUtf8(UpdateTerminal(owner, *snapshot)
                             ? "{\"ok\":true}" : "{\"ok\":false}");
      }
      HWND view = reinterpret_cast<HWND>(static_cast<uintptr_t>(
          args.GetInt("viewHwnd", 0)));
      const bool attached = !g_state.shell_failed &&
          AttachTerminal(owner, view, *snapshot);
      if (attached) QueueWindowReady(owner);
      return AllocUtf8(attached ? "{\"ok\":true}" : "{\"ok\":false}");
    }

    if (name == "remoteChromeAttach") {
      if (!g_state.initialized) {
        return AllocUtf8("{\"ok\":false,\"error\":\"not_initialized\"}");
      }
      MdJsonValue args;
      if (!json_args || !MdJsonParse(json_args, &args) || !args.IsObject()) {
        return AllocUtf8("{\"ok\":false,\"error\":\"invalid_json\"}");
      }
      HWND owner = parse_owner_hwnd(args);
      if (!owner || !IsWindow(owner) ||
          g_state.session_windows.find(owner) ==
              g_state.session_windows.end()) {
        return AllocUtf8("{\"ok\":false,\"error\":\"invalid_hwnd\"}");
      }
      HWND view = nullptr;
      if (const MdJsonValue* vv = args.Find("viewHwnd"); vv && vv->IsNumber()) {
        int64_t raw = vv->AsInt(0);
        if (raw != 0) {
          view = reinterpret_cast<HWND>(static_cast<uintptr_t>(raw));
        }
      }
      double height = args.GetDouble("height", 40.0);
      HWND chrome_hwnd = nullptr;
      if (!AttachRemoteChrome(owner, view, height, &chrome_hwnd) ||
          !chrome_hwnd) {
        return AllocUtf8("{\"ok\":false,\"error\":\"attach_failed\"}");
      }
      std::string reply = "{\"ok\":true,\"chromeHwnd\":";
      reply += std::to_string(
          static_cast<int64_t>(reinterpret_cast<uintptr_t>(chrome_hwnd)));
      reply.push_back('}');
      return AllocUtf8(reply);
    }

    if (name == "remoteChromeLayout") {
      MdJsonValue args;
      if (json_args && MdJsonParse(json_args, &args) && args.IsObject()) {
        HWND owner = parse_owner_hwnd(args);
        if (owner) {
          const bool laid_out = LayoutRemoteChrome(
              owner, static_cast<int>(args.GetInt("x", 0)),
              static_cast<int>(args.GetInt("y", 0)),
              static_cast<int>(args.GetInt("w", 0)),
              static_cast<int>(args.GetInt("h", 0)),
              args.GetBool("maximized", false));
          if (laid_out) QueueWindowReady(owner);
          return AllocUtf8(laid_out ? "{\"ok\":true}" : "{\"ok\":false}");
        }
      }
      return AllocUtf8("{\"ok\":false}");
    }

    if (name == "remoteChromeSnapshot") {
      MdJsonValue args;
      if (json_args && MdJsonParse(json_args, &args) && args.IsObject()) {
        HWND owner = parse_owner_hwnd(args);
        if (owner) {
          UpdateRemoteChromeSnapshot(owner, args);
        }
      }
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "remoteChromeMenu") {
      if (!g_state.initialized) {
        return AllocUtf8("{\"ok\":false,\"error\":\"not_initialized\"}");
      }
      MdJsonValue args;
      if (!json_args || !MdJsonParse(json_args, &args) || !args.IsObject()) {
        return AllocUtf8("{\"ok\":false,\"error\":\"invalid_json\"}");
      }
      HWND owner = parse_owner_hwnd(args);
      if (!owner) {
        return AllocUtf8("{\"ok\":false,\"error\":\"unavailable\"}");
      }
      return AllocUtf8(ShowRemoteChromeMenu(owner, args)
                           ? "{\"ok\":true}"
                           : "{\"ok\":false,\"error\":\"unavailable\"}");
    }

    if (name == "remoteChromeEnablePanels") {
      if (!g_state.initialized) {
        return AllocUtf8("{\"ok\":false,\"error\":\"not_initialized\"}");
      }
      MdJsonValue args;
      if (!json_args || !MdJsonParse(json_args, &args) || !args.IsObject()) {
        return AllocUtf8("{\"ok\":false,\"error\":\"invalid_json\"}");
      }
      HWND owner = parse_owner_hwnd(args);
      if (!owner || !IsWindow(owner) ||
          g_state.session_windows.find(owner) ==
              g_state.session_windows.end()) {
        return AllocUtf8("{\"ok\":false,\"error\":\"invalid_hwnd\"}");
      }
      return AllocUtf8(EnableRemoteChromePanels(owner)
                           ? "{\"ok\":true}"
                           : "{\"ok\":false,\"error\":\"unavailable\"}");
    }

    if (name == "remoteChromePanel") {
      if (!g_state.initialized) {
        return AllocUtf8("{\"ok\":false,\"error\":\"not_initialized\"}");
      }
      MdJsonValue args;
      if (!json_args || !MdJsonParse(json_args, &args) || !args.IsObject()) {
        return AllocUtf8("{\"ok\":false,\"error\":\"invalid_json\"}");
      }
      HWND owner = parse_owner_hwnd(args);
      if (!owner) {
        return AllocUtf8("{\"ok\":false,\"error\":\"unavailable\"}");
      }
      return AllocUtf8(ShowRemotePanel(owner, args)
                           ? "{\"ok\":true}"
                           : "{\"ok\":false,\"error\":\"unavailable\"}");
    }

    if (name == "remoteChromePanelUpdate") {
      MdJsonValue args;
      if (json_args && MdJsonParse(json_args, &args) && args.IsObject()) {
        HWND owner = parse_owner_hwnd(args);
        if (owner) {
          UpdateRemotePanel(owner, args);
        }
      }
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "remoteChromePanelDismiss") {
      MdJsonValue args;
      if (json_args && MdJsonParse(json_args, &args) && args.IsObject()) {
        HWND owner = parse_owner_hwnd(args);
        if (owner) {
          DismissRemotePanel(owner, args);
        }
      }
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "remoteChromeActionDone") {
      MdJsonValue args;
      if (json_args && MdJsonParse(json_args, &args) && args.IsObject()) {
        HWND owner = parse_owner_hwnd(args);
        if (owner) {
          OnRemoteChromeActionDone(owner, args.GetInt("seq", 0));
        }
      }
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "remoteChromeRestoreCanvas") {
      MdJsonValue args;
      if (json_args && MdJsonParse(json_args, &args) && args.IsObject()) {
        HWND owner = parse_owner_hwnd(args);
        if (owner) {
          RestoreRemoteChromeCanvas(owner);
        }
      }
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "remoteChromeActivate") {
      MdJsonValue args;
      if (json_args && MdJsonParse(json_args, &args) && args.IsObject()) {
        HWND owner = parse_owner_hwnd(args);
        if (owner) {
          OnRemoteChromeWindowActivate(
              owner, args.GetBool("active", false),
              args.GetBool("clickInChrome", false),
              reinterpret_cast<HWND>(
                  static_cast<uintptr_t>(args.GetInt("nextActiveHwnd", 0))));
        }
      }
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "remoteChromeNcState") {
      MdJsonValue args;
      if (json_args && MdJsonParse(json_args, &args) && args.IsObject()) {
        HWND owner = parse_owner_hwnd(args);
        if (owner) {
          OnRemoteChromeNcState(owner, args.GetBool("maxHover", false),
                                args.GetBool("maxPressed", false));
        }
      }
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "remoteChromeDetach") {
      MdJsonValue args;
      if (json_args && MdJsonParse(json_args, &args) && args.IsObject()) {
        HWND owner = parse_owner_hwnd(args);
        if (owner) {
          DetachRemoteChrome(owner);
        }
      }
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "fileTransferAvailable") {
      return AllocUtf8(g_state.initialized ? "{\"ok\":true}"
                                           : "{\"ok\":false}");
    }

    if (name == "fileTransferAttach") {
      if (!g_state.initialized) {
        return AllocUtf8("{\"ok\":false,\"error\":\"not_initialized\"}");
      }
      MdJsonValue args;
      if (!json_args || !MdJsonParse(json_args, &args) || !args.IsObject()) {
        return AllocUtf8("{\"ok\":false,\"error\":\"invalid_json\"}");
      }
      HWND owner = parse_owner_hwnd(args);
      if (!owner || !IsWindow(owner) ||
          g_state.session_windows.find(owner) ==
              g_state.session_windows.end()) {
        return AllocUtf8("{\"ok\":false,\"error\":\"invalid_hwnd\"}");
      }
      HWND view = nullptr;
      if (const MdJsonValue* vv = args.Find("viewHwnd"); vv && vv->IsNumber()) {
        int64_t raw = vv->AsInt(0);
        if (raw != 0) {
          view = reinterpret_cast<HWND>(static_cast<uintptr_t>(raw));
        }
      }
      HWND island_hwnd = nullptr;
      if (!AttachFileTransfer(owner, view, args, &island_hwnd) ||
          !island_hwnd) {
        return AllocUtf8("{\"ok\":false,\"error\":\"attach_failed\"}");
      }
      std::string reply = "{\"ok\":true,\"islandHwnd\":";
      reply += std::to_string(
          static_cast<int64_t>(reinterpret_cast<uintptr_t>(island_hwnd)));
      reply.push_back('}');
      return AllocUtf8(reply);
    }

    if (name == "fileTransferLayout") {
      MdJsonValue args;
      if (json_args && MdJsonParse(json_args, &args) && args.IsObject()) {
        HWND owner = parse_owner_hwnd(args);
        if (owner) {
          const bool laid_out = LayoutFileTransfer(
              owner, static_cast<int>(args.GetInt("x", 0)),
              static_cast<int>(args.GetInt("y", 0)),
              static_cast<int>(args.GetInt("w", 0)),
              static_cast<int>(args.GetInt("h", 0)),
              args.GetBool("titleOnly", false),
              args.GetBool("maximized", false));
          if (laid_out) QueueWindowReady(owner);
          return AllocUtf8(laid_out ? "{\"ok\":true}" : "{\"ok\":false}");
        }
      }
      return AllocUtf8("{\"ok\":false}");
    }

    if (name == "fileTransferFocus") {
      MdJsonValue args;
      if (json_args && MdJsonParse(json_args, &args) && args.IsObject()) {
        HWND owner = parse_owner_hwnd(args);
        if (owner) {
          FocusFileTransfer(owner);
        }
      }
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "fileTransferReady") {
      MdJsonValue args;
      if (json_args && MdJsonParse(json_args, &args) && args.IsObject()) {
        HWND owner = parse_owner_hwnd(args);
        if (owner) {
          OnFileTransferReady(owner, args);
        }
      }
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "fileTransferState") {
      MdJsonValue args;
      if (json_args && MdJsonParse(json_args, &args) && args.IsObject()) {
        HWND owner = parse_owner_hwnd(args);
        if (owner) {
          OnFileTransferState(owner, args);
        }
      }
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "fileTransferJobs") {
      MdJsonValue args;
      if (json_args && MdJsonParse(json_args, &args) && args.IsObject()) {
        HWND owner = parse_owner_hwnd(args);
        if (owner) {
          OnFileTransferJobs(owner, args);
        }
      }
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "fileTransferRefresh") {
      MdJsonValue args;
      if (json_args && MdJsonParse(json_args, &args) && args.IsObject()) {
        HWND owner = parse_owner_hwnd(args);
        if (owner) {
          OnFileTransferRefresh(owner);
        }
      }
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "fileTransferDirResult") {
      MdJsonValue args;
      if (json_args && MdJsonParse(json_args, &args) && args.IsObject()) {
        HWND owner = parse_owner_hwnd(args);
        if (owner) {
          OnFileTransferDirResult(owner, args);
        }
      }
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "fileTransferSendDone") {
      MdJsonValue args;
      if (json_args && MdJsonParse(json_args, &args) && args.IsObject()) {
        HWND owner = parse_owner_hwnd(args);
        if (owner) {
          OnFileTransferSendDone(owner, args);
        }
      }
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "fileTransferActionError") {
      MdJsonValue args;
      if (json_args && MdJsonParse(json_args, &args) && args.IsObject()) {
        HWND owner = parse_owner_hwnd(args);
        if (owner) {
          OnFileTransferActionError(owner, args);
        }
      }
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "fileTransferOverwrite") {
      if (!g_state.initialized) {
        return AllocUtf8("{\"ok\":false,\"error\":\"not_initialized\"}");
      }
      MdJsonValue args;
      if (!json_args || !MdJsonParse(json_args, &args) || !args.IsObject()) {
        return AllocUtf8("{\"ok\":false,\"error\":\"invalid_json\"}");
      }
      HWND owner = parse_owner_hwnd(args);
      if (!owner) {
        return AllocUtf8("{\"ok\":false,\"error\":\"unavailable\"}");
      }
      return AllocUtf8(ShowFileTransferOverwrite(owner, args)
                           ? "{\"ok\":true}"
                           : "{\"ok\":false,\"error\":\"unavailable\"}");
    }

    if (name == "fileTransferConflictDone") {
      MdJsonValue args;
      if (json_args && MdJsonParse(json_args, &args) && args.IsObject()) {
        HWND owner = parse_owner_hwnd(args);
        if (owner) {
          OnFileTransferConflictDone(owner);
        }
      }
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "fileTransferActivate") {
      MdJsonValue args;
      if (json_args && MdJsonParse(json_args, &args) && args.IsObject()) {
        HWND owner = parse_owner_hwnd(args);
        if (owner) {
          OnFileTransferWindowActivate(owner, args.GetBool("active", false));
        }
      }
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "fileTransferNcState") {
      MdJsonValue args;
      if (json_args && MdJsonParse(json_args, &args) && args.IsObject()) {
        HWND owner = parse_owner_hwnd(args);
        if (owner) {
          OnFileTransferNcState(owner, args.GetBool("maxHover", false),
                                args.GetBool("maxPressed", false));
        }
      }
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "fileTransferDetach") {
      MdJsonValue args;
      if (json_args && MdJsonParse(json_args, &args) && args.IsObject()) {
        HWND owner = parse_owner_hwnd(args);
        if (owner) {
          DetachFileTransfer(owner);
        }
      }
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "sessionCapabilities") {
      if (!g_state.initialized) {
        return AllocUtf8("{}");
      }
      MdJsonValue args;
      if (!json_args || !MdJsonParse(json_args, &args) || !args.IsObject()) {
        return AllocUtf8("{}");
      }
      HWND owner = parse_owner_hwnd(args);
      if (!owner || !IsWindow(owner) ||
          g_state.session_windows.find(owner) ==
              g_state.session_windows.end()) {
        return AllocUtf8("{}");
      }
      return AllocUtf8(
          "{\"alert\":true,\"menu\":true,\"toast\":true,"
          "\"remoteConnecting\":true,\"sessionCards\":true}");
    }

    if (name == "alert") {
      if (!g_state.initialized) {
        return AllocUtf8("{\"ok\":false,\"error\":\"not_initialized\"}");
      }
      MdJsonValue args;
      if (!json_args || !MdJsonParse(json_args, &args) || !args.IsObject()) {
        return AllocUtf8("{\"ok\":false,\"error\":\"invalid_json\"}");
      }
      HWND owner = resolve_target_hwnd(args);
      if (!owner) {
        return AllocUtf8("{\"ok\":false,\"error\":\"unavailable\"}");
      }
      return AllocUtf8(ShowNativeAlert(owner, args)
                           ? "{\"ok\":true}"
                           : "{\"ok\":false,\"error\":\"unavailable\"}");
    }

    if (name == "dismissAlerts") {
      MdJsonValue args;
      if (json_args) {
        MdJsonParse(json_args, &args);
      }
      bool specified = false;
      HWND owner = parse_owner_hwnd(args, &specified);
      if (!specified) {
        owner = g_state.host_hwnd;
      }
      if (owner) {
        DismissNativeAlerts(owner, args);
      }
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "popUpMenu") {
      if (!g_state.initialized) {
        return AllocUtf8("{\"ok\":false,\"error\":\"not_initialized\"}");
      }
      MdJsonValue args;
      if (!json_args || !MdJsonParse(json_args, &args) || !args.IsObject()) {
        return AllocUtf8("{\"ok\":false,\"error\":\"invalid_json\"}");
      }
      HWND owner = resolve_target_hwnd(args);
      if (!owner) {
        return AllocUtf8("{\"ok\":false,\"error\":\"unavailable\"}");
      }
      return AllocUtf8(ShowNativePopUpMenu(owner, args)
                           ? "{\"ok\":true}"
                           : "{\"ok\":false,\"error\":\"unavailable\"}");
    }

    if (name == "toast") {
      if (!g_state.initialized) {
        return AllocUtf8("false");
      }
      MdJsonValue args;
      if (!json_args || !MdJsonParse(json_args, &args) || !args.IsObject()) {
        return AllocUtf8("false");
      }
      HWND owner = resolve_target_hwnd(args);
      if (!owner) {
        return AllocUtf8("false");
      }
      return AllocUtf8(ShowNativeToast(owner, args) ? "true" : "false");
    }

    if (name == "settingsShow") {
      if (!g_state.initialized || !g_state.host_hwnd) {
        return AllocUtf8("false");
      }
      MdJsonValue state;
      if (!json_args || !MdJsonParse(json_args, &state) || !state.IsObject()) {
        return AllocUtf8("false");
      }
      return AllocUtf8(ShowSettingsWindow(state) ? "true" : "false");
    }

    if (name == "settingsUpdate") {
      if (!g_state.initialized) {
        return AllocUtf8("{\"ok\":false,\"error\":\"not_initialized\"}");
      }
      MdJsonValue state;
      if (!json_args || !MdJsonParse(json_args, &state) || !state.IsObject()) {
        return AllocUtf8("{\"ok\":false,\"error\":\"invalid_json\"}");
      }
      UpdateSettingsWindow(state);
      return AllocUtf8("{\"ok\":true}");
    }

    if (name == "settingsClose") {
      bool closed = CloseSettingsWindow(/*emit_closed=*/true);
      return AllocUtf8(closed ? "true" : "false");
    }

    if (name == "ping") {
      std::string reply = "{\"ok\":true,\"phase\":\"W9\",\"abi\":\""
                          MD_WINUI_ABI "\",\"attached\":";
      reply += (g_state.sidebar_hwnd && g_state.topbar_hwnd && g_state.page_hwnd)
                   ? "true"
                   : "false";
      reply += ",\"mica\":";
      reply += (g_state.mica_sidebar || g_state.mica_topbar) ? "true" : "false";
      reply += ",\"on\":";
      reply += g_state.shell_on ? "true" : "false";
      reply += ",\"settingsOpen\":";
      reply += IsSettingsWindowOpen() ? "true" : "false";
      reply += ",\"sessionWindows\":";
      reply += std::to_string(g_state.session_windows.size());
      reply += ",\"remoteChromes\":";
      reply += std::to_string(GetRemoteChromeCount());
      reply += ",\"remotePanels\":";
      reply += std::to_string(GetActiveRemotePanelCount());
      reply += ",\"sessionSheets\":";
      reply += std::to_string(GetSessionSheetCount());
      reply += ",\"fileTransfers\":";
      reply += std::to_string(GetFileTransferCount());
      reply += "}";
      return AllocUtf8(reply);
    }

    if (name == "focusPage") {
      if (!g_state.hide_flutter || !g_state.page_source) {
        return AllocUtf8("false");
      }
      if (auto modal = GetMainWindowModalSource()) {
        return AllocUtf8(FocusIslandOnActivation(modal) ? "true" : "false");
      }
      const bool moved = FocusIslandOnActivation(g_state.page_source) ||
                         FocusIslandOnActivation(g_state.sidebar_source) ||
                         FocusIslandOnActivation(g_state.topbar_source);
      return AllocUtf8(moved ? "true" : "false");
    }

    if (name == "focus") {
      const auto& source = g_state.gallery_header ? g_state.topbar_source
                                                   : g_state.sidebar_source;
      if (!source) {
        return AllocUtf8("{\"ok\":false,\"error\":\"not_attached\"}");
      }
      auto reason = MUXH::XamlSourceFocusNavigationReason::First;
      if (json_args && std::strstr(json_args, "\"last\"") != nullptr) {
        reason = MUXH::XamlSourceFocusNavigationReason::Last;
      }
      MUXH::XamlSourceFocusNavigationRequest request(reason);
      auto result = source.NavigateFocus(request);
      return AllocUtf8(result.WasFocusMoved() ? "{\"ok\":true,\"moved\":true}"
                                              : "{\"ok\":true,\"moved\":false}");
    }

    return AllocUtf8("{\"ok\":false,\"error\":\"unimplemented\"}");
  } catch (const winrt::hresult_error& e) {
    if (shell_call) FailShell("md_winui_call failed", e.code());
    else LogHresult("md_winui_call failed", e.code());
    return AllocUtf8("{\"ok\":false,\"error\":\"winrt_exception\"}");
  } catch (...) {
    if (shell_call) FailShell("md_winui_call threw an unexpected exception", E_FAIL);
    else LogDebug("md_winui_call failed with unknown exception.");
    return AllocUtf8("{\"ok\":false,\"error\":\"exception\"}");
  }
}

MD_WINUI_API char* md_winui_call(const char* method, const char* json_args) {
  if (!method) return AllocUtf8("{\"ok\":false,\"error\":\"null_method\"}");
  const std::string_view name(method);
  const bool shell_call = name == "shellConfig" || name == "shellUpdate";
  if (shell_call) {
    g_state.shell_step = name == "shellConfig" ? "shellConfig" : "shellUpdate";
  }
  char* reply = GuardWinuiSeh([&] { return CallWinui(name, json_args); });
  if (shell_call && g_state.shell_failed) {
    std::free(reply);
    return nullptr;
  }
  return reply;
}

MD_WINUI_API void md_winui_free(void* ptr) {
  std::free(ptr);
}

MD_WINUI_API int md_winui_drag_overlay_view_v1(
    HWND hwnd, const md_drag_overlay::ViewContent* content) {
  if (!content) {
    md_drag_overlay::winui::Close(hwnd);
    return 1;
  }
  if (!g_state.initialized || g_state.shell_failed) return 0;
  return GuardWinuiSeh([&] {
    try {
      md_drag_overlay::winui::Update(hwnd, *content);
      QueueWindowReady(hwnd);
      return 1;
    } catch (const winrt::hresult_error& e) {
      LogHresult("WinUI drag overlay presentation failed", e.code());
    } catch (...) {
      LogHresult("WinUI drag overlay presentation failed", E_FAIL);
    }
    return 0;
  });
}

MD_WINUI_API int md_winui_pretranslate(MSG* msg) {
  if (!msg || !g_state.initialized || g_state.shell_failed ||
      !g_state.content_pretranslate) {
    return 0;
  }
  try {
    if (!g_state.shell_on && !IsSettingsWindowOpen() &&
        !IsAnyDialogWindowOpen() && !HasAnyRemoteChrome() &&
        !HasAnyFileTransfer() && !HasAnySessionSheet() && !HasAnyTerminal() &&
        !md_drag_overlay::winui::IsVisible()) {
      return 0;
    }
    if (IsRemoteChromeFlutterViewHwnd(msg->hwnd) ||
        IsFileTransferFlutterViewHwnd(msg->hwnd) ||
        IsTerminalFlutterViewHwnd(msg->hwnd)) {
      return 0;
    }
    return GuardWinuiSeh([&] { return g_state.content_pretranslate(msg) ? 1 : 0; });
  } catch (...) {
    return 0;
  }
}

static int ShutdownWinui() {
  if (g_state.lifetime) {
    g_state.lifetime->store(false);
    g_state.lifetime.reset();
  }
  StopAppearance();

  g_state.event_cb = nullptr;
  g_state.event_ctx = nullptr;

  try {
    DetachIslands();
  } catch (...) {
    LogDebug("WinUI island cleanup failed.");
  }
  g_state.session_windows.clear();
  md_drag_overlay::winui::Close();

  if (g_state.xaml_manager) {
    try {
      g_state.xaml_manager.Close();
    } catch (...) {
    }
    g_state.xaml_manager = nullptr;
  }

  g_state.unhandled_exception_revoker.revoke();
  g_state.app = nullptr;

  if (g_state.dispatcher_controller) {
    try {
      auto shutdown_op = g_state.dispatcher_controller.ShutdownQueueAsync();
      (void)shutdown_op;
    } catch (...) {
    }
    g_state.dispatcher_controller = nullptr;
  }
  g_state.dispatcher_queue = nullptr;

  g_state.content_pretranslate = nullptr;
  if (g_state.windowing_core_owned) {
    FreeLibrary(g_state.windowing_core_owned);
    g_state.windowing_core_owned = nullptr;
  }

  g_state.initialized = false;
  g_state.startup_ready_queued = false;

  if (g_state.apartment_initialized) {
    winrt::uninit_apartment();
    g_state.apartment_initialized = false;
  }

  return 0;
}

MD_WINUI_API void md_winui_shutdown(void) {
  g_state.shell_step = "WinUI shutdown";
  GuardWinuiSeh(ShutdownWinui);
  // An unfinished startup leaves the marker for the next launch.
  if (HANDLE marker = std::exchange(g_state.startup_marker, INVALID_HANDLE_VALUE);
      marker != INVALID_HANDLE_VALUE) {
    CloseHandle(marker);
  }
}

}  // extern "C"
