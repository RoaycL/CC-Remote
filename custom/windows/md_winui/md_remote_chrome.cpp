#include "pch.h"

#include "md_caption_press.h"
#include "md_json.h"
#include "md_open_session_icon.h"
#include "md_session_palette.h"
#include "md_symbols.h"
#include "md_winui_internal.h"
#include "md_device_gallery.h"
#include "resource.h"

#include <commctrl.h>

#pragma comment(lib, "comctl32.lib")

namespace md_winui_internal {

namespace {

namespace MUC = winrt::Microsoft::UI::Content;
namespace MUXA = winrt::Microsoft::UI::Xaml::Automation;
namespace MUXH = winrt::Microsoft::UI::Xaml::Hosting;
namespace MUXM = winrt::Microsoft::UI::Xaml::Markup;

// UU Remote Windows 4.50 session title bar palette (GameViewer.exe ThemeColor
// table @0x40fece0..0x40ff050, QRC multi_screen/*.svg, control/signal_small_*.svg,
// and 23-win-session-titlebar.png).
constexpr WUI::Color kBarBgActive{255, 0xE9, 0xEC, 0xF1};    // @0x40fef2c
constexpr WUI::Color kBarBgInactive{255, 0xD7, 0xDC, 0xE0};  // @0x40feda0
constexpr WUI::Color kTabActiveBg{255, 0xFF, 0xFF, 0xFF};
constexpr WUI::Color kTabHoverBg{0x14, 0x00, 0x00, 0x00};     // black 0.08
constexpr WUI::Color kTabPressedBg{0x20, 0x00, 0x00, 0x00};   // black 0.125
constexpr WUI::Color kTabDivider{0x24, 0x00, 0x00, 0x00};
constexpr WUI::Color kTabText{255, 0x04, 0x0B, 0x18};         // @0x40fece0
constexpr WUI::Color kTabTextInactive{0xCC, 0x04, 0x0B, 0x18};
constexpr WUI::Color kTabCloseFg{0xE6, 0x00, 0x00, 0x00};     // item_close_normal 0.9
constexpr WUI::Color kTabCloseHoverBg{0x1F, 0x00, 0x00, 0x00};
constexpr WUI::Color kTabClosePressedBg{0x33, 0x00, 0x00, 0x00};

constexpr WUI::Color kToolFg{0xE6, 0x04, 0x0B, 0x18};
constexpr WUI::Color kToolDisabledFg{0x59, 0x04, 0x0B, 0x18};
constexpr WUI::Color kToolHoverBg{0x14, 0x00, 0x00, 0x00};    // black 0.08
constexpr WUI::Color kToolPressedBg{0x24, 0x00, 0x00, 0x00};  // black 0.14
constexpr WUI::Color kDisconnectHoverBg{0x18, 0xE7, 0x10, 0x23};
constexpr WUI::Color kDisconnectPressedBg{0x28, 0xE7, 0x10, 0x23};
constexpr WUI::Color kCaptionFg{0xE6, 0x00, 0x00, 0x00};         // black 0.9
constexpr WUI::Color kCaptionHoverBg{0x14, 0x00, 0x00, 0x00};    // black 0.08
constexpr WUI::Color kCaptionPressedBg{0x24, 0x00, 0x00, 0x00};  // black 0.14
constexpr WUI::Color kCaptionPressedFg{0x99, 0x00, 0x00, 0x00};  // black 0.6
constexpr WUI::Color kCloseHoverBg{0xCC, 0xE7, 0x10, 0x23};      // #E71023 @ 0.8
constexpr WUI::Color kClosePressedBg{255, 0xF2, 0x71, 0x7B};     // #F2717B

constexpr WUI::Color kSignalStrong{255, 0x00, 0xB6, 0x75};       // signal_small_strong
constexpr WUI::Color kSignalMid{255, 0xE5, 0x7C, 0x00};          // signal_small_mid
constexpr WUI::Color kSignalBad{255, 0xED, 0x29, 0x3A};          // signal_small_bad
constexpr WUI::Color kSignalInactiveBar{0x1A, 0x00, 0x00, 0x00}; // black 0.1
constexpr WUI::Color kSignalMutedText{255, 0x8A, 0x8D, 0x91};

constexpr double kCaptionButtonLogicalWidth = 46.0;
constexpr int kTopResizeLogicalPx = 5;
constexpr int kFullscreenDockLogicalHeight = 176;

struct ToolDef {
  const char* action;
  const char* symbol;
  bool destructive;
};

constexpr ToolDef kFullscreenTools[] = {
    {"display", "display", false},
    {"keys", "keyboard", false},
    {"files", "folder", false},
    {"terminal", "terminal", false},
    {"clipboard", "doc.on.clipboard", false},
    {"screenshot", "camera", false},
    {"quality", "slider.horizontal.3", false},
    {"more", "ellipsis", false},
};

struct FullscreenDock {
  MUXH::DesktopWindowXamlSource source{nullptr};
  HWND hwnd = nullptr;
  MUXC::Border toolbar{nullptr};
  MUXC::Button handle{nullptr};
  MUXC::Button peer{nullptr};
  MUXC::TextBlock name{nullptr};
  MUXC::StackPanel status{nullptr};
  MUXC::TextBlock status_text{nullptr};
  MUXC::Button disconnect{nullptr};
  SessionPalette palette;
  struct Tool {
    std::string action;
    MUXC::Button button;
    MUXC::TextBlock label;
    MUXC::FontIcon icon;
  };
  std::vector<Tool> tools;
  std::string expand_label;
  std::string collapse_label;
  bool hide_floating_ball = false;
};

struct ChromeTabRow {
  std::string session_id;
  std::string name;
  int64_t unread = 0;
  int64_t gallery_connected_at = 0;

  bool operator==(const ChromeTabRow& other) const {
    return session_id == other.session_id && name == other.name &&
           unread == other.unread;
  }
  bool operator!=(const ChromeTabRow& other) const { return !(*this == other); }
};

struct RemoteChromeInstance {
  HWND owner_hwnd = nullptr;
  HWND view_hwnd = nullptr;
  HWND chrome_hwnd = nullptr;

  double logical_height = 40.0;
  bool fullscreen = false;
  bool maximized = false;
  bool window_active = true;
  bool max_nc_hover = false;
  bool max_nc_pressed = false;
  bool panels_enabled = false;
  bool last_ready = false;

  CaptionPress caption_press;
  MUXI::Pointer drag_pointer{nullptr};
  uint64_t last_drag_click_ms = 0;
  POINT last_drag_click_pt{0, 0};

  MUXH::DesktopWindowXamlSource source{nullptr};
  MUXC::Grid root_grid{nullptr};
  MUXC::Grid drag_area{nullptr};
  MUXC::Border brand_icon_host{nullptr};
  MUXC::ScrollViewer tab_scroll{nullptr};
  MUXC::StackPanel tabs_host{nullptr};
  MUXC::StackPanel actions_host{nullptr};
  MUXC::Button signal_btn{nullptr};
  MUXC::StackPanel signal_panel{nullptr};
  MUXC::Border signal_bars[4]{nullptr, nullptr, nullptr, nullptr};
  MUXC::TextBlock signal_text{nullptr};
  MUXC::StackPanel tools_host{nullptr};
  MUXC::Grid caption_sep{nullptr};
  MUXC::StackPanel caption_buttons_host{nullptr};
  MUXC::Button min_btn{nullptr};
  MUXC::Button max_btn{nullptr};
  MUXC::FontIcon max_glyph{nullptr};
  MUXC::Button close_btn{nullptr};
  FullscreenDock dock;

  MUXC::Button control_center{nullptr};
  MUXC::TextBlock control_label{nullptr};

  MUX::UIElement::PointerPressed_revoker drag_pressed_revoker;
  MUX::UIElement::PointerMoved_revoker drag_moved_revoker;
  MUX::UIElement::PointerReleased_revoker drag_released_revoker;
  MUX::UIElement::PointerCanceled_revoker drag_canceled_revoker;
  MUX::UIElement::PointerCaptureLost_revoker drag_lost_revoker;
  MUX::UIElement::PointerWheelChanged_revoker scroll_wheel_revoker;
  MUXC::Button::Click_revoker signal_click_revoker;
  MUXC::Button::Click_revoker min_click_revoker;
  MUXC::Button::Click_revoker max_click_revoker;
  MUXC::Button::Click_revoker close_click_revoker;

  // Snapshot diff state.
  struct TabText {
    MUXC::Button button;
    MUXC::TextBlock label;
  };
  std::vector<ChromeTabRow> rows;
  std::vector<TabText> tab_text;
  MdJsonValue last_tool_labels;
  std::string last_signal_status;
  std::string last_signal_label;
  std::string selected;
  std::string close_label;

  // Pending Dart action state (mirrors MdRemoteChrome.swift pending tuple).
  bool pending_active = false;
  int64_t next_action_seq = 1;
  int64_t pending_seq = 0;
  std::string pending_session_id;
  MUX::FrameworkElement pending_anchor{nullptr};
  bool pending_align_right = true;

  // Active MenuFlyout state.
  MUXC::MenuFlyout active_flyout{nullptr};
  int64_t active_menu_request_id = 0;
  bool active_menu_replied = false;
  MUXCP::FlyoutBase::Closed_revoker flyout_closed_revoker;
  MUD::DispatcherQueueTimer menu_grace_timer{nullptr};
  MUD::DispatcherQueueTimer::Tick_revoker menu_grace_revoker;

