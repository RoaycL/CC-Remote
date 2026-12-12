#pragma once

#include <mutex>

#include "md_winui.h"
#include "md_winui_internal.h"

namespace md_winui_internal {
namespace {

using TrayMenuCallback = void (*)(uint32_t);
constexpr wchar_t kTrayMenuClass[] = L"CCRemoteWinUITrayMenu";
constexpr WUI::Color kTrayInk{255, 0x1c, 0x23, 0x20};
constexpr WUI::Color kTrayMuted{255, 0x8a, 0x93, 0x8d};
constexpr WUI::Color kTrayGreen{255, 0x16, 0x82, 0x5d};
constexpr WUI::Color kTraySurface{255, 0xf8, 0xfa, 0xf9};
constexpr WUI::Color kTrayDivider{255, 0xe2, 0xe5, 0xe0};

std::mutex g_tray_dispatch_mutex;
MUD::DispatcherQueue g_tray_dispatch{nullptr};
HWND g_tray_menu_hwnd = nullptr;
MUX::Hosting::DesktopWindowXamlSource g_tray_menu_source{nullptr};

void SetTrayMenuDispatcher(MUD::DispatcherQueue const& queue) {
  std::lock_guard lock(g_tray_dispatch_mutex);
  g_tray_dispatch = queue;
}

void CloseTrayMenu() {
  if (const auto hwnd = std::exchange(g_tray_menu_hwnd, nullptr)) {
    if (g_tray_menu_source) {
      try {
        g_tray_menu_source.Close();
      } catch (const winrt::hresult_error& e) {
        LogHresult("Closing tray menu island", e.code());
      }
      g_tray_menu_source = nullptr;
    }
    DestroyWindow(hwnd);
  }
}

LRESULT CALLBACK TrayMenuWndProc(HWND hwnd, UINT message, WPARAM wp, LPARAM lp) {
  if (message == WM_ACTIVATE && LOWORD(wp) == WA_INACTIVE) {
    PostMessageW(hwnd, WM_CLOSE, 0, 0);
  }
  if (message == WM_CLOSE && hwnd == g_tray_menu_hwnd) {
    CloseTrayMenu();
    return 0;
  }
  if (message == WM_ERASEBKGND) return 1;
  return DefWindowProcW(hwnd, message, wp, lp);
}

MUXC::TextBlock TrayText(std::string_view text, double size, WUIT::FontWeight weight,
                         WUI::Color color) {
  MUXC::TextBlock label;
  label.Text(Utf8ToWide(text));
  label.FontSize(size);
  label.FontFamily(UiFont());
  label.FontWeight(weight);
  label.Foreground(Brush(color));
  label.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  label.VerticalAlignment(MUX::VerticalAlignment::Center);
  return label;
}

void AddTrayDivider(const MUXC::StackPanel& body) {
  MUXC::Border line;
  line.Height(1);
  line.Background(Brush(kTrayDivider));
  body.Children().Append(line);
}

MUXC::Button AddTrayAction(const MUXC::StackPanel& body, std::string_view label,
                           uint32_t id, TrayMenuCallback select, HWND hwnd) {
  const bool primary = id == 1;
  MUXC::Button button;
  button.Content(winrt::box_value(Utf8ToWide(label)));
  button.MinHeight(0);
  button.Height(28);
  button.FontSize(13);
  button.FontFamily(UiFont());
  button.Padding(MUX::Thickness{12, 0, 12, 0});
  button.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
  button.HorizontalContentAlignment(MUX::HorizontalAlignment::Left);
  button.CornerRadius(UniformRadius(6));
  StyleFlatButton(button, primary ? kTrayGreen : kColorTransparent,
                  primary ? WUI::Color{255, 0x0e, 0x6e, 0x4d} : WUI::Color{255, 0xdd, 0xf0, 0xe7},
                  primary ? WUI::Color{255, 0x0c, 0x60, 0x43} : WUI::Color{255, 0xcd, 0xe8, 0xdb},
                  primary ? kColorWhite : kTrayInk, primary ? kColorWhite : kTrayInk,
                  primary ? kColorWhite : kTrayInk);
  button.Click([id, select, hwnd](auto const&, auto const&) {
    if (g_tray_menu_hwnd == hwnd && PostMessageW(hwnd, WM_CLOSE, 0, 0)) select(id);
  });
  body.Children().Append(button);
  return button;
}

bool PresentTrayMenu(POINT point, const MdJsonValue& args, TrayMenuCallback select) {
  const auto module = GetDllModule();
  WNDCLASSEXW type{};
  type.cbSize = sizeof(type);
  type.style = CS_DROPSHADOW;
  type.lpfnWndProc = &TrayMenuWndProc;
  type.hInstance = module;
  type.hCursor = LoadCursorW(nullptr, IDC_ARROW);
  type.lpszClassName = kTrayMenuClass;
  if (!RegisterClassExW(&type) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) return false;

  MONITORINFO monitor{};
  monitor.cbSize = sizeof(monitor);
  if (!GetMonitorInfoW(MonitorFromPoint(point, MONITOR_DEFAULTTONEAREST), &monitor)) return false;
  CloseTrayMenu();
  const auto hwnd = CreateWindowExW(WS_EX_TOOLWINDOW | WS_EX_TOPMOST, type.lpszClassName,
      L"CC Remote", WS_POPUP | WS_CLIPCHILDREN, point.x, point.y, 1, 1, nullptr, nullptr,
      module, nullptr);
  if (!hwnd) return false;
  g_tray_menu_hwnd = hwnd;

  const auto quit = args.GetString("quit");
  const auto dpi = GetDpiForWindow(hwnd);
  const int width = MulDiv(260, dpi, 96);
  const int height = MulDiv(quit.empty() ? 149 : 180, dpi, 96);
  const int gap = MulDiv(4, dpi, 96);
  const auto& work = monitor.rcWork;
  const auto x = std::clamp(point.x - width, work.left, std::max(work.left, work.right - width));
  const auto y = std::clamp(point.y < work.top + height ? point.y + gap : point.y - height - gap,
                            work.top, std::max(work.top, work.bottom - height));
  SetWindowPos(hwnd, HWND_TOPMOST, x, y, width, height, SWP_NOACTIVATE);
  const auto radius = MulDiv(20, dpi, 96);
  if (const auto region = CreateRoundRectRgn(0, 0, width + 1, height + 1, radius, radius)) {
    if (!SetWindowRgn(hwnd, region, FALSE)) DeleteObject(region);
  }

  MUXC::StackPanel body;
  body.RequestedTheme(MUX::ElementTheme::Light);
  body.Background(Brush(kTraySurface));
  body.Padding(MUX::Thickness{6, 6, 6, 6});
  body.Spacing(1);

  MUXC::StackPanel status;
  status.Height(48);
  status.Padding(MUX::Thickness{12, 7, 12, 7});
  status.Spacing(2);
  MUXC::StackPanel title;
  title.Orientation(MUXC::Orientation::Horizontal);
  title.Spacing(6);
  MUXS::Ellipse dot;
  dot.Width(8);
  dot.Height(8);
  dot.Fill(Brush(args.GetBool("running") ? kTrayGreen : kTrayMuted));
  title.Children().Append(dot);
  title.Children().Append(TrayText(args.GetString("title"), 13, kWeightBold, kTrayInk));
  status.Children().Append(title);
  status.Children().Append(TrayText(args.GetString("detail"), 12, kWeightNormal, kTrayMuted));
  body.Children().Append(status);
  AddTrayDivider(body);
  const auto open = AddTrayAction(body, args.GetString("open"), 1, select, hwnd);
  AddTrayAction(body, args.GetString("lock"), 2, select, hwnd);
  AddTrayAction(body, args.GetString("update"), 3, select, hwnd);
  if (!quit.empty()) {
    AddTrayDivider(body);
    AddTrayAction(body, quit, 4, select, hwnd);
  }
  body.PreviewKeyDown([hwnd](auto const&, const MUXI::KeyRoutedEventArgs& key) {
    if (key.Key() == winrt::Windows::System::VirtualKey::Escape) {
      key.Handled(true);
      PostMessageW(hwnd, WM_CLOSE, 0, 0);
    }
  });
  body.Loaded([button = winrt::make_weak(open)](auto const&, auto const&) {
    if (auto target = button.get()) target.Focus(MUX::FocusState::Programmatic);
  });

  g_tray_menu_source = MUX::Hosting::DesktopWindowXamlSource();
  g_tray_menu_source.Initialize(winrt::Microsoft::UI::GetWindowIdFromWindow(hwnd));
  g_tray_menu_source.Content(body);
  const auto bridge = g_tray_menu_source.SiteBridge();
  bridge.MoveAndResize({0, 0, width, height});
  bridge.Show();
  ShowWindow(hwnd, SW_SHOW);
  SetForegroundWindow(hwnd);
  return GetForegroundWindow() == hwnd;
}

}  // namespace
}  // namespace md_winui_internal

extern "C" MD_WINUI_API int md_winui_show_tray_menu(
    int32_t x, int32_t y, const char* state, md_winui_internal::TrayMenuCallback select) {
  using namespace md_winui_internal;
  if (!state || !select) return 0;
  try {
    MdJsonValue args;
    if (!MdJsonParse(state, &args) || args.GetString("open").empty()) return 0;
    MUD::DispatcherQueue queue{nullptr};
    {
      std::lock_guard lock(g_tray_dispatch_mutex);
      queue = g_tray_dispatch;
    }
    return queue && queue.TryEnqueue([point = POINT{x, y}, args = std::move(args), select] {
      try {
        const auto alive = GetLifetime();
        if (alive && alive->load() && IsWindow(GetHostHwnd()) &&
            PresentTrayMenu(point, args, select)) return;
      } catch (const winrt::hresult_error& e) {
        LogHresult("Showing tray menu", e.code());
      } catch (...) {
        LogDebug("Showing tray menu failed.");
      }
      CloseTrayMenu();
      select(0);
    });
  } catch (...) {
    return 0;
  }
}