  // Published canvasFocus deduplication.
  bool has_published_focus = false;
  bool last_canvas_focused = false;
};

std::unordered_map<HWND, std::shared_ptr<RemoteChromeInstance>> g_chromes;

UINT QueryHwndDpi(HWND hwnd) {
  using GetDpiForWindowFn = UINT(WINAPI*)(HWND);
  HMODULE user32 = GetModuleHandleW(L"user32.dll");
  if (user32) {
    auto fn = reinterpret_cast<GetDpiForWindowFn>(
        GetProcAddress(user32, "GetDpiForWindow"));
    if (fn) {
      UINT dpi = fn(hwnd);
      if (dpi > 0) {
        return dpi;
      }
    }
  }
  HDC dc = GetDC(hwnd);
  if (dc) {
    int dpi = GetDeviceCaps(dc, LOGPIXELSX);
    ReleaseDC(hwnd, dc);
    if (dpi > 0) {
      return static_cast<UINT>(dpi);
    }
  }
  return 96;
}

void SetAccessibilityName(MUX::DependencyObject const& target,
                          std::string_view text) {
  if (!target || text.empty()) {
    return;
  }
  try {
    MUXA::AutomationProperties::SetName(target, Utf8ToWide(text));
  } catch (...) {
  }
}

void StyleNonFocusableButton(MUXC::Button const& btn,
                             WUI::Color normal_bg,
                             WUI::Color hover_bg,
                             WUI::Color pressed_bg,
                             WUI::Color normal_fg,
                             WUI::Color hover_fg,
                             WUI::Color pressed_fg,
                             WUI::Color disabled_fg) {
  btn.IsTabStop(false);
  btn.AllowFocusOnInteraction(false);
  StyleFlatButton(btn, normal_bg, hover_bg, pressed_bg, normal_fg, hover_fg,
                  pressed_fg);
  auto clear = Brush(kColorTransparent);
  auto res = btn.Resources();
  res.Insert(winrt::box_value(L"ButtonBackgroundDisabled"), clear);
  res.Insert(winrt::box_value(L"ButtonBorderBrushDisabled"), clear);
  res.Insert(winrt::box_value(L"ButtonForegroundDisabled"), Brush(disabled_fg));
}

bool IsOwnerForeground(HWND owner_hwnd) {
  if (!owner_hwnd || !IsWindow(owner_hwnd) || !IsWindowVisible(owner_hwnd) ||
      IsIconic(owner_hwnd)) {
    return false;
  }
  HWND fg = GetForegroundWindow();
  return fg == owner_hwnd || (fg != nullptr && IsChild(owner_hwnd, fg));
}

bool IsOwnerOrOwnedWindow(HWND owner_hwnd, HWND window) {
  if (window == owner_hwnd || (window && IsChild(owner_hwnd, window))) {
    return true;
  }
  if (!owner_hwnd || !IsWindow(owner_hwnd) || !IsWindowVisible(owner_hwnd) ||
      IsIconic(owner_hwnd)) {
    return false;
  }
  for (int depth = 0; window != nullptr && depth < 6; ++depth) {
    HWND owner = GetWindow(window, GW_OWNER);
    if (!owner) {
      break;
    }
    if (owner == owner_hwnd || IsChild(owner_hwnd, owner)) {
      return true;
    }
    window = owner;
  }
  return false;
}

bool IsOwnerOrOwnedForeground(HWND owner_hwnd) {
  return owner_hwnd && IsWindow(owner_hwnd) && IsWindowVisible(owner_hwnd) &&
         !IsIconic(owner_hwnd) &&
         IsOwnerOrOwnedWindow(owner_hwnd, GetForegroundWindow());
}

bool CanUseCanvas(const RemoteChromeInstance& c) {
  if (!c.owner_hwnd || !c.view_hwnd || !IsWindow(c.owner_hwnd) ||
      !IsWindow(c.view_hwnd)) {
    return false;
  }
  if (!c.window_active && !IsOwnerForeground(c.owner_hwnd)) {
    return false;
  }
  if (c.pending_active || c.active_flyout != nullptr ||
      HasActiveRemotePanel(c.owner_hwnd) ||
      IsWindowModalAlertOpen(c.owner_hwnd) ||
      IsWindowSessionSheetOpen(c.owner_hwnd)) {
    return false;
  }
  return IsOwnerForeground(c.owner_hwnd);
}

void PublishCanvasFocus(RemoteChromeInstance& c, bool focused) {
  if (c.has_published_focus && c.last_canvas_focused == focused) {
    return;
  }
  c.has_published_focus = true;
  c.last_canvas_focused = focused;
  EmitRemoteChromeCanvasFocus(c.owner_hwnd, focused);
}

void RestoreCanvasNow(RemoteChromeInstance& c) {
  if (!CanUseCanvas(c)) {
    return;
  }
  if (GetFocus() != c.view_hwnd) {
    SetFocus(c.view_hwnd);
  }
  if (c.chrome_hwnd && GetFocus() == c.view_hwnd && CanUseCanvas(c)) {
    PublishCanvasFocus(c, true);
  }
}

void ScheduleRestoreCanvas(HWND owner_hwnd) {
  auto it = g_chromes.find(owner_hwnd);
  if (it == g_chromes.end()) {
    return;
  }
  auto dq = GetDispatcherQueue();
  auto restore = [weak = std::weak_ptr<RemoteChromeInstance>(it->second)]() {
    if (auto chrome = weak.lock(); chrome && chrome->chrome_hwnd) {
      RestoreCanvasNow(*chrome);
    }
  };
  try {
    if (dq && dq.TryEnqueue([restore]() { restore(); })) return;
  } catch (const winrt::hresult_error& e) {
    LogHresult("Queue canvas focus restore failed", e.code());
  }
  restore();
}

void CancelMenuGraceTimer(RemoteChromeInstance& c) {
  c.menu_grace_revoker.revoke();
  if (c.menu_grace_timer) {
    try {
      c.menu_grace_timer.Stop();
    } catch (...) {
    }
    c.menu_grace_timer = nullptr;
  }
}

void ResolveActiveChromeMenu(RemoteChromeInstance& c,
                             const int64_t* chosen_id) {
  CancelMenuGraceTimer(c);
  c.flyout_closed_revoker.revoke();
  auto flyout = std::move(c.active_flyout);
  c.active_flyout = nullptr;
  int64_t req_id = c.active_menu_request_id;
  bool should_reply = !c.active_menu_replied && req_id > 0;
  c.active_menu_replied = true;
  c.active_menu_request_id = 0;

  if (should_reply) {
    EmitRemoteChromeMenuResult(c.owner_hwnd, req_id, chosen_id);
  }
  if (flyout) {
    try {
      flyout.Hide();
    } catch (...) {
    }
  }
}

void CloseActiveChromeMenu(RemoteChromeInstance& c) {
  if (c.active_flyout || (!c.active_menu_replied && c.active_menu_request_id > 0)) {
    ResolveActiveChromeMenu(c, nullptr);
  }
}

void UpdateBarBackground(RemoteChromeInstance& c) {
  if (!c.root_grid) {
    return;
  }
  try {
    c.root_grid.Background(
        Brush(c.window_active ? kBarBgActive : kBarBgInactive));
  } catch (...) {
  }
}

void UpdateMaximizeVisual(RemoteChromeInstance& c) {
  if (!c.max_btn) {
    return;
  }
  try {
    if (c.max_glyph) {
      c.max_glyph.Glyph(c.maximized ? L"\uE923" : L"\uE922");
    }
    const auto label = c.last_tool_labels.GetString(c.maximized ? "restore" : "maximize");
    SetTooltipIfNonEmpty(c.max_btn, label);
    SetAccessibilityName(c.max_btn, label);
    if (c.max_nc_pressed) {
      c.max_btn.Background(Brush(kCaptionPressedBg));
      c.max_btn.Foreground(Brush(kCaptionPressedFg));
    } else if (c.max_nc_hover) {
      c.max_btn.Background(Brush(kCaptionHoverBg));
      c.max_btn.Foreground(Brush(kCaptionFg));
    } else {
      c.max_btn.Background(Brush(kColorTransparent));
      c.max_btn.Foreground(Brush(kCaptionFg));
    }
  } catch (...) {
  }
}

void UpdateFullscreenVisual(RemoteChromeInstance& c) {
  auto vis =
      c.fullscreen ? MUX::Visibility::Collapsed : MUX::Visibility::Visible;
  try {
    if (c.caption_sep) {
      c.caption_sep.Visibility(vis);
    }
    if (c.caption_buttons_host) {
      c.caption_buttons_host.Visibility(vis);
    }
    if (c.fullscreen) {
      c.max_nc_hover = false;
      c.max_nc_pressed = false;
      UpdateMaximizeVisual(c);
    }
  } catch (...) {
  }
}

void PerformAction(RemoteChromeInstance& c,
                   const std::string& action,
                   const std::string& session_id,
                   MUX::FrameworkElement const& anchor,
                   bool align_right) {
  if (!CanUseCanvas(c)) {
    return;
  }
  c.pending_active = true;
  c.pending_seq = c.next_action_seq++;
  c.pending_session_id = session_id;
  c.pending_anchor = anchor;
  c.pending_align_right = align_right;
  PublishCanvasFocus(c, false);
  EmitRemoteChromeAction(c.owner_hwnd, c.pending_seq, session_id, action);
}

void SetDockExpanded(FullscreenDock& dock, bool expanded) {
  dock.toolbar.Visibility(expanded ? MUX::Visibility::Visible
                                   : MUX::Visibility::Collapsed);
  dock.handle.Visibility(expanded || !dock.hide_floating_ball
      ? MUX::Visibility::Visible : MUX::Visibility::Collapsed);
  const auto& label = expanded ? dock.collapse_label : dock.expand_label;
  SetTooltipIfNonEmpty(dock.handle, label);
  SetAccessibilityName(dock.handle, label);
}

constexpr SessionPaint kDockInk{{255, 0x1C, 0x23, 0x20}, session_night::text};
constexpr SessionPaint kDockDanger{{255, 0xB3, 0x26, 0x1E}, session_night::danger};
constexpr SessionPaint kDockHover{kToolHoverBg, session_night::raised};
constexpr SessionPaint kDockPressed{kToolPressedBg, session_night::outline};

void StyleFullscreenButton(const MUXC::Button& button,
                           const SessionPalette& palette,
                           SessionPaint background, SessionPaint hover,
                           SessionPaint pressed, SessionPaint foreground) {
  button.IsTabStop(false);
  button.AllowFocusOnInteraction(false);
  StyleSessionButton(button, palette, background, hover, pressed,
                     foreground, foreground, foreground);
  const auto resources = button.Resources();
  const auto clear = Brush(kColorTransparent);
  resources.Insert(winrt::box_value(L"ButtonBackgroundDisabled"), clear);
  resources.Insert(winrt::box_value(L"ButtonBorderBrushDisabled"), clear);
  resources.Insert(winrt::box_value(L"ButtonForegroundDisabled"),
                   palette({kToolDisabledFg, session_night::muted}));
}

LRESULT CALLBACK FullscreenDockSubclassProc(HWND hwnd, UINT msg, WPARAM wparam,
                                           LPARAM lparam, UINT_PTR id,
                                           DWORD_PTR data) {
  auto& dock = reinterpret_cast<RemoteChromeInstance*>(data)->dock;
  if (msg == WM_NCDESTROY) {
    RemoveWindowSubclass(hwnd, &FullscreenDockSubclassProc, id);
    dock.hwnd = nullptr;
  } else if (msg == WM_NCHITTEST) {
    // Pass input outside the toolbar and handle to the Flutter canvas.
    POINT point{static_cast<SHORT>(LOWORD(lparam)),
                static_cast<SHORT>(HIWORD(lparam))};
    ScreenToClient(hwnd, &point);
    const double scale = QueryHwndDpi(hwnd) / 96.0;
    auto hit = [&](const MUX::FrameworkElement& element) {
      if (element.Visibility() != MUX::Visibility::Visible ||
          !element.IsLoaded()) return false;
      auto origin = element.TransformToVisual(nullptr).TransformPoint({0, 0});
      const double x = point.x / scale - origin.X;
      const double y = point.y / scale - origin.Y;
      return x >= 0 && y >= 0 && x < element.ActualWidth() &&
             y < element.ActualHeight();
    };
    try {
      if (!hit(dock.toolbar) && !hit(dock.handle)) return HTTRANSPARENT;
    } catch (const winrt::hresult_error&) {
      return HTTRANSPARENT;
    }
  }
  return DefSubclassProc(hwnd, msg, wparam, lparam);
}

bool AttachFullscreenDock(RemoteChromeInstance& c) {
  auto resources = c.root_grid.Resources();
  auto key = winrt::box_value(L"FullscreenDockTemplate");
  if (!resources.HasKey(key)) return false;
  auto root = resources.Lookup(key).as<MUX::DataTemplate>().LoadContent()
                  .as<MUX::FrameworkElement>();
  FullscreenDock dock;
  dock.palette.Bind(root);
  dock.toolbar = root.FindName(L"FullscreenToolbar").try_as<MUXC::Border>();
  dock.handle = root.FindName(L"FullscreenHandle").try_as<MUXC::Button>();
  dock.peer = root.FindName(L"FullscreenPeer").try_as<MUXC::Button>();
  dock.name = root.FindName(L"FullscreenPeerName").try_as<MUXC::TextBlock>();
  dock.status = root.FindName(L"FullscreenStatus").try_as<MUXC::StackPanel>();
  dock.status_text = root.FindName(L"FullscreenStatusText").try_as<MUXC::TextBlock>();
  dock.disconnect = root.FindName(L"FullscreenDisconnect").try_as<MUXC::Button>();
  auto tools = root.FindName(L"FullscreenTools").try_as<MUXC::StackPanel>();
  if (!dock.toolbar || !dock.handle || !dock.peer || !dock.name ||
      !dock.status || !dock.status_text || !dock.disconnect || !tools) {
    return false;
  }
  dock.toolbar.Translation({0, 0, 16});

  auto add_action = [owner = c.owner_hwnd](const MUXC::Button& button,
                                         std::string action) {
    button.Click([owner, action = std::move(action)](
                     auto const& sender, auto const&) {
      auto it = g_chromes.find(owner);
      if (it != g_chromes.end() && it->second->fullscreen &&
          !it->second->selected.empty()) {
        auto& chrome = *it->second;
        PerformAction(chrome, action, chrome.selected,
                      sender.template as<MUX::FrameworkElement>(), true);
      }
    });
  };

  StyleFullscreenButton(dock.peer, dock.palette, kColorTransparent, kDockHover,
                        kDockPressed, kDockInk);
  add_action(dock.peer, "info");
  StyleFullscreenButton(
      dock.disconnect, dock.palette, {{255, 0xFB, 0xE9, 0xE7}, session_night::danger_fill},
      {kDisconnectHoverBg, {255, 0x53, 0x2A, 0x22}},
      {kDisconnectPressedBg, {255, 0x63, 0x33, 0x28}}, kDockDanger);
  dock.disconnect.FontFamily(UiFont());
  dock.disconnect.FontSize(14);
  dock.disconnect.FontWeight(kWeightBold);
  add_action(dock.disconnect, "close");

  for (const auto& tool : kFullscreenTools) {
    MUXC::Button button;
    button.Width(62);
    button.Height(64);
    button.Padding(MUX::Thickness{4, 0, 4, 0});
    button.CornerRadius(UniformRadius(14));
    button.HorizontalContentAlignment(MUX::HorizontalAlignment::Center);
    button.VerticalContentAlignment(MUX::VerticalAlignment::Center);
    StyleFullscreenButton(button, dock.palette, kColorTransparent, kDockHover,
                          kDockPressed, kDockInk);
    MUXC::StackPanel stack;
    stack.Spacing(5);
    MUXC::FontIcon icon;
    icon.FontFamily(IconFont());
    icon.Glyph(MdMapSfSymbol(tool.symbol));
    icon.FontSize(20);
    stack.Children().Append(icon);
    MUXC::TextBlock label;
    label.FontFamily(UiFont());
    label.FontSize(12);
    label.TextAlignment(MUX::TextAlignment::Center);
    label.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
    stack.Children().Append(label);
    button.Content(stack);
    add_action(button, tool.action);
    tools.Children().Append(button);
    dock.tools.push_back({tool.action, button, label, icon});
  }

  StyleFullscreenButton(dock.handle, dock.palette, kColorTransparent, kDockHover,
                        kDockPressed, kDockInk);
  dock.handle.Click([owner = c.owner_hwnd](auto const&, auto const&) {
    auto it = g_chromes.find(owner);
    if (it == g_chromes.end() || !CanUseCanvas(*it->second)) return;
    auto& dock = it->second->dock;
    SetDockExpanded(dock, dock.toolbar.Visibility() != MUX::Visibility::Visible);
    ScheduleRestoreCanvas(owner);
  });

  // Keep the Flutter view as the owner's first child for ForceChildRefresh.
  dock.source = MUXH::DesktopWindowXamlSource();
  dock.source.Initialize(winrt::Microsoft::UI::GetWindowIdFromWindow(c.view_hwnd));
  dock.source.Content(root);
  auto bridge = dock.source.SiteBridge();
  if (bridge) {
    bridge.Hide();
    dock.hwnd = winrt::Microsoft::UI::GetWindowFromWindowId(bridge.WindowId());
    if (dock.hwnd && SetWindowSubclass(dock.hwnd, &FullscreenDockSubclassProc, 0,
                                       reinterpret_cast<DWORD_PTR>(&c))) {
      c.dock = std::move(dock);
      return true;
    }
  }
  dock.source.Close();
  return false;
}

void UpdateFullscreenDock(RemoteChromeInstance& c, const MdJsonValue& args) {
  const auto* fullscreen = args.Find("fullscreenDock");
  if (!c.dock.source || !c.fullscreen || !fullscreen || !fullscreen->IsObject()) return;
  auto& dock = c.dock;
  auto tab = std::find_if(c.rows.begin(), c.rows.end(), [&](const ChromeTabRow& row) {
    return row.session_id == c.selected;
  });
  const bool selected = tab != c.rows.end();
  const auto name = selected ? tab->name : std::string();
  dock.name.Text(Utf8ToWide(name));
  SetAccessibilityName(dock.peer, name);
  dock.peer.IsEnabled(selected && c.last_ready);
  dock.status.Visibility(c.last_ready ? MUX::Visibility::Visible
                                     : MUX::Visibility::Collapsed);
  const bool viewing = fullscreen->GetBool("viewOnly", false);
  auto status = fullscreen->GetString(viewing ? "viewing" : "connected");
  if (const auto delay = args.GetString("delayText"); !viewing && !delay.empty()) {
    status += " · " + delay;
  }
  dock.status_text.Text(Utf8ToWide(status));
  const auto disconnect = fullscreen->GetString("disconnect");
  dock.disconnect.Content(winrt::box_value(Utf8ToWide(disconnect)));
  SetAccessibilityName(dock.disconnect, disconnect);
  dock.disconnect.IsEnabled(selected);
  dock.collapse_label = fullscreen->GetString("collapse");
  dock.expand_label = fullscreen->GetString("expand");
  const bool show_handle = dock.hide_floating_ball &&
                           !fullscreen->GetBool("hideFloatingBall");
  dock.hide_floating_ball = fullscreen->GetBool("hideFloatingBall");
  SetDockExpanded(dock, show_handle || dock.toolbar.Visibility() == MUX::Visibility::Visible);
  const auto* labels = fullscreen->Find("labels");
  const auto* enabled = fullscreen->Find("enabled");
  for (auto& tool : dock.tools) {
    const bool hidden = viewing && (tool.action == "keys" || tool.action == "terminal");
    tool.button.Visibility(hidden ? MUX::Visibility::Collapsed : MUX::Visibility::Visible);
    const auto label = labels ? labels->GetString(tool.action) : std::string();
    tool.label.Text(Utf8ToWide(label));
    SetAccessibilityName(tool.button, label);
    SetTooltipIfNonEmpty(tool.button, label);
    tool.button.IsEnabled(selected && (tool.action == "more" ||
        (c.last_ready && (!enabled || enabled->GetBool(tool.action, true)))));
  }
}

void ApplyBrandIconToChrome(RemoteChromeInstance& c) {
  if (!c.brand_icon_host) {
    return;
  }
  try {
    if (auto bmp = FindCachedImage("_brand_icon")) {
      MUXC::Image img;
      img.Source(bmp);
      img.Width(20.0);
      img.Height(20.0);
      img.Stretch(MUXMedia::Stretch::UniformToFill);
      c.brand_icon_host.Child(img);
      return;
    }
    MUXC::FontIcon fallback;
    fallback.FontFamily(IconFont());
    fallback.Glyph(L"\uE7F4");
    fallback.FontSize(16.0);
    fallback.Foreground(Brush(kColorAccent));
    c.brand_icon_host.Child(fallback);
  } catch (...) {
  }
}

MUXC::Grid BuildFallbackRemoteChromeTree() {
  MUXC::Grid root;
  root.Name(L"RemoteChromeRoot");
  root.RequestedTheme(MUX::ElementTheme::Light);
  root.Background(Brush(kBarBgActive));

  MUXC::Grid drag;
  drag.Name(L"ChromeDragArea");
  drag.Background(Brush(kColorTransparent));
  MUXC::ColumnDefinition c0;
  c0.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
  MUXC::ColumnDefinition c1;
  c1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  MUXC::ColumnDefinition c2;
  c2.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
  drag.ColumnDefinitions().Append(c0);
  drag.ColumnDefinitions().Append(c1);
  drag.ColumnDefinitions().Append(c2);

  MUXC::Grid logo_cell;
  logo_cell.Name(L"LogoCell");
  logo_cell.Width(46.0);
  logo_cell.VerticalAlignment(MUX::VerticalAlignment::Stretch);
  logo_cell.Background(Brush(kColorTransparent));
  MUXC::Grid::SetColumn(logo_cell, 0);
  MUXC::Border brand_host;
  brand_host.Name(L"BrandIconHost");
  brand_host.Width(20.0);
  brand_host.Height(20.0);
  brand_host.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  brand_host.VerticalAlignment(MUX::VerticalAlignment::Center);
  logo_cell.Children().Append(brand_host);
  drag.Children().Append(logo_cell);

  MUXC::Grid tab_and_signal;
  tab_and_signal.HorizontalAlignment(MUX::HorizontalAlignment::Left);
  tab_and_signal.ColumnDefinitions().Append(MUXC::ColumnDefinition{});
  MUXC::ColumnDefinition signal_col;
  signal_col.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
  tab_and_signal.ColumnDefinitions().Append(signal_col);
  MUXC::Grid::SetColumn(tab_and_signal, 1);

  MUXC::ScrollViewer scroll;
  scroll.Name(L"TabScrollViewer");
  scroll.Height(32.0);
  scroll.Margin(MUX::Thickness{0, 8, 4, 0});
  scroll.VerticalAlignment(MUX::VerticalAlignment::Bottom);
  scroll.HorizontalScrollMode(MUXC::ScrollMode::Auto);
  scroll.HorizontalScrollBarVisibility(MUXC::ScrollBarVisibility::Hidden);
  scroll.VerticalScrollMode(MUXC::ScrollMode::Disabled);
  scroll.VerticalScrollBarVisibility(MUXC::ScrollBarVisibility::Disabled);
  scroll.IsTabStop(false);
  scroll.AllowFocusOnInteraction(false);
  scroll.Background(Brush(kColorTransparent));

  MUXC::StackPanel tabs;
  tabs.Name(L"TabsHost");
  tabs.Orientation(MUXC::Orientation::Horizontal);
  tabs.VerticalAlignment(MUX::VerticalAlignment::Bottom);
  tabs.Spacing(2.0);
  scroll.Content(tabs);
  tab_and_signal.Children().Append(scroll);


  MUXC::Button signal_btn;
  signal_btn.Name(L"SignalButton");
  signal_btn.Height(28.0);
  signal_btn.Margin(MUX::Thickness{2, 0, 4, 0});
  signal_btn.Padding(MUX::Thickness{6, 0, 6, 0});
  signal_btn.Background(Brush(kColorTransparent));
  signal_btn.BorderThickness(MUX::Thickness{0, 0, 0, 0});
  signal_btn.CornerRadius(UniformRadius(4.0));
  signal_btn.IsTabStop(false);
  signal_btn.AllowFocusOnInteraction(false);
  signal_btn.VerticalAlignment(MUX::VerticalAlignment::Center);

  MUXC::StackPanel signal;
  signal.Name(L"SignalPanel");
  signal.Orientation(MUXC::Orientation::Horizontal);
  signal.VerticalAlignment(MUX::VerticalAlignment::Center);
  signal.Spacing(5.0);

  MUXC::StackPanel bars;
  bars.Orientation(MUXC::Orientation::Horizontal);
  bars.VerticalAlignment(MUX::VerticalAlignment::Center);
  bars.Height(13.0);
  bars.Width(16.5);
  bars.Spacing(3.0);
  const wchar_t* bar_names[4] = {L"SignalBar0", L"SignalBar1", L"SignalBar2",
                                 L"SignalBar3"};
  for (int i = 0; i < 4; ++i) {
    MUXC::Border b;
    b.Name(bar_names[i]);
    b.Width(1.8);
    b.Height(4.0 + i * 3.0);
    b.CornerRadius(UniformRadius(1.0));
    b.VerticalAlignment(MUX::VerticalAlignment::Bottom);
    b.Background(Brush(kSignalInactiveBar));
    bars.Children().Append(b);
  }
  signal.Children().Append(bars);

  MUXC::TextBlock sig_txt;
  sig_txt.Name(L"SignalText");
  sig_txt.Text(L"\u2014");
  sig_txt.FontFamily(UiFont());
  sig_txt.FontSize(12.0);
  sig_txt.FontWeight(kWeightMedium);
  sig_txt.Foreground(Brush(kSignalMutedText));
  sig_txt.VerticalAlignment(MUX::VerticalAlignment::Center);
  sig_txt.MinWidth(34.0);
  signal.Children().Append(sig_txt);
  signal_btn.Content(signal);
  drag.Children().Append(tab_and_signal);

  // Right: signal/delay + session tools + divider + caption buttons.
  MUXC::StackPanel right;
  right.Name(L"ChromeActionsHost");
  right.Orientation(MUXC::Orientation::Horizontal);
  right.VerticalAlignment(MUX::VerticalAlignment::Stretch);
  MUXC::Grid::SetColumn(right, 2);
  right.Children().Append(signal_btn);

  MUXC::StackPanel tools;
  tools.Name(L"ToolsHost");
  tools.Orientation(MUXC::Orientation::Horizontal);
  tools.VerticalAlignment(MUX::VerticalAlignment::Center);
  tools.Spacing(2.0);
  tools.Margin(MUX::Thickness{2, 0, 4, 0});
  right.Children().Append(tools);

  MUXC::Grid sep_slot;
  sep_slot.Name(L"CaptionSeparator");
  sep_slot.Width(8.0);
  sep_slot.VerticalAlignment(MUX::VerticalAlignment::Stretch);
  MUXC::Border sep;
  sep.Width(1.0);
  sep.Height(18.0);
  sep.Background(Brush(WUI::Color{0x17, 0, 0, 0}));
  sep.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  sep.VerticalAlignment(MUX::VerticalAlignment::Center);
  sep_slot.Children().Append(sep);
  right.Children().Append(sep_slot);

  MUXC::StackPanel captions;
  captions.Name(L"CaptionButtonsHost");
  captions.Orientation(MUXC::Orientation::Horizontal);
  captions.VerticalAlignment(MUX::VerticalAlignment::Stretch);

  auto make_cap = [](const wchar_t* name, const wchar_t* glyph,
                     const wchar_t* glyph_name) {
    MUXC::Button b;
    b.Name(name);
    b.Width(kCaptionButtonLogicalWidth);
    b.Height(40.0);
    b.Padding(MUX::Thickness{0, 0, 0, 0});
    b.CornerRadius(UniformRadius(0.0));
    b.IsTabStop(false);
    b.AllowFocusOnInteraction(false);
    MUXC::FontIcon ic;
    if (glyph_name) {
      ic.Name(glyph_name);
    }
    ic.FontFamily(IconFont());
    ic.Glyph(glyph);
    ic.FontSize(10.0);
    b.Content(ic);
    return b;
  };
  captions.Children().Append(make_cap(L"MinimizeButton", L"\uE921", nullptr));
  captions.Children().Append(
      make_cap(L"MaximizeButton", L"\uE922", L"MaximizeGlyph"));
  captions.Children().Append(make_cap(L"CloseButton", L"\uE8BB", nullptr));
  right.Children().Append(captions);

  drag.Children().Append(right);
  root.Children().Append(drag);
  return root;
}

void ShowSystemWindowMenu(HWND owner_hwnd, POINT screen_pt) {
  if (!owner_hwnd || !IsWindow(owner_hwnd)) {
    return;
  }
  auto it = g_chromes.find(owner_hwnd);
  if (it == g_chromes.end()) {
    return;
  }
  auto chrome = it->second;
  HMENU menu = GetSystemMenu(owner_hwnd, FALSE);
  if (!menu) {
    return;
  }
  bool zoomed = IsZoomed(owner_hwnd) != FALSE;
  EnableMenuItem(menu, SC_RESTORE,
                 MF_BYCOMMAND | (zoomed ? MF_ENABLED : MF_GRAYED));
  EnableMenuItem(menu, SC_MAXIMIZE,
                 MF_BYCOMMAND | (zoomed ? MF_GRAYED : MF_ENABLED));
  EnableMenuItem(menu, SC_MOVE,
                 MF_BYCOMMAND | (zoomed ? MF_GRAYED : MF_ENABLED));
  EnableMenuItem(menu, SC_SIZE,
                 MF_BYCOMMAND | (zoomed ? MF_GRAYED : MF_ENABLED));
  UINT cmd = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, screen_pt.x,
                            screen_pt.y, 0, owner_hwnd, nullptr);
  if (!chrome->chrome_hwnd) {
    return;
  }
  if (cmd != 0) {
    PostMessageW(owner_hwnd, WM_SYSCOMMAND, static_cast<WPARAM>(cmd), 0);
  }
  ScheduleRestoreCanvas(owner_hwnd);
}

std::string TabDisplayTitle(const ChromeTabRow& tab) {
  return tab.unread > 0 ? tab.name + " (" + std::to_string(tab.unread) + ")"
                        : tab.name;
}

void RebuildTabs(RemoteChromeInstance& c) {
  if (!c.tabs_host) {
    return;
  }
  try {
    c.tab_text.clear();
    c.tabs_host.Children().Clear();
    MUX::FrameworkElement selected_elem{nullptr};
    HWND owner = c.owner_hwnd;

    for (size_t i = 0; i < c.rows.size(); ++i) {
      const auto& tab = c.rows[i];
      bool is_selected = (tab.session_id == c.selected);
      bool next_is_selected =
          (i + 1 < c.rows.size() && c.rows[i + 1].session_id == c.selected);

      const auto display_title = TabDisplayTitle(tab);

      // Chrome-style UU tab: 32px tall flush at bottom, 8px top corner radius.
      MUXC::Border pill;
      pill.Height(32.0);
      pill.MinWidth(96.0);
      pill.MaxWidth(220.0);
      pill.VerticalAlignment(MUX::VerticalAlignment::Bottom);
      pill.CornerRadius(MUX::CornerRadius{8.0, 8.0, 0.0, 0.0});
      pill.Background(Brush(is_selected ? kTabActiveBg : kColorTransparent));

      MUXC::Grid row;
      row.Height(32.0);
      MUXC::ColumnDefinition col_main;
      col_main.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
      MUXC::ColumnDefinition col_close;
      col_close.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
      row.ColumnDefinitions().Append(col_main);
      row.ColumnDefinitions().Append(col_close);

      // Main clickable tab area (monitor glyph + device name).
      MUXC::Button select_btn;
      select_btn.Height(32.0);
      select_btn.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
      select_btn.HorizontalContentAlignment(MUX::HorizontalAlignment::Left);
      select_btn.VerticalContentAlignment(MUX::VerticalAlignment::Center);
      // The 32 DIP tab sits 8 DIP below the top of the bar.
      select_btn.Padding(MUX::Thickness{10, 0, 4, 8});
      select_btn.CornerRadius(MUX::CornerRadius{8.0, 0.0, 0.0, 0.0});
      StyleNonFocusableButton(
          select_btn, kColorTransparent,
          is_selected ? kColorTransparent : kTabHoverBg,
          is_selected ? kColorTransparent : kTabPressedBg,
          is_selected ? kTabText : kTabTextInactive, kTabText, kTabText,
          kToolDisabledFg);
      SetTooltipIfNonEmpty(select_btn, display_title);
      SetAccessibilityName(select_btn, display_title);
      MUXC::Grid::SetColumn(select_btn, 0);

      MUXC::StackPanel content;
      content.Orientation(MUXC::Orientation::Horizontal);
      content.VerticalAlignment(MUX::VerticalAlignment::Center);
      content.Spacing(6.0);

      MUXC::IconElement mon_icon = MakeOpenSessionIcon("lucide-monitor", 14.0);
      if (!mon_icon) {
        MUXC::FontIcon fallback;
        fallback.FontFamily(IconFont());
        fallback.Glyph(L"\uE7F4");
        fallback.FontSize(14.0);
        mon_icon = fallback;
      }
      mon_icon.Foreground(Brush(is_selected ? kTabText : kTabTextInactive));
      mon_icon.VerticalAlignment(MUX::VerticalAlignment::Center);
      content.Children().Append(mon_icon);

      MUXC::TextBlock label;
      label.Text(Utf8ToWide(display_title));
      label.FontFamily(UiFont());
      label.FontSize(13.0);
      label.FontWeight(is_selected ? kWeightSemiBold : kWeightNormal);
      label.Foreground(Brush(is_selected ? kTabText : kTabTextInactive));
      label.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
      label.MaxLines(1);
      label.MaxWidth(156.0);
      label.VerticalAlignment(MUX::VerticalAlignment::Center);
      content.Children().Append(label);

      select_btn.Content(content);

      std::string sid = tab.session_id;
      auto weak_pill = winrt::make_weak(pill);
      select_btn.Click(
          [owner, sid, weak_pill](
              winrt::Windows::Foundation::IInspectable const&,
              MUX::RoutedEventArgs const&) {
            auto it = g_chromes.find(owner);
            if (it != g_chromes.end() && it->second) {
              if (auto anchor = weak_pill.get()) {
                PerformAction(*it->second, "select", sid, anchor,
                              /*align_right=*/false);
              }
            }
          });
      select_btn.RightTapped(
          [owner, sid, weak_pill](
              winrt::Windows::Foundation::IInspectable const&,
              MUXI::RightTappedRoutedEventArgs const& args) {
            args.Handled(true);
            auto it = g_chromes.find(owner);
            if (it != g_chromes.end() && it->second) {
              if (auto anchor = weak_pill.get()) {
                PerformAction(*it->second, "tabMenu", sid, anchor,
                              /*align_right=*/false);
              }
            }
          });

      // Trailing 24x24 close button (multi_screen/item_close_*.svg, rx=8).
      MUXC::Button close_btn;
      close_btn.Width(24.0);
      close_btn.Height(24.0);
      close_btn.Margin(MUX::Thickness{0, 0, 4, 8});
      close_btn.Padding(MUX::Thickness{0, 0, 0, 0});
      close_btn.CornerRadius(UniformRadius(8.0));
      close_btn.VerticalAlignment(MUX::VerticalAlignment::Center);
      StyleNonFocusableButton(close_btn, kColorTransparent, kTabCloseHoverBg,
                              kTabClosePressedBg, kTabCloseFg, kTabCloseFg,
                              kTabCloseFg, kToolDisabledFg);
      SetTooltipIfNonEmpty(close_btn, c.close_label);
      std::string close_a11y =
          c.close_label.empty() ? tab.name : (c.close_label + " " + tab.name);
      SetAccessibilityName(close_btn, close_a11y);
      MUXC::Grid::SetColumn(close_btn, 1);

      MUXC::FontIcon x_icon;
      x_icon.FontFamily(IconFont());
      x_icon.Glyph(L"\uE711");
      x_icon.FontSize(9.0);
      close_btn.Content(x_icon);

      close_btn.Click(
          [owner, sid](
              winrt::Windows::Foundation::IInspectable const& sender,
              MUX::RoutedEventArgs const&) {
            auto it = g_chromes.find(owner);
            if (it != g_chromes.end() && it->second) {
              PerformAction(*it->second, "close", sid,
                            sender.as<MUX::FrameworkElement>(),
                            /*align_right=*/false);
            }
          });

      row.Children().Append(select_btn);
      row.Children().Append(close_btn);
      pill.Child(row);
      c.tabs_host.Children().Append(pill);
      c.tab_text.push_back({select_btn, label});

      // Subtle vertical separator between adjacent inactive tabs (Chrome/UU).
      if (!is_selected && !next_is_selected && i + 1 < c.rows.size()) {
        MUXC::Border sep;
        sep.Width(1.0);
        sep.Height(14.0);
        sep.Margin(MUX::Thickness{0, 0, 0, 13});
        sep.VerticalAlignment(MUX::VerticalAlignment::Bottom);
        sep.Background(Brush(kTabDivider));
        c.tabs_host.Children().Append(sep);
      }

      if (is_selected) {
        selected_elem = pill;
      }
    }

    if (selected_elem) {
      auto dq = GetDispatcherQueue();
      auto alive = GetLifetime();
      if (dq && alive) {
        dq.TryEnqueue([selected_elem, alive]() {
          if (!alive->load()) {
            return;
          }
          try {
            selected_elem.StartBringIntoView();
          } catch (...) {
          }
        });
      }
    }
  } catch (const winrt::hresult_error& e) {
    LogHresult("RebuildTabs failed", e.code());
  } catch (...) {
  }
}

void BuildSessionToolButtons(RemoteChromeInstance& c) {
  if (!c.tools_host) {
    return;
  }
  c.tools_host.Children().Clear();
  auto btn = c.control_center = MUXC::Button();
  btn.Height(28.0);
  btn.Padding(MUX::Thickness{8, 0, 8, 0});
  btn.CornerRadius(UniformRadius(4.0));
  btn.VerticalAlignment(MUX::VerticalAlignment::Center);
  btn.IsEnabled(false);
  StyleNonFocusableButton(btn, kColorTransparent, kToolHoverBg, kToolPressedBg,
                          kToolFg, kToolFg, kToolFg, kToolDisabledFg);

  MUXC::StackPanel content;
  content.Orientation(MUXC::Orientation::Horizontal);
  content.Spacing(5.0);
  if (auto icon = MakeOpenSessionIcon("lucide-sliders-horizontal", 14.0)) {
    icon.VerticalAlignment(MUX::VerticalAlignment::Center);
    content.Children().Append(icon);
  }
  c.control_label = MUXC::TextBlock();
  c.control_label.FontFamily(UiFont());
  c.control_label.FontSize(13.0);
  c.control_label.VerticalAlignment(MUX::VerticalAlignment::Center);
  content.Children().Append(c.control_label);
  btn.Content(content);
  btn.Click([owner = c.owner_hwnd](
                winrt::Windows::Foundation::IInspectable const& sender,
                MUX::RoutedEventArgs const&) {
    auto it = g_chromes.find(owner);
    if (it == g_chromes.end() || !it->second || it->second->selected.empty()) {
      return;
    }
    auto& inst = *it->second;
    PerformAction(inst, "controlCenter", inst.selected,
                  sender.as<MUX::FrameworkElement>(), /*align_right=*/true);
  });
  c.tools_host.Children().Append(btn);
}

// Subclass on the DesktopChildSiteBridge child HWND so Win32 forwards
// WM_NCHITTEST to owner_hwnd for the top resize border (when windowed) and the
// Maximize/Restore button rect (enabling Windows 11 Snap Layouts via
// HTMAXBUTTON).
LRESULT CALLBACK ChromeIslandSubclassProc(HWND hwnd,
                                          UINT msg,
                                          WPARAM wparam,
                                          LPARAM lparam,
                                          UINT_PTR id,
                                          DWORD_PTR data) {
  auto* c = reinterpret_cast<RemoteChromeInstance*>(data);
  if (msg == WM_NCDESTROY) {
    RemoveWindowSubclass(hwnd, &ChromeIslandSubclassProc, id);
    c->chrome_hwnd = nullptr;
    if (c->panels_enabled) CleanupWindowRemotePanels(c->owner_hwnd);
    return DefSubclassProc(hwnd, msg, wparam, lparam);
  }

  if (msg == WM_NCHITTEST && c->owner_hwnd && IsWindow(c->owner_hwnd)) {
    if (!c->fullscreen && !c->active_flyout &&
        !HasActiveRemotePanel(c->owner_hwnd) &&
        !IsWindowModalAlertOpen(c->owner_hwnd) &&
        !IsWindowSessionSheetOpen(c->owner_hwnd)) {
      POINT pt{static_cast<LONG>(static_cast<SHORT>(LOWORD(lparam))),
               static_cast<LONG>(static_cast<SHORT>(HIWORD(lparam)))};
      ScreenToClient(c->owner_hwnd, &pt);
      RECT client{};
      if (GetClientRect(c->owner_hwnd, &client)) {
        UINT dpi = QueryHwndDpi(c->owner_hwnd);
        int client_w = static_cast<int>(client.right - client.left);
        int bar_h = MulDiv(static_cast<int>(std::lround(c->logical_height)),
                           static_cast<int>(dpi), 96);
        int top_edge =
            MulDiv(kTopResizeLogicalPx, static_cast<int>(dpi), 96);
        int cap_w = MulDiv(static_cast<int>(kCaptionButtonLogicalWidth),
                           static_cast<int>(dpi), 96);

        if (!IsZoomed(c->owner_hwnd) && pt.y >= 0 && pt.y < top_edge) {
          return HTTRANSPARENT;
        }
        int max_left = client_w - 2 * cap_w;
        int max_right = client_w - cap_w;
        if (MdWindowsBuild() >= 22000 && pt.x >= max_left &&
            pt.x < max_right && pt.y >= 0 && pt.y < bar_h) {
          return HTTRANSPARENT;
        }
      }
    }
  }

  return DefSubclassProc(hwnd, msg, wparam, lparam);
}

bool PrimaryButtonDown() {
  return GetAsyncKeyState(GetSystemMetrics(SM_SWAPBUTTON) ? VK_RBUTTON
                                                          : VK_LBUTTON) < 0;
}

void EndCaptionPress(RemoteChromeInstance& c) {
  c.caption_press.Clear();
  auto pointer = c.drag_pointer;
  c.drag_pointer = nullptr;
  if (pointer && c.drag_area) {
    try {
      c.drag_area.ReleasePointerCapture(pointer);
    } catch (const winrt::hresult_error&) {
      // The island can lose capture before the release event arrives.
    }
  }
}

void TeardownChromeInstance(RemoteChromeInstance& c) {
  CloseRemotePanel(c.owner_hwnd);
  if (c.chrome_hwnd) {
    RemoveWindowSubclass(c.chrome_hwnd, &ChromeIslandSubclassProc, 0);
    c.chrome_hwnd = nullptr;
  }
  CloseActiveChromeMenu(c);
  if (c.dock.hwnd) {
    RemoveWindowSubclass(c.dock.hwnd, &FullscreenDockSubclassProc, 0);
  }
  if (c.dock.source) {
    try {
      c.dock.source.Close();
    } catch (const winrt::hresult_error& e) {
      LogHresult("Close fullscreen dock failed", e.code());
    }
    c.dock = {};
  }

  c.drag_pressed_revoker.revoke();
  c.drag_moved_revoker.revoke();
  c.drag_released_revoker.revoke();
  c.drag_canceled_revoker.revoke();
  c.drag_lost_revoker.revoke();
  EndCaptionPress(c);
  c.scroll_wheel_revoker.revoke();
  c.signal_click_revoker.revoke();
  c.min_click_revoker.revoke();
  c.max_click_revoker.revoke();
  c.close_click_revoker.revoke();

  c.pending_active = false;
  c.pending_anchor = nullptr;
  c.control_center = nullptr;
  c.control_label = nullptr;
  c.root_grid = nullptr;
  c.drag_area = nullptr;
  c.brand_icon_host = nullptr;
  c.tab_scroll = nullptr;
  c.tabs_host = nullptr;
  c.actions_host = nullptr;
  c.signal_btn = nullptr;
  c.signal_panel = nullptr;
  for (auto& b : c.signal_bars) {
    b = nullptr;
  }
  c.signal_text = nullptr;
  c.tools_host = nullptr;
  c.caption_sep = nullptr;
  c.caption_buttons_host = nullptr;
  c.min_btn = nullptr;
  c.max_btn = nullptr;
  c.max_glyph = nullptr;
  c.close_btn = nullptr;

  if (c.source) {
    try {
      c.source.Close();
    } catch (...) {
    }
    c.source = nullptr;
  }
  c.chrome_hwnd = nullptr;
}

}  // namespace

bool AttachRemoteChrome(HWND owner_hwnd,
                        HWND view_hwnd,
                        double logical_height,
                        HWND* out_chrome_hwnd) {
  if (out_chrome_hwnd) {
    *out_chrome_hwnd = nullptr;
  }
  if (!owner_hwnd || !view_hwnd || !IsWindow(owner_hwnd) ||
      !IsWindow(view_hwnd) || logical_height <= 0.0) {
    return false;
  }

  auto existing = g_chromes.find(owner_hwnd);
  if (existing != g_chromes.end() && existing->second &&
      existing->second->chrome_hwnd &&
      IsWindow(existing->second->chrome_hwnd)) {
    existing->second->logical_height = logical_height;
    if (out_chrome_hwnd) {
      *out_chrome_hwnd = existing->second->chrome_hwnd;
    }
    return true;
  }

  if (existing != g_chromes.end()) {
    DetachRemoteChrome(owner_hwnd);
  }

  MUXH::DesktopWindowXamlSource source{nullptr};
  try {
    EnsureBrandIconLoaded();
    EnsureContentPreTranslateResolved();

    auto inst = std::make_shared<RemoteChromeInstance>();
    inst->owner_hwnd = owner_hwnd;
    inst->view_hwnd = view_hwnd;
    inst->logical_height = logical_height;
    inst->maximized = IsZoomed(owner_hwnd) != FALSE;
    inst->window_active = IsOwnerForeground(owner_hwnd);

    winrt::Microsoft::UI::WindowId host_id =
        winrt::Microsoft::UI::GetWindowIdFromWindow(owner_hwnd);
    source = MUXH::DesktopWindowXamlSource();
    source.Initialize(host_id);

    MUX::FrameworkElement root_fe{nullptr};
    std::wstring xaml = LoadXamlResource(IDR_REMOTE_CHROME_XAML);
    if (!xaml.empty()) {
      try {
        root_fe = LoadEmbeddedXaml(xaml).try_as<MUX::FrameworkElement>();
      } catch (const winrt::hresult_error& e) {
        LogHresult("RemoteChrome.xaml parse failed; using C++ fallback",
                   e.code());
      }
    }
    if (!root_fe) {
      root_fe = BuildFallbackRemoteChromeTree();
    }
    if (!root_fe) {
      source.Close();
      return false;
    }

    auto find = [&](const wchar_t* name) -> MUX::DependencyObject {
      auto obj = root_fe.FindName(name);
      return obj ? obj.try_as<MUX::DependencyObject>() : nullptr;
    };

    inst->root_grid = root_fe.try_as<MUXC::Grid>();
    inst->drag_area = find(L"ChromeDragArea").try_as<MUXC::Grid>();
    inst->brand_icon_host = find(L"BrandIconHost").try_as<MUXC::Border>();
    inst->tab_scroll = find(L"TabScrollViewer").try_as<MUXC::ScrollViewer>();
    inst->tabs_host = find(L"TabsHost").try_as<MUXC::StackPanel>();
    inst->actions_host = find(L"ChromeActionsHost").try_as<MUXC::StackPanel>();
    inst->signal_btn = find(L"SignalButton").try_as<MUXC::Button>();
    inst->signal_panel = find(L"SignalPanel").try_as<MUXC::StackPanel>();
    inst->signal_bars[0] = find(L"SignalBar0").try_as<MUXC::Border>();
    inst->signal_bars[1] = find(L"SignalBar1").try_as<MUXC::Border>();
    inst->signal_bars[2] = find(L"SignalBar2").try_as<MUXC::Border>();
    inst->signal_bars[3] = find(L"SignalBar3").try_as<MUXC::Border>();
    inst->signal_text = find(L"SignalText").try_as<MUXC::TextBlock>();
    inst->tools_host = find(L"ToolsHost").try_as<MUXC::StackPanel>();
    inst->caption_sep = find(L"CaptionSeparator").try_as<MUXC::Grid>();
    inst->caption_buttons_host =
        find(L"CaptionButtonsHost").try_as<MUXC::StackPanel>();
    inst->min_btn = find(L"MinimizeButton").try_as<MUXC::Button>();
    inst->max_btn = find(L"MaximizeButton").try_as<MUXC::Button>();
    inst->max_glyph = find(L"MaximizeGlyph").try_as<MUXC::FontIcon>();
    inst->close_btn = find(L"CloseButton").try_as<MUXC::Button>();

    if (!inst->root_grid || !inst->drag_area || !inst->tab_scroll ||
        !inst->tabs_host || !inst->tools_host || !inst->min_btn ||
        !inst->max_btn || !inst->close_btn) {
      source.Close();
      return false;
    }

    ApplyBrandIconToChrome(*inst);
    BuildSessionToolButtons(*inst);

    if (inst->actions_host && inst->signal_btn && inst->signal_panel) {
      // Retain the passive indicator and title-bar hit testing until opt-in.
      auto children = inst->actions_host.Children();
      uint32_t index = 0;
      if (!children || !children.IndexOf(inst->signal_btn, index)) {
        LogDebug("Remote chrome signal button is missing from ChromeActionsHost.");
        source.Close();
        return false;
      }
      inst->signal_btn.Content(nullptr);
      inst->signal_panel.Margin(MUX::Thickness{4, 0, 6, 0});
      children.SetAt(index, inst->signal_panel);
      inst->signal_click_revoker = inst->signal_btn.Click(
          winrt::auto_revoke,
          [weak = std::weak_ptr<RemoteChromeInstance>(inst)](
              winrt::Windows::Foundation::IInspectable const&,
              MUX::RoutedEventArgs const&) {
            auto chrome = weak.lock();
            if (!chrome || !chrome->chrome_hwnd) return;
            RemoteChromeInstance& c = *chrome;
            if (!c.panels_enabled || !c.last_ready || c.selected.empty() ||
                !c.signal_btn) {
              return;
            }
            PerformAction(c, "info", c.selected, c.signal_btn,
                          /*align_right=*/true);
          });
    }

    if (inst->min_btn) {
      StyleNonFocusableButton(inst->min_btn, kColorTransparent, kCaptionHoverBg,
                              kCaptionPressedBg, kCaptionFg, kCaptionFg,
                              kCaptionPressedFg, kToolDisabledFg);
      inst->min_click_revoker = inst->min_btn.Click(
          winrt::auto_revoke,
          [owner_hwnd](winrt::Windows::Foundation::IInspectable const&,
                       MUX::RoutedEventArgs const&) {
            if (IsWindow(owner_hwnd)) {
              PostMessageW(owner_hwnd, WM_SYSCOMMAND, SC_MINIMIZE, 0);
            }
          });
    }
    if (inst->max_btn) {
      StyleNonFocusableButton(inst->max_btn, kColorTransparent, kCaptionHoverBg,
                              kCaptionPressedBg, kCaptionFg, kCaptionFg,
                              kCaptionPressedFg, kToolDisabledFg);
      inst->max_click_revoker = inst->max_btn.Click(
          winrt::auto_revoke,
          [owner_hwnd](winrt::Windows::Foundation::IInspectable const&,
                       MUX::RoutedEventArgs const&) {
            if (IsWindow(owner_hwnd)) {
              PostMessageW(owner_hwnd, WM_SYSCOMMAND,
                           IsZoomed(owner_hwnd) ? SC_RESTORE : SC_MAXIMIZE, 0);
            }
          });
    }
    if (inst->close_btn) {
      StyleNonFocusableButton(inst->close_btn, kColorTransparent, kCloseHoverBg,
                              kClosePressedBg, kCaptionFg, kColorWhite,
                              kColorWhite, kToolDisabledFg);
      inst->close_click_revoker = inst->close_btn.Click(
          winrt::auto_revoke,
          [owner_hwnd](winrt::Windows::Foundation::IInspectable const&,
                       MUX::RoutedEventArgs const&) {
            if (IsWindow(owner_hwnd)) {
              PostMessageW(owner_hwnd, WM_CLOSE, 0, 0);
            }
          });
    }

    if (inst->drag_area) {
      inst->drag_pressed_revoker = inst->drag_area.PointerPressed(
          winrt::auto_revoke,
          [owner_hwnd](winrt::Windows::Foundation::IInspectable const&,
                       MUXI::PointerRoutedEventArgs const& args) {
            if (args.Handled()) {
              return;
            }
            auto it = g_chromes.find(owner_hwnd);
            if (it == g_chromes.end() || !it->second) {
              return;
            }
            auto chrome = it->second;
            RemoteChromeInstance& c = *chrome;
            if (IsWindowModalAlertOpen(owner_hwnd) ||
                IsWindowSessionSheetOpen(owner_hwnd)) {
              return;
            }
            try {
              EndCaptionPress(c);
              for (auto source = args.OriginalSource().try_as<MUX::DependencyObject>();
                   source && source != c.drag_area;
                   source = MUXMedia::VisualTreeHelper::GetParent(source)) {
                if (source.try_as<MUXCP::ButtonBase>()) return;
              }
              auto props = args.GetCurrentPoint(nullptr).Properties();
              if (props.IsRightButtonPressed()) {
                args.Handled(true);
                POINT pt{};
                GetCursorPos(&pt);
                ShowSystemWindowMenu(owner_hwnd, pt);
                return;
              }
              if (!props.IsLeftButtonPressed() || c.fullscreen || !PrimaryButtonDown()) {
                return;
              }
              args.Handled(true);
              POINT pt{};
              if (!GetCursorPos(&pt)) return;
              uint64_t now = GetTickCount64();
              uint64_t dbl_ms = GetDoubleClickTime();
              int dx = std::abs(pt.x - c.last_drag_click_pt.x);
              int dy = std::abs(pt.y - c.last_drag_click_pt.y);
              if (c.last_drag_click_ms != 0 &&
                  (now - c.last_drag_click_ms) <= dbl_ms &&
                  dx <= GetSystemMetrics(SM_CXDOUBLECLK) &&
                  dy <= GetSystemMetrics(SM_CYDOUBLECLK)) {
                c.last_drag_click_ms = 0;
                PostMessageW(owner_hwnd, WM_SYSCOMMAND,
                             IsZoomed(owner_hwnd) ? SC_RESTORE : SC_MAXIMIZE,
                             0);
                return;
              }
              c.last_drag_click_ms = now;
              c.last_drag_click_pt = pt;
              const auto pointer = args.Pointer();
              if (c.drag_area.CapturePointer(pointer)) {
                c.drag_pointer = pointer;
                c.caption_press.Begin(pointer.PointerId(), pt.x, pt.y);
              }
            } catch (...) {
              EndCaptionPress(c);
            }
          });

      const auto ended = [owner_hwnd](auto const&, auto const& args) {
        auto it = g_chromes.find(owner_hwnd);
        if (it == g_chromes.end() || !it->second) return;
        auto chrome = it->second;
        if (chrome->caption_press.Matches(args.Pointer().PointerId())) {
          EndCaptionPress(*chrome);
        }
      };
      inst->drag_released_revoker =
          inst->drag_area.PointerReleased(winrt::auto_revoke, ended);
      inst->drag_canceled_revoker =
          inst->drag_area.PointerCanceled(winrt::auto_revoke, ended);
      inst->drag_lost_revoker =
          inst->drag_area.PointerCaptureLost(winrt::auto_revoke, ended);
      inst->drag_moved_revoker = inst->drag_area.PointerMoved(
          winrt::auto_revoke,
          [owner_hwnd](auto const&, MUXI::PointerRoutedEventArgs const& args) {
            auto it = g_chromes.find(owner_hwnd);
            if (it == g_chromes.end() || !it->second) return;
            auto chrome = it->second;
            auto& c = *chrome;
            if (!c.drag_pointer) return;
            try {
              const auto id = args.Pointer().PointerId();
              if (!c.caption_press.Matches(id)) return;
              POINT pt{};
              const bool held = !c.fullscreen && !IsWindowModalAlertOpen(owner_hwnd) &&
                  !IsWindowSessionSheetOpen(owner_hwnd) &&
                  args.GetCurrentPoint(nullptr).Properties().IsLeftButtonPressed() &&
                  PrimaryButtonDown() && GetCursorPos(&pt);
              const auto action = c.caption_press.Update(
                  id, held, pt.x, pt.y,
                  GetSystemMetrics(SM_CXDRAG), GetSystemMetrics(SM_CYDRAG));
              if (action == CaptionPress::Action::Wait) return;
              EndCaptionPress(c);
              if (action != CaptionPress::Action::Move) return;
              c.last_drag_click_ms = 0;
              args.Handled(true);
              // Never queue a synthetic caption press past the physical up.
              // The host checks the button again and supplies screen coordinates.
              if (IsWindow(owner_hwnd) && !c.fullscreen && PrimaryButtonDown()) {
                SendMessageW(owner_hwnd, WM_NCLBUTTONDOWN, HTCAPTION, 0);
              }
            } catch (...) {
              EndCaptionPress(c);
            }
          });
    }

    if (inst->tab_scroll) {
      inst->scroll_wheel_revoker = inst->tab_scroll.PointerWheelChanged(
          winrt::auto_revoke,
          [owner_hwnd](winrt::Windows::Foundation::IInspectable const&,
                       MUXI::PointerRoutedEventArgs const& args) {
            auto it = g_chromes.find(owner_hwnd);
            if (it == g_chromes.end() || !it->second ||
                !it->second->tab_scroll) {
              return;
            }
            try {
              auto scroll = it->second->tab_scroll;
              double max_off = scroll.ScrollableWidth();
              if (max_off <= 0.0) {
                return;
              }
              int delta = args.GetCurrentPoint(scroll)
                              .Properties()
                              .MouseWheelDelta();
              if (delta == 0) {
                return;
              }
              double next =
                  scroll.HorizontalOffset() - static_cast<double>(delta) * 0.5;
              next = std::clamp(next, 0.0, max_off);
              scroll.ChangeView(
                  winrt::Windows::Foundation::IReference<double>(next), nullptr,
                  nullptr, false);
              args.Handled(true);
            } catch (...) {
            }
          });
    }

    source.Content(root_fe);
    auto bridge = source.SiteBridge();
    if (!bridge) {
      source.Close();
      return false;
    }
    HWND chrome_hwnd =
        winrt::Microsoft::UI::GetWindowFromWindowId(bridge.WindowId());
    if (!chrome_hwnd || !IsWindow(chrome_hwnd)) {
      source.Close();
      return false;
    }

    RECT client{};
    GetClientRect(owner_hwnd, &client);
    UINT dpi = QueryHwndDpi(owner_hwnd);
    int bar_h = MulDiv(static_cast<int>(std::lround(logical_height)),
                       static_cast<int>(dpi), 96);
    int width = std::max(0, static_cast<int>(client.right - client.left));
    bar_h = std::clamp(bar_h, 0,
                       std::max(0, static_cast<int>(client.bottom - client.top)));
    bridge.MoveAndResize(winrt::Windows::Graphics::RectInt32{
        static_cast<int>(client.left), static_cast<int>(client.top), width,
        bar_h});
    bridge.Show();

    inst->source = source;
    inst->chrome_hwnd = chrome_hwnd;
    UpdateBarBackground(*inst);
    UpdateMaximizeVisual(*inst);
    UpdateFullscreenVisual(*inst);

    g_chromes.emplace(owner_hwnd, inst);
    if (!SetWindowSubclass(chrome_hwnd, &ChromeIslandSubclassProc, 0,
                           reinterpret_cast<DWORD_PTR>(inst.get()))) {
      DetachRemoteChrome(owner_hwnd);
      return false;
    }

    if (IsOwnerForeground(owner_hwnd)) {
      ScheduleRestoreCanvas(owner_hwnd);
    }
    if (out_chrome_hwnd) {
      *out_chrome_hwnd = inst->chrome_hwnd;
    }
    return inst->chrome_hwnd != nullptr;
  } catch (const winrt::hresult_error& e) {
    LogHresult("AttachRemoteChrome failed", e.code());
  } catch (...) {
    LogDebug("AttachRemoteChrome failed with unknown exception.");
  }
  if (g_chromes.find(owner_hwnd) != g_chromes.end()) {
    DetachRemoteChrome(owner_hwnd);
  } else if (source) {
    try {
      source.Close();
    } catch (...) {
    }
  }
  return false;
}

bool LayoutRemoteChrome(HWND owner_hwnd,
                        int x,
                        int y,
                        int w,
                        int h,
                        bool maximized) {
  auto it = g_chromes.find(owner_hwnd);
  if (it == g_chromes.end() || !it->second) {
    return false;
  }
  auto chrome = it->second;
  RemoteChromeInstance& c = *chrome;
  if (c.maximized != maximized) {
    c.maximized = maximized;
    UpdateMaximizeVisual(c);
  }
  if (!c.source) {
    return false;
  }
  try {
    auto bridge = c.source.SiteBridge();
    if (!bridge) {
      return false;
    }
    if (c.dock.source) {
      if (auto dock = c.dock.source.SiteBridge()) {
        if (c.fullscreen && h == 0 && w > 0) {
          RECT client{};
          if (!GetClientRect(owner_hwnd, &client)) return false;
          const int height = client.bottom - client.top;
          const int dock_height = std::min(height, MulDiv(
              kFullscreenDockLogicalHeight, QueryHwndDpi(owner_hwnd), 96));
          dock.MoveAndResize({0, height - dock_height, w, dock_height});
          bridge.Hide();
          dock.Show();
          return true;
        }
        dock.Hide();
      }
    }
    if (w <= 0 || h <= 0) {
      bridge.MoveAndResize(winrt::Windows::Graphics::RectInt32{0, 0, 0, 0});
      bridge.Hide();
    } else {
      bridge.MoveAndResize(winrt::Windows::Graphics::RectInt32{x, y, w, h});
      bridge.Show();
    }
    return true;
  } catch (const winrt::hresult_error& e) {
    LogHresult("LayoutRemoteChrome failed", e.code());
  } catch (...) {
  }
  return false;
}

void UpdateRemoteChromeSnapshot(HWND owner_hwnd, const MdJsonValue& args) {
  auto it = g_chromes.find(owner_hwnd);
  if (it == g_chromes.end() || !it->second) {
    return;
  }
  auto chrome = it->second;
  RemoteChromeInstance& c = *chrome;

  std::vector<ChromeTabRow> next_rows;
  if (const MdJsonValue* tabs = args.Find("tabs"); tabs && tabs->IsArray()) {
    next_rows.reserve(tabs->array_val.size());
    for (const auto& entry : tabs->array_val) {
      if (!entry.IsObject()) {
        continue;
      }
      std::string sid = entry.GetString("sessionID");
      std::string name = entry.GetString("name");
      if (sid.empty()) {
        continue;
      }
      ChromeTabRow row;
      row.session_id = std::move(sid);
      row.name = std::move(name);
      row.unread = entry.GetInt("unread", 0);
      next_rows.push_back(std::move(row));
    }
  }

  std::string next_selected = args.GetString("selected");
  const MdJsonValue* labels = args.Find("labels");
  auto get_label = [labels](const char* key) -> std::string {
    return (labels && labels->IsObject()) ? labels->GetString(key) : "";
  };
  std::string next_close_label = get_label("close");

  bool next_fullscreen = c.fullscreen;
  if (const MdJsonValue* fs = args.Find("fullscreen"); fs && fs->IsBool()) {
    next_fullscreen = fs->bool_val;
  }
  if (next_fullscreen != c.fullscreen) {
    if (next_fullscreen) EndCaptionPress(c);
    c.fullscreen = next_fullscreen;
    if (c.dock.source) {
      CloseActiveChromeMenu(c);
      CloseRemotePanel(owner_hwnd);
      SetDockExpanded(c.dock, true);
      ScheduleRestoreCanvas(owner_hwnd);
    }
    UpdateFullscreenVisual(c);
  }

  if (c.rows != next_rows || c.selected != next_selected ||
      c.close_label != next_close_label) {
    bool switched = (c.selected != next_selected);
    const bool unread_only =
        !switched && c.close_label == next_close_label &&
        c.rows.size() == next_rows.size() && c.tab_text.size() == c.rows.size() &&
        std::equal(c.rows.begin(), c.rows.end(), next_rows.begin(),
                   [](const ChromeTabRow& a, const ChromeTabRow& b) {
                     return a.session_id == b.session_id && a.name == b.name;
                   });
    if (unread_only) {
      for (size_t i = 0; i < next_rows.size(); ++i) {
        if (c.rows[i].unread == next_rows[i].unread) continue;
        const auto title = TabDisplayTitle(next_rows[i]);
        auto& view = c.tab_text[i];
        view.label.Text(Utf8ToWide(title));
        SetTooltipIfNonEmpty(view.button, title);
        SetAccessibilityName(view.button, title);
      }
    }
    for (auto& row : next_rows) {
      const auto previous = std::find_if(c.rows.begin(), c.rows.end(), [&](const auto& old) {
        return old.session_id == row.session_id;
      });
      if (previous != c.rows.end()) row.gallery_connected_at = previous->gallery_connected_at;
    }
    c.rows = std::move(next_rows);
    c.selected = std::move(next_selected);
    c.close_label = std::move(next_close_label);
    if (switched) DismissInactiveSessionCards(owner_hwnd, c.selected);
    if (switched ||
        (c.active_flyout &&
         std::none_of(c.rows.begin(), c.rows.end(), [&](const ChromeTabRow& row) {
           return row.session_id == c.pending_session_id;
         }))) {
      CloseActiveChromeMenu(c);
      CloseRemotePanel(owner_hwnd);
      DismissSessionFormSheet(owner_hwnd, /*restore_focus=*/true);
    }
    if (!unread_only) RebuildTabs(c);
    if (switched) {
      ScheduleRestoreCanvas(owner_hwnd);
    }
  }

  bool ready = args.GetBool("ready", false);
  c.last_ready = ready;
  // A snapshot reports readiness for the selected tab only.
  const auto selected = std::find_if(c.rows.begin(), c.rows.end(), [&](const auto& row) {
    return row.session_id == c.selected;
  });
  if (selected != c.rows.end()) {
    if (!ready) {
      selected->gallery_connected_at = 0;
    } else if (!selected->gallery_connected_at) {
      selected->gallery_connected_at = std::chrono::duration_cast<std::chrono::milliseconds>(
          std::chrono::system_clock::now().time_since_epoch()).count();
    }
  }
  RefreshGallerySessions();
  bool has_selection = !c.selected.empty();
  const MdJsonValue empty_labels;
  const auto& tool_labels = labels ? *labels : empty_labels;
  const bool labels_changed = !(tool_labels == c.last_tool_labels);
  if (c.control_center && c.control_center.IsEnabled() != has_selection) {
    c.control_center.IsEnabled(has_selection);
  }
  if (labels_changed) {
    if (c.control_center && c.control_label) {
      const auto label = get_label("control");
      c.control_label.Text(Utf8ToWide(label));
      SetAccessibilityName(c.control_center, label);
    }
    c.last_tool_labels = tool_labels;
    if (c.min_btn) {
      const auto label = get_label("minimize");
      SetTooltipIfNonEmpty(c.min_btn, label);
      SetAccessibilityName(c.min_btn, label);
    }
    if (c.close_btn) {
      const auto label = get_label("closeWindow");
      SetTooltipIfNonEmpty(c.close_btn, label);
      SetAccessibilityName(c.close_btn, label);
    }
    UpdateMaximizeVisual(c);
  }
  if (c.panels_enabled) {
    if (!ready || (c.pending_active && c.pending_session_id != c.selected)) {
      CloseRemotePanel(owner_hwnd);
      DismissSessionFormSheet(owner_hwnd, /*restore_focus=*/true);
    }
    if (c.signal_btn && c.signal_btn.IsEnabled() != (has_selection && ready)) {
      c.signal_btn.IsEnabled(has_selection && ready);
    }
  }
  UpdateFullscreenDock(c, args);

  bool relative = args.GetBool("relative", false);
  bool has_delay = false;
  int64_t delay_ms = -1;
  if (const MdJsonValue* dv = args.Find("delay"); dv && dv->IsNumber()) {
    delay_ms = dv->AsInt(-1);
    has_delay = (delay_ms >= 0);
  }

  int active_bars = 0;
  WUI::Color sig_color = kSignalMutedText;
  if (has_delay) {
    if (delay_ms <= 50) {
      active_bars = 4;
      sig_color = kSignalStrong;
    } else if (delay_ms <= 120) {
      active_bars = 3;
      sig_color = kSignalStrong;
    } else if (delay_ms <= 250) {
      active_bars = 2;
      sig_color = kSignalMid;
    } else {
      active_bars = 1;
      sig_color = kSignalBad;
    }
  }

  for (int i = 0; i < 4; ++i) {
    if (c.signal_bars[i]) {
      const auto color = i < active_bars ? sig_color : kSignalInactiveBar;
      auto brush = c.signal_bars[i].Background().try_as<MUXMedia::SolidColorBrush>();
      if (!brush || brush.Color() != color) c.signal_bars[i].Background(Brush(color));
    }
  }

  if (c.signal_text) {
    std::wstring txt;
    if (relative) {
      txt = L"Ctrl+Alt";
    } else if (has_delay) {
      const auto translated_delay = args.GetString("delayText");
      txt = translated_delay.empty() ? std::to_wstring(delay_ms) + L" ms"
                                     : Utf8ToWide(translated_delay);
    } else {
      txt = L"\u2014";
    }
    if (std::wstring_view(c.signal_text.Text()) != txt) c.signal_text.Text(txt);
    const auto color = has_delay ? sig_color : kSignalMutedText;
    auto brush = c.signal_text.Foreground().try_as<MUXMedia::SolidColorBrush>();
    if (!brush || brush.Color() != color) c.signal_text.Foreground(Brush(color));
  }
  auto status = args.GetString("status");
  const auto info_label = c.panels_enabled ? get_label("info") : std::string();
  const auto& label = info_label.empty() ? status : info_label;
  MUX::FrameworkElement signal = c.signal_panel;
  if (c.panels_enabled && c.signal_btn) signal = c.signal_btn;
  if (!signal) return;
  if (status != c.last_signal_status) SetTooltipIfNonEmpty(signal, status);
  if (label != c.last_signal_label) {
    SetAccessibilityName(signal, label);
    c.last_signal_label = label;
  }
  c.last_signal_status = std::move(status);
}

bool EnableRemoteChromePanels(HWND owner_hwnd) {
  auto it = g_chromes.find(owner_hwnd);
  if (it == g_chromes.end() || !it->second) {
    return false;
  }
  auto chrome = it->second;
  RemoteChromeInstance& c = *chrome;
  if (!c.chrome_hwnd || !IsWindow(c.chrome_hwnd) || !c.source || !c.root_grid ||
      !c.signal_btn) {
    return false;
  }
  try {
    if (c.panels_enabled) return true;
    auto panel = c.signal_panel;
    auto button = c.signal_btn;
    if (!c.actions_host || !panel) return false;
    auto children = c.actions_host.Children();
    uint32_t index = 0;
    if (!children.IndexOf(panel, index)) return false;
    if (!c.dock.source && !AttachFullscreenDock(c)) return false;

    StyleNonFocusableButton(button, kColorTransparent, kToolHoverBg,
                            kToolPressedBg, kToolFg, kToolFg, kToolFg,
                            kToolDisabledFg);
    button.IsEnabled(!c.selected.empty() && c.last_ready);
    auto margin = panel.Margin();
    children.RemoveAt(index);
    try {
      panel.Margin(MUX::Thickness{0, 0, 0, 0});
      button.Content(panel);
      children.InsertAt(index, button);
    } catch (...) {
      button.Content(nullptr);
      panel.Margin(margin);
      children.InsertAt(index, panel);
      throw;
    }
    c.last_signal_status.clear();
    c.last_signal_label.clear();
    c.panels_enabled = c.chrome_hwnd != nullptr;
    return c.panels_enabled;
  } catch (...) {
    return false;
  }
}

bool IsRemoteChromePanelsEnabled(HWND owner_hwnd) {
  auto it = g_chromes.find(owner_hwnd);
  return it != g_chromes.end() && it->second && it->second->chrome_hwnd &&
         it->second->panels_enabled;
}

bool IsRemoteSessionSelected(HWND owner_hwnd, std::string_view session_id) {
  auto it = g_chromes.find(owner_hwnd);
  return !session_id.empty() && it != g_chromes.end() &&
         it->second->panels_enabled && it->second->selected == session_id;
}

bool GetRemotePanelAnchor(HWND owner_hwnd,
                          std::string_view session_id,
                          MUX::FrameworkElement* out_anchor,
                          bool* out_align_right,
                          RECT* out_bounds) {
  if (out_anchor) {
    *out_anchor = nullptr;
  }
  auto it = g_chromes.find(owner_hwnd);
  if (it == g_chromes.end() || !it->second) {
    return false;
  }
  RemoteChromeInstance& c = *it->second;
  if (!c.chrome_hwnd || !c.panels_enabled || !c.last_ready || !c.pending_active ||
      c.pending_session_id != session_id || c.selected != session_id ||
      !c.pending_anchor || !c.pending_anchor.IsLoaded() || !c.root_grid ||
      !c.root_grid.XamlRoot() || !IsOwnerOrOwnedForeground(owner_hwnd) ||
      IsWindowModalAlertOpen(owner_hwnd) ||
      IsWindowSessionSheetOpen(owner_hwnd) || c.active_flyout != nullptr) {
    return false;
  }
  if (out_anchor) {
    *out_anchor = c.pending_anchor;
  }
  if (out_bounds) {
    const bool dock_anchor = c.fullscreen && c.dock.hwnd;
    const auto anchor = dock_anchor ? c.dock.toolbar.as<MUX::FrameworkElement>()
                                   : c.pending_anchor;
    const HWND island = dock_anchor ? c.dock.hwnd : c.chrome_hwnd;
    try {
      const auto origin = anchor.TransformToVisual(nullptr).TransformPoint({0, 0});
      const double scale = QueryHwndDpi(island) / 96.0;
      *out_bounds = {std::lround(origin.X * scale), std::lround(origin.Y * scale),
          std::lround((origin.X + anchor.ActualWidth()) * scale),
          std::lround((origin.Y + anchor.ActualHeight()) * scale)};
      MapWindowPoints(island, owner_hwnd, reinterpret_cast<POINT*>(out_bounds), 2);
    } catch (const winrt::hresult_error& error) {
      LogHresult("Get remote panel bounds failed", error.code());
      return false;
    }
  }
  if (out_align_right) {
    *out_align_right = c.pending_align_right;
  }
  return true;
}

bool CanShowRemoteFormSheet(HWND owner_hwnd, std::string_view session_id) {
  auto it = g_chromes.find(owner_hwnd);
  if (it == g_chromes.end() || !it->second) {
    return false;
  }
  RemoteChromeInstance& c = *it->second;
  if (!c.chrome_hwnd || !c.panels_enabled || !c.last_ready || !c.pending_active ||
      c.pending_session_id != session_id || c.selected != session_id ||
      !c.root_grid || !c.root_grid.XamlRoot() ||
      !IsOwnerOrOwnedForeground(owner_hwnd) ||
      IsWindowModalAlertOpen(owner_hwnd) || HasActiveRemotePanel(owner_hwnd)) {
    return false;
  }
  return true;
}

bool ShowRemoteChromeMenu(HWND owner_hwnd, const MdJsonValue& args) {
  auto it = g_chromes.find(owner_hwnd);
  if (it == g_chromes.end() || !it->second) {
    return false;
  }
  auto chrome = it->second;
  RemoteChromeInstance& c = *chrome;
  int64_t request_id = args.GetInt("requestId", 0);
  std::string sid = args.GetString("sessionID");
  const MdJsonValue* items = args.Find("items");
  if (request_id <= 0 || sid.empty() || !items || !items->IsArray() ||
      items->array_val.empty()) {
    return false;
  }

  bool tab_exists = false;
  for (const auto& row : c.rows) {
    if (row.session_id == sid) {
      tab_exists = true;
      break;
    }
  }
  if (!c.pending_active || c.pending_session_id != sid || !tab_exists ||
      !c.pending_anchor || !c.pending_anchor.IsLoaded() ||
      !IsOwnerOrOwnedForeground(owner_hwnd) ||
      IsWindowModalAlertOpen(owner_hwnd) ||
      IsWindowSessionSheetOpen(owner_hwnd) ||
      HasActiveRemotePanel(owner_hwnd) || c.active_flyout != nullptr) {
    return false;
  }

  try {
    MUXC::MenuFlyout flyout;
    auto placement = c.fullscreen && c.dock.source
                         ? MUXCP::FlyoutPlacementMode::TopEdgeAlignedRight
                         : c.pending_align_right
                               ? MUXCP::FlyoutPlacementMode::BottomEdgeAlignedRight
                               : MUXCP::FlyoutPlacementMode::BottomEdgeAlignedLeft;
    flyout.Placement(placement);
    flyout.ShouldConstrainToRootBounds(false);

    // UU Windows 4.50 QMenu QSS presenter styling (matches DeviceInfoTitle menu).
    try {
      MUX::Style presenter_style(
          winrt::xaml_typename<MUXC::MenuFlyoutPresenter>());
      auto add_setter = [&](MUX::DependencyProperty const& prop,
                            winrt::Windows::Foundation::IInspectable const& v) {
        MUX::Setter s;
        s.Property(prop);
        s.Value(v);
        presenter_style.Setters().Append(s);
      };
      add_setter(MUXC::Control::BackgroundProperty(),
                 Brush(WUI::Color{0xFA, 0xFF, 0xFF, 0xFF}));
      add_setter(MUXC::Control::BorderBrushProperty(),
                 Brush(WUI::Color{0x0F, 0, 0, 0}));
      add_setter(MUXC::Control::BorderThicknessProperty(),
                 winrt::box_value(MUX::Thickness{1, 1, 1, 1}));
      add_setter(MUXC::Control::CornerRadiusProperty(),
                 winrt::box_value(UniformRadius(7.0)));
      add_setter(MUXC::Control::PaddingProperty(),
                 winrt::box_value(MUX::Thickness{0, 2, 0, 2}));
      add_setter(MUX::FrameworkElement::MinWidthProperty(),
                 winrt::box_value(164.0));
      flyout.MenuFlyoutPresenterStyle(presenter_style);
    } catch (...) {
    }

    c.active_menu_request_id = request_id;
    c.active_menu_replied = false;
    c.active_flyout = flyout;

    PopulateMenuItems(flyout.Items(), *items, [owner_hwnd, request_id](int64_t id) {
      auto sit = g_chromes.find(owner_hwnd);
      if (sit != g_chromes.end() && sit->second &&
          sit->second->active_menu_request_id == request_id) {
        ResolveActiveChromeMenu(*sit->second, &id);
      }
    });

    auto alive = GetLifetime();
    auto dq = GetDispatcherQueue();
    c.flyout_closed_revoker = flyout.Closed(
        winrt::auto_revoke,
        [owner_hwnd, request_id, alive, dq](
            winrt::Windows::Foundation::IInspectable const&,
            winrt::Windows::Foundation::IInspectable const&) {
          auto sit = g_chromes.find(owner_hwnd);
          if (sit == g_chromes.end() || !sit->second) {
            return;
          }
          RemoteChromeInstance& inst = *sit->second;
          if (inst.active_menu_request_id != request_id ||
              inst.active_menu_replied) {
            return;
          }
          if (!alive || !alive->load() || !dq) {
            ResolveActiveChromeMenu(inst, nullptr);
            return;
          }
          try {
            CancelMenuGraceTimer(inst);
            auto timer = dq.CreateTimer();
            timer.Interval(std::chrono::milliseconds(40));
            timer.IsRepeating(false);
            inst.menu_grace_revoker = timer.Tick(
                winrt::auto_revoke,
                [owner_hwnd, request_id, alive](
                    MUD::DispatcherQueueTimer const&,
                    winrt::Windows::Foundation::IInspectable const&) {
                  if (!alive->load()) {
                    return;
                  }
                  auto cur = g_chromes.find(owner_hwnd);
                  if (cur != g_chromes.end() && cur->second &&
                      cur->second->active_menu_request_id == request_id &&
                      !cur->second->active_menu_replied) {
                    ResolveActiveChromeMenu(*cur->second, nullptr);
                  }
                });
            inst.menu_grace_timer = timer;
            timer.Start();
          } catch (...) {
            ResolveActiveChromeMenu(inst, nullptr);
          }
        });

    flyout.ShowAt(c.pending_anchor);
    if (c.panels_enabled && args.GetBool("reportUnavailable", false) &&
        c.active_flyout && !flyout.IsOpen()) {
      c.active_menu_replied = true;
      ResolveActiveChromeMenu(c, nullptr);
      return false;
    }
    return true;
  } catch (const winrt::hresult_error& e) {
    LogHresult("ShowRemoteChromeMenu failed", e.code());
    c.active_menu_replied = true;
    ResolveActiveChromeMenu(c, nullptr);
  } catch (...) {
    c.active_menu_replied = true;
    ResolveActiveChromeMenu(c, nullptr);
  }
  return false;
}

void OnRemoteChromeActionDone(HWND owner_hwnd, int64_t seq) {
  auto it = g_chromes.find(owner_hwnd);
  if (it == g_chromes.end() || !it->second) {
    return;
  }
  auto chrome = it->second;
  RemoteChromeInstance& c = *chrome;
  if (c.pending_active && (seq <= 0 || c.pending_seq == seq)) {
    CloseRemotePanel(owner_hwnd);
    CloseActiveChromeMenu(c);
    c.pending_active = false;
    c.pending_anchor = nullptr;
    ScheduleRestoreCanvas(owner_hwnd);
  }
}

void SetFullscreenQualityOpen(HWND owner_hwnd, bool open) {
  auto it = g_chromes.find(owner_hwnd);
  if (it == g_chromes.end()) return;
  auto& dock = it->second->dock;
  for (const auto& tool : dock.tools) {
    if (tool.action != "quality") continue;
    constexpr SessionPaint active_fill{{255, 0xDD, 0xF0, 0xE7}, session_night::accent_fill};
    constexpr SessionPaint active_ink{{255, 0x0E, 0x5F, 0x43}, session_night::accent_on_fill};
    const auto background = open ? active_fill : SessionPaint{kColorTransparent};
    const auto foreground = open ? active_ink : kDockInk;
    StyleFullscreenButton(tool.button, dock.palette, background,
                          open ? background : kDockHover,
                          open ? background : kDockPressed, foreground);
    if (open) {
      tool.label.Foreground(dock.palette(foreground));
      tool.icon.Foreground(dock.palette(foreground));
    } else {
      tool.label.ClearValue(MUXC::TextBlock::ForegroundProperty());
      tool.icon.ClearValue(MUXC::IconElement::ForegroundProperty());
    }
    break;
  }
}

void RestoreRemoteChromeCanvas(HWND owner_hwnd) {
  auto it = g_chromes.find(owner_hwnd);
  if (it == g_chromes.end() || !it->second) {
    return;
  }
  auto chrome = it->second;
  RestoreCanvasNow(*chrome);
}

void OnRemoteChromeWindowActivate(HWND owner_hwnd,
                                  bool active,
                                  bool click_in_chrome,
                                  HWND next_active) {
  auto it = g_chromes.find(owner_hwnd);
  if (it == g_chromes.end() || !it->second) {
    return;
  }
  auto chrome = it->second;
  RemoteChromeInstance& c = *chrome;
  if (!active) EndCaptionPress(c);
  c.window_active = active;
  UpdateBarBackground(c);

  if (!active) {
    c.max_nc_hover = false;
    c.max_nc_pressed = false;
    UpdateMaximizeVisual(c);
    if (!IsOwnerOrOwnedWindow(owner_hwnd, next_active)) {
      CloseRemotePanel(owner_hwnd);
    }
    CloseActiveChromeMenu(c);
    PublishCanvasFocus(c, false);
  } else if (!click_in_chrome || GetFocus() == c.view_hwnd) {
    ScheduleRestoreCanvas(owner_hwnd);
  }
}

void OnRemoteChromeNcState(HWND owner_hwnd, bool max_hover, bool max_pressed) {
  auto it = g_chromes.find(owner_hwnd);
  if (it == g_chromes.end() || !it->second) {
    return;
  }
  auto chrome = it->second;
  RemoteChromeInstance& c = *chrome;
  if (c.max_nc_hover != max_hover || c.max_nc_pressed != max_pressed) {
    c.max_nc_hover = max_hover;
    c.max_nc_pressed = max_pressed;
    UpdateMaximizeVisual(c);
  }
}

void OnRemoteChromeModalChanged(HWND owner_hwnd, bool modal_open) {
  auto it = g_chromes.find(owner_hwnd);
  if (it == g_chromes.end() || !it->second) {
    return;
  }
  auto chrome = it->second;
  RemoteChromeInstance& c = *chrome;
  if (modal_open) {
    CloseRemotePanel(owner_hwnd);
    CloseActiveChromeMenu(c);
    PublishCanvasFocus(c, false);
  } else {
    ScheduleRestoreCanvas(owner_hwnd);
  }
}

void OnRemoteChromeBrandIconUpdated() {
  for (auto& kv : g_chromes) {
    if (kv.second) {
      ApplyBrandIconToChrome(*kv.second);
    }
  }
}

void DetachRemoteChrome(HWND owner_hwnd) {
  auto it = g_chromes.find(owner_hwnd);
  if (it == g_chromes.end()) {
    CleanupWindowRemotePanels(owner_hwnd);
    return;
  }
  auto inst = std::move(it->second);
  g_chromes.erase(it);
  RefreshGallerySessions();
  DismissInactiveSessionCards(owner_hwnd, {});
  CleanupWindowRemotePanels(owner_hwnd);
  if (inst) {
    TeardownChromeInstance(*inst);
    if (inst->panels_enabled && g_chromes.find(owner_hwnd) == g_chromes.end() &&
        !IsWindowModalAlertOpen(owner_hwnd) && !IsWindowSessionSheetOpen(owner_hwnd) &&
        IsOwnerForeground(owner_hwnd) && IsWindowEnabled(owner_hwnd) &&
        IsChild(owner_hwnd, inst->view_hwnd)) {
      SetFocus(inst->view_hwnd);
      if (GetFocus() == inst->view_hwnd) PublishCanvasFocus(*inst, true);
    }
  }
}

std::vector<GalleryOutgoingSession> GetGalleryOutgoingSessions() {
  std::vector<GalleryOutgoingSession> sessions;
  for (const auto& [owner, chrome] : g_chromes) {
    if (!chrome || !IsWindow(owner)) continue;
    for (const auto& row : chrome->rows) {
      if (row.gallery_connected_at) {
        sessions.push_back({owner, row.session_id, row.name, row.gallery_connected_at});
      }
    }
  }
  std::sort(sessions.begin(), sessions.end(), [](const auto& left, const auto& right) {
    if (left.connected_at != right.connected_at) return left.connected_at < right.connected_at;
    return left.id < right.id;
  });
  return sessions;
}

bool HasAnyRemoteChrome() {
  return !g_chromes.empty();
}

size_t GetRemoteChromeCount() {
  return g_chromes.size();
}

bool IsRemoteChromeFlutterViewHwnd(HWND hwnd) {
  if (!hwnd) {
    return false;
  }
  for (const auto& kv : g_chromes) {
    if (!kv.second || !kv.second->view_hwnd) {
      continue;
    }
    HWND view = kv.second->view_hwnd;
    HWND dock = kv.second->dock.hwnd;
    if ((hwnd == view || IsChild(view, hwnd)) &&
        (!dock || (hwnd != dock && !IsChild(dock, hwnd)))) {
      return true;
    }
  }
  return false;
}

void ShutdownRemoteChromes() {
  auto chromes = std::move(g_chromes);
  g_chromes.clear();
  for (auto& kv : chromes) {
    if (kv.second) {
      TeardownChromeInstance(*kv.second);
    }
  }
}

}  // namespace md_winui_internal
