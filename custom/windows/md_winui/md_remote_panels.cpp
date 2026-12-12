#include "pch.h"

#include <limits>

#include "md_json.h"
#include "md_session_palette.h"
#include "md_symbols.h"
#include "md_winui_internal.h"
#include "md_status_dialogs.h"

namespace md_winui_internal {
namespace {

namespace MUXA = winrt::Microsoft::UI::Xaml::Automation;
namespace MUXH = winrt::Microsoft::UI::Xaml::Hosting;
namespace WSys = winrt::Windows::System;

constexpr wchar_t kSessionSheetWindowClass[] = L"MyDeskWinuiSessionSheet";

// UU Remote Windows 4.50 remote panel & session dialog tokens
// (GameViewer.exe QMenu @0x40e0300, #segLine @0x40efe58, StatisticsBall @0x40ee7c8,
// signal_small/big_* @0x40afa18/@0x40f00b8, link button @0x4106f20,
// ControllerShortcutEditDialog @0x40f5520).
constexpr WUI::Color kPanelBg{0xFA, 0xFF, 0xFF, 0xFF};           // kFillAlmostWhiteAlpha250
constexpr WUI::Color kPanelBorder{0x0F, 0x00, 0x00, 0x00};       // kFillBlackAlpha15
constexpr WUI::Color kPanelDivider{0x17, 0x00, 0x00, 0x00};      // #segLine kFillBlackAlpha23
constexpr WUI::Color kPanelSep{255, 0xEF, 0xEF, 0xEF};           // UU menu separator
constexpr WUI::Color kPanelTitleFg{255, 0x04, 0x0B, 0x18};       // ThemeColor @0x40fece0
constexpr WUI::Color kPanelLabelMuted{0x9A, 0x00, 0x00, 0x00};   // kTextBlackAlpha154
constexpr WUI::Color kPanelHintFg{255, 0x4D, 0x50, 0x4F};        // UU menu hint
constexpr WUI::Color kPanelRowHover{0x0D, 0x00, 0x00, 0x00};     // kFillBlackAlpha13
constexpr WUI::Color kPanelRowPressed{0x1A, 0x00, 0x00, 0x00};   // black 0.10
constexpr WUI::Color kPanelDisabledFg{255, 0xA8, 0xAB, 0xB2};    // disabled label
constexpr WUI::Color kPanelDestructiveFg{255, 0xC9, 0x40, 0x32}; // UU exit/destructive red
constexpr WUI::Color kLinkNormal{255, 0x3A, 0x7B, 0xFC};         // @0x4106f20
constexpr WUI::Color kLinkHover{255, 0x0B, 0x66, 0xDD};          // @0x4106f91
constexpr WUI::Color kLinkPressed{255, 0x17, 0x40, 0xB0};        // @0x4106ff7
constexpr WUI::Color kSignalStrong{255, 0x00, 0xB6, 0x75};       // signal_big_strong
constexpr WUI::Color kSignalMid{255, 0xE5, 0x7C, 0x00};          // signal_big_mid
constexpr WUI::Color kSignalBad{255, 0xED, 0x29, 0x3A};          // signal_big_bad
constexpr WUI::Color kSignalInactiveBar{0x1A, 0x00, 0x00, 0x00}; // black 0.10

constexpr WUI::Color kSecBtnBg{255, 0xFF, 0xFF, 0xFF};
constexpr WUI::Color kSecBtnHover{255, 0xF2, 0xF4, 0xF7};
constexpr WUI::Color kSecBtnPressed{255, 0xE4, 0xE8, 0xEE};
constexpr WUI::Color kSecBtnBorder{255, 0xD0, 0xD4, 0xDC};

constexpr WUI::Color kSessionPanelText{255, 0x1C, 0x23, 0x20};
constexpr WUI::Color kSessionPanelMuted{255, 0x5C, 0x66, 0x60};
constexpr WUI::Color kSessionPanelSurface{255, 0xF3, 0xF4, 0xF1};
constexpr WUI::Color kSessionPanelGreen{255, 0x16, 0x82, 0x5D};

using GetDpiForWindowFn = UINT(WINAPI*)(HWND);
using AdjustWindowRectExForDpiFn = BOOL(WINAPI*)(LPRECT, DWORD, BOOL, DWORD, UINT);
using DwmSetWindowAttributeFn = HRESULT(WINAPI*)(HWND, DWORD, LPCVOID, DWORD);

UINT QueryPanelDpi(HWND hwnd) {
  static GetDpiForWindowFn fn = []() -> GetDpiForWindowFn {
    HMODULE user32 = GetModuleHandleW(L"user32.dll");
    return user32 ? reinterpret_cast<GetDpiForWindowFn>(
                        GetProcAddress(user32, "GetDpiForWindow"))
                  : nullptr;
  }();
  if (fn && hwnd && IsWindow(hwnd)) {
    UINT dpi = fn(hwnd);
    if (dpi >= 96) {
      return dpi;
    }
  }
  return 96;
}

void AdjustWindowRectDpi(RECT* rc, DWORD style, DWORD ex_style, UINT dpi) {
  static AdjustWindowRectExForDpiFn fn = []() -> AdjustWindowRectExForDpiFn {
    HMODULE user32 = GetModuleHandleW(L"user32.dll");
    return user32 ? reinterpret_cast<AdjustWindowRectExForDpiFn>(
                        GetProcAddress(user32, "AdjustWindowRectExForDpi"))
                  : nullptr;
  }();
  if (fn) {
    fn(rc, style, FALSE, ex_style, dpi);
  } else {
    AdjustWindowRectEx(rc, style, FALSE, ex_style);
  }
}

void TryLightWindowTitleBar(HWND hwnd) {
  if (!hwnd) {
    return;
  }
  HMODULE dwm = GetModuleHandleW(L"dwmapi.dll");
  if (!dwm) {
    return;
  }
  auto set_attr = reinterpret_cast<DwmSetWindowAttributeFn>(
      GetProcAddress(dwm, "DwmSetWindowAttribute"));
  if (!set_attr) {
    return;
  }
  BOOL dark = FALSE;
  set_attr(hwnd, 20, &dark, sizeof(dark));
  if (MdWindowsBuild() < 22000) return;
  DWORD caption_bg = 0x00FFFFFF;
  DWORD caption_fg = 0x00262626;
  set_attr(hwnd, 35, &caption_bg, sizeof(caption_bg));
  set_attr(hwnd, 36, &caption_fg, sizeof(caption_fg));
}

void CopyWindowIcons(HWND dst_hwnd, HWND owner_hwnd) {
  if (!dst_hwnd || !owner_hwnd || !IsWindow(owner_hwnd)) {
    return;
  }
  HICON small_icon = reinterpret_cast<HICON>(
      SendMessageW(owner_hwnd, WM_GETICON, ICON_SMALL, 0));
  if (!small_icon) {
    small_icon = reinterpret_cast<HICON>(
        GetClassLongPtrW(owner_hwnd, GCLP_HICONSM));
  }
  HICON big_icon = reinterpret_cast<HICON>(
      SendMessageW(owner_hwnd, WM_GETICON, ICON_BIG, 0));
  if (!big_icon) {
    big_icon = reinterpret_cast<HICON>(
        GetClassLongPtrW(owner_hwnd, GCLP_HICON));
  }
  if (small_icon) {
    SendMessageW(dst_hwnd, WM_SETICON, ICON_SMALL,
                 reinterpret_cast<LPARAM>(small_icon));
  }
  if (big_icon) {
    SendMessageW(dst_hwnd, WM_SETICON, ICON_BIG,
                 reinterpret_cast<LPARAM>(big_icon));
  }
}

bool IsHwndOrChild(HWND ancestor, HWND target) {
  if (!ancestor || !target) {
    return false;
  }
  return target == ancestor || IsChild(ancestor, target) != FALSE;
}

RECT GetOwnerWorkArea(HWND owner) {
  HMONITOR mon =
      (owner && IsWindow(owner))
          ? MonitorFromWindow(owner, MONITOR_DEFAULTTONEAREST)
          : MonitorFromPoint(POINT{0, 0}, MONITOR_DEFAULTTOPRIMARY);
  MONITORINFO mi{};
  mi.cbSize = sizeof(mi);
  if (mon && GetMonitorInfoW(mon, &mi)) {
    return mi.rcWork;
  }
  return RECT{0, 0, 1920, 1080};
}

void ComputeCenteredDialogRect(HWND owner,
                               int logical_w,
                               int logical_h,
                               DWORD style,
                               DWORD ex_style,
                               UINT dpi,
                               RECT* out_rect) {
  int client_w = MulDiv(logical_w, static_cast<int>(dpi), 96);
  int client_h = MulDiv(logical_h, static_cast<int>(dpi), 96);
  RECT adj{0, 0, client_w, client_h};
  AdjustWindowRectDpi(&adj, style, ex_style, dpi);
  int win_w = adj.right - adj.left;
  int win_h = adj.bottom - adj.top;

  RECT work = GetOwnerWorkArea(owner);
  int work_w = std::max(320, static_cast<int>(work.right - work.left));
  int work_h = std::max(240, static_cast<int>(work.bottom - work.top));
  win_w = std::min(win_w, std::max(320, work_w - 24));
  win_h = std::min(win_h, std::max(220, work_h - 24));

  RECT anchor = work;
  if (owner && IsWindow(owner) && IsWindowVisible(owner) && !IsIconic(owner)) {
    RECT owner_rc{};
    if (GetWindowRect(owner, &owner_rc) && owner_rc.right > owner_rc.left &&
        owner_rc.bottom > owner_rc.top) {
      anchor = owner_rc;
    }
  }

  int x = anchor.left + ((anchor.right - anchor.left) - win_w) / 2;
  int y = anchor.top + ((anchor.bottom - anchor.top) - win_h) / 2;
  int min_x = static_cast<int>(work.left);
  int min_y = static_cast<int>(work.top);
  int max_x = std::max(min_x, static_cast<int>(work.right) - win_w);
  int max_y = std::max(min_y, static_cast<int>(work.bottom) - win_h);
  x = std::clamp(x, min_x, max_x);
  y = std::clamp(y, min_y, max_y);

  out_rect->left = x;
  out_rect->top = y;
  out_rect->right = x + win_w;
  out_rect->bottom = y + win_h;
}

void SetA11yName(MUX::DependencyObject const& target, std::string_view text) {
  if (!target || text.empty()) {
    return;
  }
  try {
    MUXA::AutomationProperties::SetName(target, Utf8ToWide(text));
  } catch (...) {
  }
}

MUXC::TextBlock MakePanelText(std::string_view text,
                              double size,
                              WUIT::FontWeight weight,
                              WUI::Color color,
                              bool wrap = false) {
  MUXC::TextBlock tb;
  tb.Text(Utf8ToWide(text));
  tb.FontFamily(UiFont());
  tb.FontSize(size);
  tb.FontWeight(weight);
  tb.Foreground(Brush(color));
  if (wrap) {
    tb.TextWrapping(MUX::TextWrapping::Wrap);
  }
  return tb;
}

MUXC::FontIcon MakePanelIcon(std::string_view sf_symbol,
                             double size,
                             WUI::Color color) {
  MUXC::FontIcon icon;
  icon.FontFamily(IconFont());
  icon.Glyph(MdMapSfSymbol(sf_symbol));
  icon.FontSize(size);
  icon.Foreground(Brush(color));
  icon.VerticalAlignment(MUX::VerticalAlignment::Center);
  return icon;
}

void StylePrimarySheetButton(MUXC::Button const& btn) {
  StyleFlatButton(btn, kColorAccent, kColorAccentHover, kColorAccentPressed,
                  kColorWhite, kColorWhite, kColorWhite);
  auto res = btn.Resources();
  res.Insert(winrt::box_value(L"ButtonBackgroundDisabled"),
             Brush(kColorAccentSoft));
  res.Insert(winrt::box_value(L"ButtonForegroundDisabled"), Brush(kColorWhite));
}

void StyleDangerSheetButton(MUXC::Button const& btn) {
  StyleFlatButton(btn, kColorDanger, kColorDangerHover, kColorDangerPressed,
                  kColorWhite, kColorWhite, kColorWhite);
  auto res = btn.Resources();
  res.Insert(winrt::box_value(L"ButtonBackgroundDisabled"),
             Brush(kColorDangerSoft));
  res.Insert(winrt::box_value(L"ButtonForegroundDisabled"),
             Brush(kColorDanger));
}

void StyleSecondarySheetButton(MUXC::Button const& btn) {
  btn.Background(Brush(kSecBtnBg));
  btn.Foreground(Brush(kColorTextPrimary));
  btn.BorderBrush(Brush(kSecBtnBorder));
  btn.BorderThickness(MUX::Thickness{1, 1, 1, 1});
  auto res = btn.Resources();
  res.Insert(winrt::box_value(L"ButtonBackgroundPointerOver"),
             Brush(kSecBtnHover));
  res.Insert(winrt::box_value(L"ButtonBackgroundPressed"),
             Brush(kSecBtnPressed));
  res.Insert(winrt::box_value(L"ButtonForegroundPointerOver"),
             Brush(kColorTextPrimary));
  res.Insert(winrt::box_value(L"ButtonForegroundPressed"),
             Brush(kColorTextPrimary));
  res.Insert(winrt::box_value(L"ButtonBorderBrushPointerOver"),
             Brush(kSecBtnBorder));
  res.Insert(winrt::box_value(L"ButtonBorderBrushPressed"),
             Brush(kSecBtnBorder));
  res.Insert(winrt::box_value(L"ButtonBackgroundDisabled"),
             Brush(kColorCardBg));
  res.Insert(winrt::box_value(L"ButtonForegroundDisabled"),
             Brush(kColorActionDisabled));
  res.Insert(winrt::box_value(L"ButtonBorderBrushDisabled"),
             Brush(kColorCardBorder));
}

void DetachFromPanel(MUX::FrameworkElement const& elem) {
  if (!elem) {
    return;
  }
  try {
    if (auto parent = elem.Parent().try_as<MUXC::Panel>()) {
      uint32_t idx = 0;
      if (parent.Children().IndexOf(elem, idx)) {
        parent.Children().RemoveAt(idx);
      }
    }
  } catch (...) {
  }
}

// ===========================================================================
// 1. Remote Session Popover Panels (Flyout anchored to W6 RemoteChrome)
// ===========================================================================

struct PanelItemData {
  std::string type;
  int64_t id = -1;
  bool enabled = false;
  bool checked = false;
  bool destructive = false;
  std::string label;
  std::string hint;
  std::string subtitle;
  std::string symbol;
  std::vector<PanelItemData> children;
};

std::vector<PanelItemData> ParsePanelItems(const MdJsonValue* arr) {
  std::vector<PanelItemData> out;
  if (!arr || !arr->IsArray()) {
    return out;
  }
  out.reserve(arr->array_val.size());
  for (const auto& node : arr->array_val) {
    if (!node.IsObject()) {
      continue;
    }
    PanelItemData item;
    item.type = node.GetString("t");
    if (const MdJsonValue* id_val = node.Find("id");
        id_val && id_val->IsNumber()) {
      item.id = id_val->AsInt(-1);
    }
    item.enabled = node.GetBool("enabled", false);
    item.checked = node.GetBool("checked", false);
    item.destructive = node.GetBool("destructive", false);
    item.label = node.GetString("label");
    item.hint = node.GetString("hint");
    item.subtitle = node.GetString("subtitle");
    item.symbol = node.GetString("symbol");
    if (const MdJsonValue* ch = node.Find("children"); ch && ch->IsArray()) {
      item.children = ParsePanelItems(ch);
    }
    out.push_back(std::move(item));
  }
  return out;
}

bool ParseLatencyMs(std::string_view hint,
                    std::string* out_number,
                    bool* out_has_ms,
                    int* out_delay_ms) {
  *out_has_ms = false;
  *out_delay_ms = -1;
  size_t start = 0;
  while (start < hint.size() && hint[start] == ' ') {
    ++start;
  }
  size_t end = hint.size();
  while (end > start && hint[end - 1] == ' ') {
    --end;
  }
  std::string_view trimmed = hint.substr(start, end - start);
  if (trimmed.empty() || trimmed == "-") {
    *out_number = "-";
    return false;
  }
  constexpr std::string_view kMsSuffix = " ms";
  if (trimmed.size() > kMsSuffix.size() &&
      trimmed.substr(trimmed.size() - kMsSuffix.size()) == kMsSuffix) {
    std::string_view num_part =
        trimmed.substr(0, trimmed.size() - kMsSuffix.size());
    int val = 0;
    bool all_digits = !num_part.empty();
    for (char ch : num_part) {
      if (ch < '0' || ch > '9') {
        all_digits = false;
        break;
      }
      val = val * 10 + (ch - '0');
    }
    if (all_digits) {
      *out_number = std::string(num_part);
      *out_has_ms = true;
      *out_delay_ms = val;
      return true;
    }
  }
  *out_number = std::string(trimmed);
  return false;
}

bool IsLatencyHintValue(std::string_view hint) {
  if (hint == "-") {
    return true;
  }
  std::string num;
  bool has_ms = false;
  int delay = -1;
  return ParseLatencyMs(hint, &num, &has_ms, &delay) && has_ms;
}

// Detects the connection-info (网络延时) panel structurally without hardcoding
// localized Chinese labels: 3 latency value rows + detail value rows + 1
// trailing enabled action item ("复制全部信息").
bool IsConnectionInfoLayout(const std::vector<PanelItemData>& items) {
  if (items.size() < 5) {
    return false;
  }
  for (size_t i = 0; i < 3; ++i) {
    if (items[i].type != "value" || !IsLatencyHintValue(items[i].hint)) {
      return false;
    }
  }
  const auto& last = items.back();
  if (last.type != "item" || !last.enabled || last.id < 0) {
    return false;
  }
  for (size_t i = 3; i + 1 < items.size(); ++i) {
    if (items[i].type != "value") {
      return false;
    }
  }
  return true;
}

void LatencySignalStyle(int delay_ms, int* out_bars, WUI::Color* out_color) {
  if (delay_ms < 0) {
    *out_bars = 0;
    *out_color = kColorTextMuted;
  } else if (delay_ms <= 50) {
    *out_bars = 4;
    *out_color = kSignalStrong;
  } else if (delay_ms <= 120) {
    *out_bars = 3;
    *out_color = kSignalStrong;
  } else if (delay_ms <= 250) {
    *out_bars = 2;
    *out_color = kSignalMid;
  } else {
    *out_bars = 1;
    *out_color = kSignalBad;
  }
}

struct InfoRowBinding {
  std::string label;
  MUXC::TextBlock value_tb{nullptr};
};

struct ConnectionInfoView {
  MUXC::TextBlock title{nullptr};
  MUXC::FontIcon shield{nullptr};
  MUXC::Border transport{nullptr};
  MUXC::TextBlock fingerprint{nullptr};
  MUXC::TextBlock latency[3]{nullptr, nullptr, nullptr};
  MUXC::TextBlock details[6]{nullptr, nullptr, nullptr, nullptr, nullptr, nullptr};
  MUXC::FontIcon security_icons[3]{nullptr, nullptr, nullptr};
  MUXC::TextBlock security_labels[3]{nullptr, nullptr, nullptr};
  MUXC::Border security_badges[3]{nullptr, nullptr, nullptr};
};

struct ActiveRemotePanel {
  HWND owner_hwnd = nullptr;
  int64_t request_id = 0;
  std::string session_id;
  std::string close_label;
  std::string token;
  std::string layout;
  bool presented = false;
  bool info_layout = false;

  MUXC::Flyout flyout{nullptr};
  MUXH::DesktopWindowXamlSource overlay{nullptr};
  MUXCP::FlyoutBase::Closed_revoker closed_revoker;
  MUXC::Grid root_grid{nullptr};
  MUXC::TextBlock title_text{nullptr};
  MUXC::Button header_action_btn{nullptr};
  MUXC::TextBlock header_action_text{nullptr};
  int64_t header_action_id = -1;
  MUXC::Border header_signal_bars[4]{nullptr, nullptr, nullptr, nullptr};
  MUXC::StackPanel header_signal_host{nullptr};

  // Connection-info hero latency widgets (updated in-place on 1 Hz ticks).
  MUXC::StackPanel hero_panel{nullptr};
  MUXC::TextBlock hero_value[3]{nullptr, nullptr, nullptr};
  MUXC::TextBlock hero_unit[3]{nullptr, nullptr, nullptr};
  MUXC::TextBlock hero_label[3]{nullptr, nullptr, nullptr};
  std::vector<InfoRowBinding> info_rows;
  MUXC::TextBlock quality_summary{nullptr};
  std::optional<SessionPalette> session_palette;
  ConnectionInfoView connection_info;

  // Scrollable content container.
  MUXC::ScrollViewer body_scroll{nullptr};
  MUXC::StackPanel rows_host{nullptr};
};

std::unordered_map<HWND, std::shared_ptr<ActiveRemotePanel>> g_remote_panels;

void ResolveRemotePanel(HWND owner_hwnd,
                        bool ok,
                        const int64_t* chosen_id,
                        bool hide = true) {
  auto it = g_remote_panels.find(owner_hwnd);
  if (it == g_remote_panels.end() || !it->second) {
    return;
  }
  auto panel = std::move(it->second);
  g_remote_panels.erase(it);

  if (panel->layout == "quality") SetFullscreenQualityOpen(owner_hwnd, false);
  panel->closed_revoker.revoke();
  if (auto overlay = std::exchange(panel->overlay, nullptr)) {
    try {
      overlay.Close();
    } catch (const winrt::hresult_error& error) {
      LogHresult("Close remote panel overlay failed", error.code());
    }
  }
  auto flyout = std::move(panel->flyout);
  if (hide && flyout) {
    try {
      flyout.Hide();
    } catch (const winrt::hresult_error& e) {
      LogHresult("Hide remote panel failed", e.code());
    } catch (...) {
      LogDebug("Hide remote panel failed.");
    }
  }
  EmitRemoteChromePanelResult(owner_hwnd, panel->request_id, ok, chosen_id);
}

void ChoosePanelItem(HWND owner_hwnd, int64_t request_id, int64_t item_id) {
  auto it = g_remote_panels.find(owner_hwnd);
  if (it == g_remote_panels.end() || !it->second ||
      it->second->request_id != request_id) {
    return;
  }
  ResolveRemotePanel(owner_hwnd, /*ok=*/true, &item_id);
}

void AddSessionPanelColumn(const MUXC::Grid& grid,
                           const MUX::FrameworkElement& element) {
  MUXC::ColumnDefinition column;
  column.Width({1.0, MUX::GridUnitType::Star});
  MUXC::Grid::SetColumn(element, static_cast<int>(grid.ColumnDefinitions().Size()));
  grid.ColumnDefinitions().Append(column);
  grid.Children().Append(element);
}

MUXC::Button MakeSessionPanelChoice(const ActiveRemotePanel& panel,
                                    const PanelItemData& item) {
  MUXC::Button button;
  button.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
  button.VerticalAlignment(MUX::VerticalAlignment::Stretch);
  button.IsEnabled(item.enabled && item.id >= 0);
  SetA11yName(button, item.label);
  button.Click([owner = panel.owner_hwnd, request = panel.request_id, id = item.id](
                   auto const&, auto const&) { ChoosePanelItem(owner, request, id); });
  return button;
}

void ApplyQualityMetrics(ActiveRemotePanel& panel, const MdJsonValue& args) {
  auto metrics = args.Find("metrics");
  if (!metrics || !metrics->IsArray()) return;
  for (size_t i = 0; i < std::min<size_t>(3, metrics->array_val.size()); ++i) {
    auto value = metrics->array_val[i].GetString("value");
    if (panel.hero_value[i]) {
      panel.hero_value[i].Text(value.empty() ? L"\u2014" : Utf8ToWide(value));
    }
  }
  if (panel.quality_summary) {
    const auto summary = args.GetString("summary");
    panel.quality_summary.Text(Utf8ToWide(summary));
    panel.quality_summary.Visibility(summary.empty() ? MUX::Visibility::Collapsed
                                                     : MUX::Visibility::Visible);
  }
}

MUXC::Grid BuildQualityPanel(ActiveRemotePanel& panel, const MdJsonValue& args) {
  const auto& palette = *panel.session_palette;
  constexpr SessionPaint ink{kSessionPanelText, session_night::text};
  constexpr SessionPaint secondary{kSessionPanelMuted, session_night::secondary};
  constexpr SessionPaint muted{{255, 0x8A, 0x93, 0x8D}, session_night::muted};
  constexpr SessionPaint surface{kSessionPanelSurface, session_night::page};
  constexpr SessionPaint green{kSessionPanelGreen, session_night::accent};
  constexpr SessionPaint hover{kPanelRowHover, session_night::raised};
  constexpr SessionPaint pressed{kPanelRowPressed, session_night::outline};

  MUXC::Grid root;
  root.Width(380);
  root.Height(306);
  root.Padding(MUX::Thickness{16, 16, 16, 16});
  const auto place = [&root](const MUX::FrameworkElement& element, double top) {
    element.VerticalAlignment(MUX::VerticalAlignment::Top);
    element.Margin({0, top, 0, 0});
    root.Children().Append(element);
  };
  const auto text = [&](std::string_view label, double size,
                        WUIT::FontWeight weight, SessionPaint paint) {
    auto result = MakePanelText(label, size, weight, paint.light);
    result.Foreground(palette(paint));
    result.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
    return result;
  };

  const auto groups = ParsePanelItems(args.Find("items"));
  for (size_t i = 0; i < std::min<size_t>(2, groups.size()); ++i) {
    const auto& group = groups[i];
    const bool tiers = i == 0;
    place(text(group.label, 14, kWeightBold, ink), tiers ? 0 : 114);
    MUXC::Grid segments;
    MUXC::Border track;
    track.Padding(MUX::Thickness{3, 3, 3, 3});
    track.CornerRadius(UniformRadius(10));
    track.Background(palette(surface));
    track.Height(tiers ? 47 : 38);
    track.Child(segments);
    for (const auto& item : group.children) {
      auto button = MakeSessionPanelChoice(panel, item);
      button.MinWidth(0);
      button.MinHeight(0);
      button.Padding(MUX::Thickness{1, 0, 1, 0});
      button.CornerRadius(UniformRadius(8));
      const bool selected = item.checked;
      const auto bg = selected ? green : SessionPaint{kColorTransparent};
      const auto fg = selected ? SessionPaint{kColorWhite} : item.enabled ? secondary : muted;
      StyleSessionButton(button, palette, bg, selected ? bg : hover,
                         selected ? bg : pressed, fg, fg, fg);
      if (selected && !item.enabled) {
        button.Resources().Insert(winrt::box_value(L"ButtonBackgroundDisabled"),
                                  palette(bg));
      }
      auto label = text(item.label, 14, selected ? kWeightBold : kWeightNormal, fg);
      label.TextAlignment(MUX::TextAlignment::Center);
      if (tiers && !item.subtitle.empty()) {
        MUXC::StackPanel labels;
        labels.Children().Append(label);
        constexpr SessionPaint selected_subtitle{WUI::Color{0xCC, 255, 255, 255}};
        auto subtitle = text(item.subtitle, 10.5, kWeightNormal,
                             selected ? selected_subtitle : muted);
        subtitle.TextAlignment(MUX::TextAlignment::Center);
        labels.Children().Append(subtitle);
        button.Content(labels);
        MUXA::AutomationProperties::SetName(
            button, Utf8ToWide(item.label + ", " + item.subtitle));
      } else {
        button.Content(label);
      }
      MUXC::Border cell;
      cell.Background(Brush(kColorTransparent));
      cell.Child(button);
      SetTooltipIfNonEmpty(cell, item.hint.empty() ? item.label : item.hint);
      if (!item.hint.empty()) MUXA::AutomationProperties::SetHelpText(
          button, Utf8ToWide(item.hint));
      if (item.checked) MUXA::AutomationProperties::SetItemStatus(button, L"\u2713");
      AddSessionPanelColumn(segments, cell);
    }
    place(track, tiers ? 29 : 143);
  }

  auto help = text(args.GetString("qualityHelp"), 12, kWeightNormal, muted);
  SetTooltipIfNonEmpty(help, args.GetString("qualityHelpDetail"));
  place(help, 88);
  auto fps_note = text(args.GetString("fpsNote"), 12, kWeightNormal, muted);
  fps_note.HorizontalAlignment(MUX::HorizontalAlignment::Right);
  place(fps_note, 115);

  if (const auto* metrics = args.Find("metrics"); metrics && metrics->IsArray()) {
    MUXC::Grid cells;
    cells.ColumnSpacing(8);
    for (size_t i = 0; i < std::min<size_t>(3, metrics->array_val.size()); ++i) {
      const auto& entry = metrics->array_val[i];
      MUXC::Border tile;
      tile.Padding(MUX::Thickness{4, 8, 4, 8});
      tile.CornerRadius(UniformRadius(10));
      tile.Height(53);
      tile.Background(palette(surface));
      MUXC::StackPanel labels;
      panel.hero_value[i] = text({}, 17, kWeightBold, ink);
      panel.hero_value[i].TextAlignment(MUX::TextAlignment::Center);
      auto label = text(entry.GetString("label"), 12, kWeightNormal, secondary);
      label.TextAlignment(MUX::TextAlignment::Center);
      labels.Children().Append(panel.hero_value[i]);
      labels.Children().Append(label);
      tile.Child(labels);
      AddSessionPanelColumn(cells, tile);
    }
    place(cells, 193);
  }
  panel.quality_summary = text({}, 12, kWeightNormal, secondary);
  place(panel.quality_summary, 258);
  return root;
}

MUXC::Grid BuildSessionActionsPanel(const ActiveRemotePanel& panel,
                                   const MdJsonValue& args) {
  const auto& palette = *panel.session_palette;
  MUXC::Grid root;
  palette.Bind(root);
  root.Width(panel.layout == "displays" ? 236 : 256);
  root.Padding(MUX::Thickness{8, 8, 8, 8});
  MUXC::StackPanel rows;
  for (const auto& item : ParsePanelItems(args.Find("items"))) {
    auto button = MakeSessionPanelChoice(panel, item);
    button.MinHeight(36);
    button.CornerRadius(UniformRadius(8));
    button.Padding(MUX::Thickness{12, 0, 12, 0});
    button.HorizontalContentAlignment(MUX::HorizontalAlignment::Left);
    const SessionPaint fg = item.enabled
        ? SessionPaint{kSessionPanelText, session_night::text}
        : SessionPaint{kPanelDisabledFg, session_night::muted};
    StyleSessionButton(button, palette, kColorTransparent,
                       {kPanelRowHover, session_night::raised},
                       {kPanelRowPressed, session_night::outline}, fg, fg, fg);
    auto label = MakePanelText(item.label, 14, kWeightNormal, fg.light, true);
    label.Foreground(palette(fg));
    if (item.checked) {
      MUXC::StackPanel content;
      content.Orientation(MUXC::Orientation::Horizontal);
      content.Spacing(8);
      content.Children().Append(label);
      auto check = MakePanelIcon("checkmark", 12, kSessionPanelGreen);
      check.Foreground(palette({kSessionPanelGreen, session_night::accent}));
      content.Children().Append(check);
      button.Content(content);
      MUXA::AutomationProperties::SetItemStatus(button, L"\u2713");
    } else {
      button.Content(label);
    }
    rows.Children().Append(button);
  }
  MUXC::ScrollViewer scroll;
  scroll.MaxHeight(400);
  scroll.VerticalScrollBarVisibility(MUXC::ScrollBarVisibility::Auto);
  scroll.HorizontalScrollMode(MUXC::ScrollMode::Disabled);
  scroll.Content(rows);
  root.Children().Append(scroll);
  return root;
}

void PopulateOptionRows(HWND owner_hwnd,
                        int64_t request_id,
                        MUXC::StackPanel const& host,
                        const std::vector<PanelItemData>& items,
                        int depth) {
  for (const auto& item : items) {
    if (item.type == "sep") {
      MUXC::Border line;
      line.Height(1.0);
      line.Background(Brush(kPanelSep));
      line.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
      line.Margin(MUX::Thickness{4.0, 4.0, 4.0, 4.0});
      host.Children().Append(line);
      continue;
    }

    if (item.type == "header") {
      auto hdr = MakePanelText(item.label, 12.0, kWeightSemiBold,
                               kColorTextSecondary, true);
      hdr.Margin(MUX::Thickness{8.0 + depth * 12.0, 6.0, 8.0, 2.0});
      host.Children().Append(hdr);
      continue;
    }

    if (item.type == "value") {
      MUXC::Grid row;
      row.Padding(MUX::Thickness{8.0 + depth * 12.0, 4.0, 8.0, 4.0});
      MUXC::ColumnDefinition c0;
      c0.Width(MUX::GridLengthHelper::Auto());
      MUXC::ColumnDefinition c1;
      c1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
      row.ColumnDefinitions().Append(c0);
      row.ColumnDefinitions().Append(c1);

      auto lbl = MakePanelText(item.label, 12.0, kWeightNormal,
                               kPanelLabelMuted, false);
      lbl.MinWidth(84.0);
      lbl.Margin(MUX::Thickness{0, 0, 10, 0});
      lbl.VerticalAlignment(MUX::VerticalAlignment::Center);
      MUXC::Grid::SetColumn(lbl, 0);
      row.Children().Append(lbl);

      auto val = MakePanelText(item.hint, 12.0, kWeightNormal, kPanelTitleFg,
                               false);
      val.HorizontalAlignment(MUX::HorizontalAlignment::Right);
      val.TextAlignment(MUX::TextAlignment::Right);
      val.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
      val.VerticalAlignment(MUX::VerticalAlignment::Center);
      SetTooltipIfNonEmpty(val, item.hint);
      MUXC::Grid::SetColumn(val, 1);
      row.Children().Append(val);
      host.Children().Append(row);
      continue;
    }

    if (item.type == "sub") {
      MUXC::StackPanel group;
      group.Spacing(2.0);

      MUXC::Button toggle;
      toggle.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
      toggle.HorizontalContentAlignment(MUX::HorizontalAlignment::Stretch);
      toggle.MinHeight(30.0);
      toggle.Padding(MUX::Thickness{8.0 + depth * 12.0, 5.0, 8.0, 5.0});
      toggle.CornerRadius(UniformRadius(4.0));
      StyleFlatButton(toggle, kColorTransparent, kPanelRowHover,
                      kPanelRowPressed, kPanelTitleFg, kPanelTitleFg,
                      kPanelTitleFg);

      MUXC::Grid hdr_grid;
      MUXC::ColumnDefinition c_ic;
      c_ic.Width(MUX::GridLength{20.0, MUX::GridUnitType::Pixel});
      MUXC::ColumnDefinition c_txt;
      c_txt.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
      MUXC::ColumnDefinition c_chev;
      c_chev.Width(MUX::GridLengthHelper::Auto());
      hdr_grid.ColumnDefinitions().Append(c_ic);
      hdr_grid.ColumnDefinitions().Append(c_txt);
      hdr_grid.ColumnDefinitions().Append(c_chev);

      if (!item.symbol.empty()) {
        auto ic = MakePanelIcon(item.symbol, 14.0, kPanelTitleFg);
        MUXC::Grid::SetColumn(ic, 0);
        hdr_grid.Children().Append(ic);
      }

      auto lbl = MakePanelText(item.label, 13.0, kWeightMedium, kPanelTitleFg,
                               false);
      lbl.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
      lbl.VerticalAlignment(MUX::VerticalAlignment::Center);
      MUXC::Grid::SetColumn(lbl, 1);
      hdr_grid.Children().Append(lbl);

      MUXC::FontIcon chev;
      chev.FontFamily(IconFont());
      chev.Glyph(L"\uE76C");  // ChevronRight (collapsed)
      chev.FontSize(10.0);
      chev.Foreground(Brush(kPanelHintFg));
      chev.VerticalAlignment(MUX::VerticalAlignment::Center);
      MUXC::Grid::SetColumn(chev, 2);
      hdr_grid.Children().Append(chev);

      toggle.Content(hdr_grid);

      MUXC::StackPanel child_box;
      child_box.Spacing(2.0);
      child_box.Visibility(MUX::Visibility::Collapsed);
      PopulateOptionRows(owner_hwnd, request_id, child_box, item.children,
                         depth + 1);

      toggle.Click([child_box, chev](
                       winrt::Windows::Foundation::IInspectable const&,
                       MUX::RoutedEventArgs const&) {
        try {
          bool open = (child_box.Visibility() == MUX::Visibility::Visible);
          child_box.Visibility(open ? MUX::Visibility::Collapsed
                                    : MUX::Visibility::Visible);
          chev.Glyph(open ? L"\uE76C" : L"\uE70D");
        } catch (...) {
        }
      });

      group.Children().Append(toggle);
      group.Children().Append(child_box);
      host.Children().Append(group);
      continue;
    }

    // Standard action item ("item" or default).
    bool clickable = item.enabled && item.id >= 0;
    WUI::Color fg = item.destructive
                        ? kPanelDestructiveFg
                        : (clickable || item.checked ? kPanelTitleFg
                                                     : kPanelDisabledFg);

    MUXC::Grid inner;
    MUXC::ColumnDefinition c_lead;
    c_lead.Width(MUX::GridLength{22.0, MUX::GridUnitType::Pixel});
    MUXC::ColumnDefinition c_body;
    c_body.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
    MUXC::ColumnDefinition c_hint;
    c_hint.Width(MUX::GridLengthHelper::Auto());
    inner.ColumnDefinitions().Append(c_lead);
    inner.ColumnDefinitions().Append(c_body);
    inner.ColumnDefinitions().Append(c_hint);

    if (item.checked) {
      MUXC::FontIcon chk;
      chk.FontFamily(IconFont());
      chk.Glyph(L"\uE73E");  // CheckMark
      chk.FontSize(12.0);
      chk.Foreground(Brush(kColorAccent));
      chk.HorizontalAlignment(MUX::HorizontalAlignment::Left);
      chk.VerticalAlignment(MUX::VerticalAlignment::Center);
      MUXC::Grid::SetColumn(chk, 0);
      inner.Children().Append(chk);
    } else if (!item.symbol.empty()) {
      auto ic = MakePanelIcon(item.symbol, 14.0, fg);
      ic.HorizontalAlignment(MUX::HorizontalAlignment::Left);
      MUXC::Grid::SetColumn(ic, 0);
      inner.Children().Append(ic);
    }

    MUXC::StackPanel text_col;
    text_col.Spacing(2.0);
    text_col.VerticalAlignment(MUX::VerticalAlignment::Center);
    auto lbl = MakePanelText(
        item.label, 13.0, item.checked ? kWeightSemiBold : kWeightNormal, fg,
        !item.subtitle.empty());
    if (item.subtitle.empty()) {
      lbl.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
    }
    text_col.Children().Append(lbl);
    if (!item.subtitle.empty()) {
      auto sub = MakePanelText(item.subtitle, 11.5, kWeightNormal,
                               clickable ? kColorTextSecondary
                                         : kPanelDisabledFg,
                               true);
      text_col.Children().Append(sub);
    }
    MUXC::Grid::SetColumn(text_col, 1);
    inner.Children().Append(text_col);

    if (!item.hint.empty()) {
      auto hint_tb = MakePanelText(
          item.hint, 12.0, kWeightNormal,
          clickable ? kPanelHintFg : kPanelDisabledFg, false);
      hint_tb.Margin(MUX::Thickness{10, 0, 0, 0});
      hint_tb.VerticalAlignment(MUX::VerticalAlignment::Center);
      MUXC::Grid::SetColumn(hint_tb, 2);
      inner.Children().Append(hint_tb);
    }

    if (clickable) {
      MUXC::Button btn;
      btn.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
      btn.HorizontalContentAlignment(MUX::HorizontalAlignment::Stretch);
      btn.MinHeight(item.subtitle.empty() ? 30.0 : 44.0);
      btn.Padding(MUX::Thickness{8.0 + depth * 12.0, 5.0, 8.0, 5.0});
      btn.CornerRadius(UniformRadius(4.0));
      StyleFlatButton(btn, kColorTransparent, kPanelRowHover, kPanelRowPressed,
                      fg, fg, fg);
      SetA11yName(btn, item.label);
      btn.Content(inner);
      int64_t item_id = item.id;
      btn.Click([owner_hwnd, request_id, item_id](
                    winrt::Windows::Foundation::IInspectable const&,
                    MUX::RoutedEventArgs const&) {
        ChoosePanelItem(owner_hwnd, request_id, item_id);
      });
      host.Children().Append(btn);
    } else {
      MUXC::Border row_box;
      row_box.MinHeight(item.subtitle.empty() ? 30.0 : 44.0);
      row_box.Padding(MUX::Thickness{8.0 + depth * 12.0, 5.0, 8.0, 5.0});
      row_box.Child(inner);
      host.Children().Append(row_box);
    }
  }
}

void ApplyConnectionInfoSnapshot(ActiveRemotePanel& panel,
                                 const std::vector<PanelItemData>& items) {
  // Update hero 3-column latency metrics (当前 / 平均 / 最高) and header signal bars.
  int current_delay = -1;
  for (int i = 0; i < 3; ++i) {
    std::string num;
    bool has_ms = false;
    int delay_val = -1;
    ParseLatencyMs(items[static_cast<size_t>(i)].hint, &num, &has_ms,
                   &delay_val);
    if (i == 0) {
      current_delay = delay_val;
    }
    if (panel.hero_value[i]) {
      panel.hero_value[i].Text(Utf8ToWide(num));
      if (i == 0) {
        int bars = 0;
        WUI::Color sig_color = kPanelTitleFg;
        if (delay_val >= 0) {
          LatencySignalStyle(delay_val, &bars, &sig_color);
        }
        panel.hero_value[i].Foreground(Brush(sig_color));
      }
    }
    if (panel.hero_unit[i]) {
      panel.hero_unit[i].Visibility(has_ms ? MUX::Visibility::Visible
                                           : MUX::Visibility::Collapsed);
    }
    if (panel.hero_label[i]) {
      panel.hero_label[i].Text(Utf8ToWide(items[static_cast<size_t>(i)].label));
    }
  }

  int active_bars = 0;
  WUI::Color bar_color = kColorTextMuted;
  LatencySignalStyle(current_delay, &active_bars, &bar_color);
  for (int i = 0; i < 4; ++i) {
    if (panel.header_signal_bars[i]) {
      panel.header_signal_bars[i].Background(
          Brush(i < active_bars ? bar_color : kSignalInactiveBar));
    }
  }

  // Update inline header action button ("复制全部信息").
  const auto& copy_item = items.back();
  panel.header_action_id = copy_item.id;
  if (panel.header_action_text) {
    panel.header_action_text.Text(Utf8ToWide(copy_item.label));
  }
  if (panel.header_action_btn) {
    panel.header_action_btn.Visibility(MUX::Visibility::Visible);
    panel.header_action_btn.IsEnabled(copy_item.enabled);
    SetA11yName(panel.header_action_btn, copy_item.label);
  }

  // Detail key-value rows: update TextBlocks in-place when labels match so
  // 1 Hz updates preserve scroll position with zero layout jitter.
  size_t detail_count = items.size() - 4;
  bool can_update_in_place = (panel.info_rows.size() == detail_count);
  if (can_update_in_place) {
    for (size_t i = 0; i < detail_count; ++i) {
      if (panel.info_rows[i].label != items[3 + i].label ||
          !panel.info_rows[i].value_tb) {
        can_update_in_place = false;
        break;
      }
    }
  }

  if (can_update_in_place) {
    for (size_t i = 0; i < detail_count; ++i) {
      const std::string& val = items[3 + i].hint;
      const auto text = Utf8ToWide(val);
      auto& value = panel.info_rows[i].value_tb;
      if (std::wstring_view(value.Text()) != text) {
        value.Text(text);
        SetTooltipIfNonEmpty(value, val);
      }
    }
    return;
  }

  panel.info_rows.clear();
  panel.rows_host.Children().Clear();
  panel.info_rows.reserve(detail_count);

  for (size_t i = 0; i < detail_count; ++i) {
    const auto& row_item = items[3 + i];
    MUXC::Grid row;
    row.Padding(MUX::Thickness{0, 3.5, 0, 3.5});
    MUXC::ColumnDefinition c0;
    c0.Width(MUX::GridLength{88.0, MUX::GridUnitType::Pixel});
    MUXC::ColumnDefinition c1;
    c1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
    row.ColumnDefinitions().Append(c0);
    row.ColumnDefinitions().Append(c1);

    auto lbl = MakePanelText(row_item.label, 12.0, kWeightNormal,
                             kPanelLabelMuted, false);
    lbl.Margin(MUX::Thickness{0, 0, 8, 0});
    lbl.VerticalAlignment(MUX::VerticalAlignment::Center);
    MUXC::Grid::SetColumn(lbl, 0);
    row.Children().Append(lbl);

    auto val = MakePanelText(row_item.hint, 12.0, kWeightNormal, kPanelTitleFg,
                             false);
    val.HorizontalAlignment(MUX::HorizontalAlignment::Right);
    val.TextAlignment(MUX::TextAlignment::Right);
    val.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
    val.VerticalAlignment(MUX::VerticalAlignment::Center);
    SetTooltipIfNonEmpty(val, row_item.hint);
    MUXC::Grid::SetColumn(val, 1);
    row.Children().Append(val);

    panel.rows_host.Children().Append(row);
    panel.info_rows.push_back(InfoRowBinding{row_item.label, val});
  }
}

MUXC::Grid PanelPair(const MUX::FrameworkElement& left,
                    const MUX::FrameworkElement& right) {
  MUXC::Grid row;
  row.ColumnSpacing(8);
  AddSessionPanelColumn(row, left);
  MUXC::ColumnDefinition auto_width;
  auto_width.Width(MUX::GridLengthHelper::Auto());
  row.ColumnDefinitions().Append(auto_width);
  MUXC::Grid::SetColumn(right, 1);
  row.Children().Append(right);
  return row;
}

MUXC::Grid PanelCard(double width, double height) {
  MUXC::Grid card;
  card.RequestedTheme(MUX::ElementTheme::Light);
  card.Width(width);
  card.Height(height);
  card.Padding({16, 16, 16, 16});
  return card;
}

MUXC::TextBlock PanelLabel(std::string_view value, double size,
                           WUI::Color color = kControlledInk,
                           WUIT::FontWeight weight = kWeightNormal) {
  auto text = MakeControlledText(value, size, weight, color);
  text.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  text.VerticalAlignment(MUX::VerticalAlignment::Center);
  return text;
}

void PutPanelRow(const MUXC::StackPanel& parent,
                 const MUX::FrameworkElement& child, double height) {
  child.Height(height);
  parent.Children().Append(child);
}

constexpr double kSegmentFontSize = 12;
constexpr double kSegmentButtonPadding = 1;

MUXC::Button PanelButton(const ActiveRemotePanel& panel, const PanelItemData& item,
                         double radius, double caption_width = 0,
                         double caption_height = 0, double longest_word = 0) {
  const bool segmented = caption_height > 0;
  auto button = MakeSessionPanelChoice(panel, item);
  button.MinWidth(0);
  button.MinHeight(segmented ? 24 : 0);
  if (!segmented) {
    button.Height(24);
    button.VerticalAlignment(MUX::VerticalAlignment::Center);
  }
  const double padding = segmented ? kSegmentButtonPadding : 10;
  button.Padding({padding, 0, padding, 0});
  button.CornerRadius(UniformRadius(radius));
  button.FontFamily(UiFont());
  button.FontSize(kSegmentFontSize);
  button.FontWeight(kWeightSemiBold);
  const auto& caption = item.hint.empty() ? item.label : item.hint;
  if (segmented) {
    MUXC::TextBlock label;
    label.Text(Utf8ToWide(caption));
    label.TextAlignment(MUX::TextAlignment::Center);
    label.TextWrapping(MUX::TextWrapping::Wrap);
    label.LineStackingStrategy(MUX::LineStackingStrategy::BlockLineHeight);
    label.LineHeight(kSegmentFontSize);
    // Allow longer words to stay together before fitting the text to the segment.
    label.MaxWidth(std::max(caption_width, longest_word));
    MUXC::Viewbox fit;
    fit.MaxWidth(caption_width);
    fit.MaxHeight(caption_height);
    fit.StretchDirection(MUXC::StretchDirection::DownOnly);
    fit.Child(label);
    button.Content(fit);
    SetTooltipIfNonEmpty(button, caption);
  } else {
    button.Content(winrt::box_value(Utf8ToWide(caption)));
  }
  StyleControlledButton(button, item.checked ? ControlledButtonKind::Accent
                                              : ControlledButtonKind::Neutral);
  if (segmented && !item.checked) {
    StyleFlatButton(button, kControlledRule, kPanelRowHover, kPanelRowPressed,
                    kControlledMuted, kControlledInk, kControlledInk);
  }
  if (item.checked) {
    MUXA::AutomationProperties::SetItemStatus(button, L"\u2713");
    auto resources = button.Resources();
    resources.Insert(winrt::box_value(L"ButtonBackgroundDisabled"), Brush(kStatusGreen));
    resources.Insert(winrt::box_value(L"ButtonForegroundDisabled"), Brush(kColorWhite));
  }
  return button;
}

double LongestSegmentWord(const MUXC::TextBlock& measure, std::string_view caption) {
  constexpr float unlimited = std::numeric_limits<float>::infinity();
  double width = 0;
  for (;;) {
    const auto space = caption.find(' ');
    measure.Text(Utf8ToWide(caption.substr(0, space)));
    measure.Measure({unlimited, unlimited});
    const double word_width = measure.DesiredSize().Width;
    width = std::max(width, std::ceil(word_width));
    if (space == std::string_view::npos) return width;
    caption.remove_prefix(space + 1);
  }
}

MUX::FrameworkElement ControlAccessory(const ActiveRemotePanel& panel,
                                        const PanelItemData& item,
                                        bool display_group) {
  if (item.type == "toggle") {
    MUXC::ToggleSwitch sw;
    sw.Header(nullptr);
    sw.OnContent(nullptr);
    sw.OffContent(nullptr);
    sw.MinWidth(0);
    sw.Width(40);
    sw.IsEnabled(item.enabled && item.id >= 0);
    sw.IsOn(item.checked);
    sw.VerticalAlignment(MUX::VerticalAlignment::Center);
    auto resources = sw.Resources();
    for (auto key : {L"ToggleSwitchFillOn", L"ToggleSwitchFillOnPointerOver",
                     L"ToggleSwitchFillOnPressed"}) {
      resources.Insert(winrt::box_value(key), Brush(kStatusGreen));
    }
    for (auto key : {L"ToggleSwitchStrokeOff", L"ToggleSwitchStrokeOffPointerOver",
                     L"ToggleSwitchStrokeOffPressed", L"ToggleSwitchFillOff",
                     L"ToggleSwitchFillOffPointerOver", L"ToggleSwitchFillOffPressed"}) {
      resources.Insert(winrt::box_value(key), Brush(WUI::Color{255, 0xc3, 0xc9, 0xc1}));
    }
    resources.Insert(winrt::box_value(L"ToggleSwitchKnobFillOff"), Brush(kColorWhite));
    SetA11yName(sw, item.label);
    sw.Toggled([owner = panel.owner_hwnd, request = panel.request_id,
                id = item.id, checked = item.checked](auto const& sender, auto const&) {
      if (sender.template as<MUXC::ToggleSwitch>().IsOn() != checked) {
        ChoosePanelItem(owner, request, id);
      }
    });
    return sw;
  }
  if (item.type == "segments") {
    if (item.children.empty()) {
      PanelItemData unavailable;
      unavailable.label = item.label;
      unavailable.hint = "\u2014";
      return PanelButton(panel, unavailable, 8);
    }
    MUXC::Grid segments;
    constexpr double inset = 2;
    const double width = display_group ? 150 : 170;
    const double height = display_group ? 30 : 28;
    const double count = static_cast<double>(item.children.size());
    const double caption_room = width - 2 * inset - count * 2 * kSegmentButtonPadding;
    const double equal_width = caption_room / count;
    const auto measure = MakeControlledText("", kSegmentFontSize, kWeightSemiBold,
                                            kControlledInk);
    std::vector<double> word_widths;
    double total = 0;
    double widest = 0;
    for (const auto& child : item.children) {
      const double word_width = LongestSegmentWord(
          measure, child.hint.empty() ? child.label : child.hint);
      word_widths.push_back(word_width);
      total += word_width;
      widest = std::max(widest, word_width);
    }
    const double shrink = total > caption_room ? caption_room / total : 1;
    const double extra = (caption_room - total * shrink) / count;
    for (size_t i = 0; i < item.children.size(); ++i) {
      const double caption_width = widest <= equal_width
          ? equal_width : word_widths[i] * shrink + extra;
      auto button = PanelButton(panel, item.children[i], 6, caption_width,
                                height - 2 * inset, word_widths[i]);
      AddSessionPanelColumn(segments, button);
      segments.ColumnDefinitions().GetAt(static_cast<uint32_t>(i)).Width(
          {caption_width + 2 * kSegmentButtonPadding, MUX::GridUnitType::Star});
    }
    auto box = MakeStatusBox(segments, kControlledRule, {inset, inset, inset, inset});
    box.Width(width);
    box.Height(height);
    box.CornerRadius(UniformRadius(8));
    box.VerticalAlignment(MUX::VerticalAlignment::Center);
    return box;
  }
  return PanelButton(panel, item, 12);
}

MUXC::Grid BuildControlCenter(ActiveRemotePanel& panel, const MdJsonValue& args) {
  auto card = PanelCard(600, 607.84);
  MUXC::StackPanel body;
  body.Spacing(12);
  card.Children().Append(body);
  auto subtitle = PanelLabel(args.GetString("subtitle"), 12, kControlledMuted);
  subtitle.MaxWidth(320);
  MUXC::StackPanel heading_tail;
  heading_tail.Orientation(MUXC::Orientation::Horizontal);
  heading_tail.Spacing(6);
  heading_tail.Children().Append(subtitle);
  const auto overflow = ParsePanelItems(args.Find("overflow"));
  if (!overflow.empty()) {
    auto button = PanelButton(panel, overflow.front(), 6);
    button.Width(24);
    button.Height(18);
    button.Padding({});
    button.Content(MakePanelIcon("ellipsis", 14, kControlledInk));
    SetTooltipIfNonEmpty(button, overflow.front().label);
    heading_tail.Children().Append(button);
  }
  PutPanelRow(body, PanelPair(PanelLabel(args.GetString("title"), 15,
                                       kControlledInk, kWeightSemiBold),
                              heading_tail), 18);

  MUXC::Grid columns;
  columns.ColumnSpacing(12);
  body.Children().Append(columns);
  const auto* groups = args.Find("groups");
  if (!groups || !groups->IsArray()) return card;
  constexpr double group_heights[] = {170, 122.96, 141, 201.92, 204, 115.92};
  // The mouse row needs space for both a wrapped heading and a two-line note.
  constexpr double row_heights[][4] = {
      {46, 40, 44}, {38.96, 44}, {38, 63}, {46, 38.96, 38.96, 38},
      {40, 40, 40, 44}, {38.96, 36.96}};
  for (size_t column = 0; column < 2; ++column) {
    MUXC::StackPanel stack;
    stack.Spacing(12);
    AddSessionPanelColumn(columns, stack);
    for (size_t i = column * 3; i < (column + 1) * 3 && i < groups->array_val.size(); ++i) {
      const auto& group = groups->array_val[i];
      MUXC::StackPanel group_body;
      PutPanelRow(group_body, PanelLabel(group.GetString("title"), 12,
                                        kControlledMuted, kWeightSemiBold), 16);
      const auto items = ParsePanelItems(group.Find("items"));
      for (size_t j = 0; j < items.size() && j < 4; ++j) {
        const auto& item = items[j];
        MUXC::StackPanel labels;
        labels.VerticalAlignment(MUX::VerticalAlignment::Center);
        auto label = MakeControlledText(item.label, 13, kWeightNormal,
                                        kControlledInk, true);
        label.MaxLines(2);
        label.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
        SetTooltipIfNonEmpty(label, item.label);
        labels.Children().Append(label);
        if (!item.subtitle.empty()) {
          auto note = MakeControlledText(item.subtitle, 11, kWeightNormal,
                                        kControlledMuted, true);
          note.MaxLines(2);
          note.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
          SetTooltipIfNonEmpty(note, item.subtitle);
          labels.Children().Append(note);
        }
        PutPanelRow(group_body, PanelPair(labels, ControlAccessory(panel, item, i == 0)),
                    row_heights[i][j]);
      }
      PutPanelRow(stack, MakeStatusBox(group_body), group_heights[i]);
    }
  }
  return card;
}

void ApplyInfoBadge(const MUXC::Border& badge, const MdJsonValue& value) {
  const auto tone = value.GetString("tone");
  const auto fill = tone == "good" ? kStatusGreenSoft
                    : tone == "warn" ? kStatusAmberSoft : kControlledRule;
  const auto ink = tone == "good" ? WUI::Color{255, 0x0e, 0x5f, 0x43}
                   : tone == "warn" ? kStatusAmber : kControlledMuted;
  const auto label = value.GetString("value", "\u2014");
  badge.Background(Brush(fill));
  auto text = badge.Child().as<MUXC::TextBlock>();
  text.Text(Utf8ToWide(label));
  text.Foreground(Brush(ink));
  SetTooltipIfNonEmpty(badge, label);
}

void ApplyDesignedConnectionInfo(ConnectionInfoView& view, const MdJsonValue& args) {
  view.title.Text(Utf8ToWide(args.GetString("title")));
  view.shield.Foreground(Brush(args.GetString("tone") == "good" ? kStatusGreen
                                : args.GetString("tone") == "warn" ? kStatusAmber
                                                                 : kControlledMuted));
  if (auto transport = args.Find("transport")) ApplyInfoBadge(view.transport, *transport);
  const auto fingerprint = args.GetString("fingerprint");
  view.fingerprint.Text(Utf8ToWide(fingerprint));
  SetTooltipIfNonEmpty(view.fingerprint, fingerprint);
  const auto update_values = [&](const char* key, auto& texts) {
    if (const auto* list = args.Find(key); list && list->IsArray()) {
      for (size_t i = 0; i < std::min(std::size(texts), list->array_val.size()); ++i) {
        const auto value = list->array_val[i].GetString("value", "\u2014");
        texts[i].Text(Utf8ToWide(value));
        SetTooltipIfNonEmpty(texts[i], value);
      }
    }
  };
  update_values("latency", view.latency);
  update_values("details", view.details);
  if (const auto* security = args.Find("security"); security && security->IsArray()) {
    for (size_t i = 0; i < std::min<size_t>(3, security->array_val.size()); ++i) {
      const auto& item = security->array_val[i];
      const auto tone = item.GetString("tone");
      view.security_labels[i].Text(Utf8ToWide(item.GetString("label")));
      view.security_icons[i].Glyph(tone == "good" ? L"\uE73E"
                               : tone == "warn" ? L"\uE7BA" : L"\uE738");
      view.security_icons[i].Foreground(Brush(tone == "good" ? kStatusGreen
          : tone == "warn" ? kStatusAmber : kControlledMuted));
      ApplyInfoBadge(view.security_badges[i], item);
    }
  }
}

MUXC::Border InfoBadge(double max_width) {
  auto badge = MakeStatusBox(PanelLabel("", 12, kControlledMuted, kWeightSemiBold),
                             kControlledRule, {8, 0, 8, 0});
  badge.CornerRadius(UniformRadius(6));
  badge.Height(20);
  badge.MaxWidth(max_width);
  badge.VerticalAlignment(MUX::VerticalAlignment::Center);
  return badge;
}

MUXC::Grid BuildDesignedConnectionInfo(ActiveRemotePanel& panel, const MdJsonValue& args) {
  auto card = PanelCard(380, 490);
  auto& view = panel.connection_info;
  MUXC::StackPanel body;
  body.Spacing(12);
  card.Children().Append(body);
  const auto with_icon = [](const MUXC::FontIcon& icon, const MUXC::TextBlock& label) {
    MUXC::Grid group;
    group.ColumnSpacing(8);
    MUXC::ColumnDefinition icon_width;
    icon_width.Width({16, MUX::GridUnitType::Pixel});
    group.ColumnDefinitions().Append(icon_width);
    group.Children().Append(icon);
    AddSessionPanelColumn(group, label);
    return group;
  };
  view.shield = MakePanelIcon("shield", 15, kControlledMuted);
  view.title = PanelLabel("", 15, kControlledInk, kWeightBold);
  view.transport = InfoBadge(120);
  PutPanelRow(body, PanelPair(with_icon(view.shield, view.title), view.transport), 20);

  const auto label_at = [&](const char* key, size_t index) {
    const auto* rows = args.Find(key);
    return rows && rows->IsArray() && index < rows->array_val.size()
        ? rows->array_val[index].GetString("label") : std::string();
  };
  MUXC::Grid latency;
  latency.ColumnSpacing(6);
  for (size_t i = 0; i < 3; ++i) {
    MUXC::StackPanel tile;
    tile.Spacing(2);
    tile.VerticalAlignment(MUX::VerticalAlignment::Center);
    view.latency[i] = PanelLabel("", 16, kControlledInk, kWeightBold);
    view.latency[i].TextAlignment(MUX::TextAlignment::Center);
    auto caption = PanelLabel(label_at("latency", i), 11, kControlledMuted);
    caption.TextAlignment(MUX::TextAlignment::Center);
    tile.Children().Append(view.latency[i]);
    tile.Children().Append(caption);
    auto box = MakeStatusBox(tile, kStatusSurface, {});
    box.CornerRadius(UniformRadius(10));
    AddSessionPanelColumn(latency, box);
  }
  PutPanelRow(body, latency, 55);

  MUXC::StackPanel details;
  for (size_t i = 0; i < 6; ++i) {
    auto label = PanelLabel(label_at("details", i), 12, kControlledMuted);
    label.MaxWidth(122);
    view.details[i] = PanelLabel("", 12);
    view.details[i].TextAlignment(MUX::TextAlignment::Right);
    MUXC::Grid row;
    row.ColumnSpacing(8);
    MUXC::ColumnDefinition label_width;
    label_width.Width(MUX::GridLengthHelper::Auto());
    row.ColumnDefinitions().Append(label_width);
    row.Children().Append(label);
    AddSessionPanelColumn(row, view.details[i]);
    MUXC::Border line;
    if (i != 5) {
      line.BorderBrush(Brush(kStatusSurface));
      line.BorderThickness({0, 0, 0, 1});
    }
    line.Child(row);
    PutPanelRow(details, line, i == 0 ? 28 : i == 1 ? 31 : 29);
  }
  body.Children().Append(details);

  MUXC::StackPanel security;
  PutPanelRow(security, PanelLabel(args.GetString("securityTitle"), 12,
                                    kControlledMuted, kWeightSemiBold), 16);
  for (size_t i = 0; i < 3; ++i) {
    view.security_icons[i] = MakePanelIcon("checkmark", 13, kStatusGreen);
    view.security_labels[i] = PanelLabel("", 13);
    view.security_badges[i] = InfoBadge(136);
    PutPanelRow(security, PanelPair(with_icon(view.security_icons[i], view.security_labels[i]),
                                    view.security_badges[i]), 34);
  }
  auto box = MakeStatusBox(security, kStatusSurface, {12, 10, 12, 8});
  box.CornerRadius(UniformRadius(10));
  PutPanelRow(body, box, 136);

  view.fingerprint = PanelLabel("", 11, kControlledMuted);
  PanelItemData copy;
  copy.id = 0;
  copy.label = args.GetString("copy");
  copy.enabled = true;
  PutPanelRow(body, PanelPair(view.fingerprint, PanelButton(panel, copy, 12)), 24);
  return card;
}

void ApplyPanelState(ActiveRemotePanel& panel, const MdJsonValue& args) {
  if (panel.layout == "controlCenter") return;
  if (panel.layout == "connectionInfo") {
    ApplyDesignedConnectionInfo(panel.connection_info, args);
    return;
  }
  if (panel.layout == "quality") {
    ApplyQualityMetrics(panel, args);
    return;
  }
  if (panel.layout == "keys" || panel.layout == "displays") return;
  std::string title = args.GetString("title");
  if (panel.title_text) {
    panel.title_text.Text(Utf8ToWide(title));
  }

  auto items = ParsePanelItems(args.Find("items"));
  bool is_info = IsConnectionInfoLayout(items);
  panel.info_layout = is_info;

  if (panel.header_signal_host) {
    panel.header_signal_host.Visibility(is_info ? MUX::Visibility::Visible
                                                : MUX::Visibility::Collapsed);
  }
  if (panel.hero_panel) {
    panel.hero_panel.Visibility(is_info ? MUX::Visibility::Visible
                                        : MUX::Visibility::Collapsed);
  }

  if (is_info) {
    ApplyConnectionInfoSnapshot(panel, items);
    return;
  }

  if (panel.header_action_btn) {
    panel.header_action_btn.Visibility(MUX::Visibility::Collapsed);
  }
  panel.info_rows.clear();
  if (panel.rows_host) {
    panel.rows_host.Children().Clear();
    PopulateOptionRows(panel.owner_hwnd, panel.request_id, panel.rows_host,
                       items, /*depth=*/0);
  }
}

MUXC::Grid BuildRemotePanelContent(ActiveRemotePanel& panel,
                                   const MdJsonValue& args) {
  if (panel.layout == "controlCenter") return BuildControlCenter(panel, args);
  if (panel.layout == "connectionInfo") return BuildDesignedConnectionInfo(panel, args);
  if (panel.layout == "quality") return BuildQualityPanel(panel, args);
  if (panel.layout == "keys" || panel.layout == "displays") {
    return BuildSessionActionsPanel(panel, args);
  }
  auto items = ParsePanelItems(args.Find("items"));
  bool is_info = IsConnectionInfoLayout(items);

  MUXC::Grid root;
  root.RequestedTheme(MUX::ElementTheme::Light);
  root.Width(is_info ? 336.0 : 316.0);
  root.MaxHeight(476.0);
  root.Padding(is_info ? MUX::Thickness{16, 12, 16, 12}
                       : MUX::Thickness{12, 10, 12, 10});

  MUXC::RowDefinition r_hdr;
  r_hdr.Height(MUX::GridLengthHelper::Auto());
  MUXC::RowDefinition r_hero;
  r_hero.Height(MUX::GridLengthHelper::Auto());
  MUXC::RowDefinition r_div;
  r_div.Height(MUX::GridLengthHelper::Auto());
  MUXC::RowDefinition r_body;
  r_body.Height(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  root.RowDefinitions().Append(r_hdr);
  root.RowDefinitions().Append(r_hero);
  root.RowDefinitions().Append(r_div);
  root.RowDefinitions().Append(r_body);

  // Row 0: header (optional mini signal bars + title + optional link action + close).
  MUXC::Grid hdr;
  hdr.MinHeight(26.0);
  MUXC::ColumnDefinition hc0;
  hc0.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  MUXC::ColumnDefinition hc1;
  hc1.Width(MUX::GridLengthHelper::Auto());
  MUXC::ColumnDefinition hc2;
  hc2.Width(MUX::GridLengthHelper::Auto());
  hdr.ColumnDefinitions().Append(hc0);
  hdr.ColumnDefinitions().Append(hc1);
  hdr.ColumnDefinitions().Append(hc2);

  MUXC::StackPanel title_group;
  title_group.Orientation(MUXC::Orientation::Horizontal);
  title_group.VerticalAlignment(MUX::VerticalAlignment::Center);
  title_group.Spacing(6.0);

  MUXC::StackPanel sig_bars;
  sig_bars.Orientation(MUXC::Orientation::Horizontal);
  sig_bars.VerticalAlignment(MUX::VerticalAlignment::Center);
  sig_bars.Height(14.0);
  sig_bars.Spacing(1.5);
  sig_bars.Visibility(is_info ? MUX::Visibility::Visible
                              : MUX::Visibility::Collapsed);
  for (int i = 0; i < 4; ++i) {
    MUXC::Border b;
    b.Width(2.5);
    b.Height(4.0 + i * 3.0);
    b.CornerRadius(UniformRadius(1.0));
    b.VerticalAlignment(MUX::VerticalAlignment::Bottom);
    b.Background(Brush(kSignalInactiveBar));
    sig_bars.Children().Append(b);
    panel.header_signal_bars[i] = b;
  }
  panel.header_signal_host = sig_bars;
  title_group.Children().Append(sig_bars);

  auto title_tb = MakePanelText(args.GetString("title"), 14.0, kWeightSemiBold,
                                kPanelTitleFg, false);
  title_tb.VerticalAlignment(MUX::VerticalAlignment::Center);
  title_tb.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  panel.title_text = title_tb;
  title_group.Children().Append(title_tb);
  MUXC::Grid::SetColumn(title_group, 0);
  hdr.Children().Append(title_group);

  // Inline UU link button for "复制全部信息" (GameViewer.exe @0x4106f20).
  MUXC::Button action_btn;
  action_btn.Padding(MUX::Thickness{6, 2, 6, 2});
  action_btn.Margin(MUX::Thickness{4, 0, 4, 0});
  action_btn.CornerRadius(UniformRadius(4.0));
  action_btn.VerticalAlignment(MUX::VerticalAlignment::Center);
  action_btn.Visibility(MUX::Visibility::Collapsed);
  StyleFlatButton(action_btn, kColorTransparent, kPanelRowHover,
                  kPanelRowPressed, kLinkNormal, kLinkHover, kLinkPressed);
  auto action_tb = MakePanelText("", 12.0, kWeightNormal, kLinkNormal, false);
  action_btn.Content(action_tb);
  HWND owner = panel.owner_hwnd;
  int64_t req_id = panel.request_id;
  action_btn.Click([owner, req_id](
                       winrt::Windows::Foundation::IInspectable const&,
                       MUX::RoutedEventArgs const&) {
    auto it = g_remote_panels.find(owner);
    if (it != g_remote_panels.end() && it->second &&
        it->second->request_id == req_id &&
        it->second->header_action_id >= 0) {
      ChoosePanelItem(owner, req_id, it->second->header_action_id);
    }
  });
  panel.header_action_btn = action_btn;
  panel.header_action_text = action_tb;
  MUXC::Grid::SetColumn(action_btn, 1);
  hdr.Children().Append(action_btn);

  MUXC::Button close_btn;
  close_btn.Width(24.0);
  close_btn.Height(24.0);
  close_btn.Padding(MUX::Thickness{0, 0, 0, 0});
  close_btn.CornerRadius(UniformRadius(4.0));
  close_btn.VerticalAlignment(MUX::VerticalAlignment::Center);
  StyleFlatButton(close_btn, kColorTransparent, kPanelRowHover,
                  kPanelRowPressed, kColorTextSecondary, kPanelTitleFg,
                  kPanelTitleFg);
  MUXC::FontIcon x_ic;
  x_ic.FontFamily(IconFont());
  x_ic.Glyph(L"\uE711");
  x_ic.FontSize(10.0);
  close_btn.Content(x_ic);
  SetTooltipIfNonEmpty(close_btn, panel.close_label);
  SetA11yName(close_btn, panel.close_label.empty() ? "Close" : panel.close_label);
  close_btn.Click([owner, req_id](
                      winrt::Windows::Foundation::IInspectable const&,
                      MUX::RoutedEventArgs const&) {
    auto it = g_remote_panels.find(owner);
    if (it != g_remote_panels.end() && it->second &&
        it->second->request_id == req_id) {
      ResolveRemotePanel(owner, /*ok=*/true, nullptr);
    }
  });
  MUXC::Grid::SetColumn(close_btn, 2);
  hdr.Children().Append(close_btn);

  MUXC::Grid::SetRow(hdr, 0);
  root.Children().Append(hdr);

  // Row 1: hero latency metrics (only visible in connection-info layout).
  MUXC::StackPanel hero;
  hero.Orientation(MUXC::Orientation::Horizontal);
  hero.Margin(MUX::Thickness{0, 8, 0, 10});
  hero.Spacing(20.0);
  hero.Visibility(is_info ? MUX::Visibility::Visible
                          : MUX::Visibility::Collapsed);
  for (int i = 0; i < 3; ++i) {
    MUXC::StackPanel col;
    col.Spacing(2.0);
    col.VerticalAlignment(MUX::VerticalAlignment::Bottom);

    MUXC::StackPanel num_row;
    num_row.Orientation(MUXC::Orientation::Horizontal);
    num_row.Spacing(3.0);

    auto val_tb = MakePanelText("-", i == 0 ? 24.0 : 18.0, kWeightSemiBold,
                                kPanelTitleFg, false);
    val_tb.VerticalAlignment(MUX::VerticalAlignment::Bottom);
    num_row.Children().Append(val_tb);

    auto unit_tb = MakePanelText("ms", 11.0, kWeightNormal, kPanelLabelMuted,
                                 false);
    unit_tb.VerticalAlignment(MUX::VerticalAlignment::Bottom);
    unit_tb.Margin(MUX::Thickness{0, 0, 0, i == 0 ? 3.0 : 1.0});
    num_row.Children().Append(unit_tb);

    auto lbl_tb = MakePanelText("", 11.0, kWeightNormal, kPanelLabelMuted,
                                false);
    col.Children().Append(num_row);
    col.Children().Append(lbl_tb);

    panel.hero_value[i] = val_tb;
    panel.hero_unit[i] = unit_tb;
    panel.hero_label[i] = lbl_tb;
    hero.Children().Append(col);
  }
  panel.hero_panel = hero;
  MUXC::Grid::SetRow(hero, 1);
  root.Children().Append(hero);

  // Row 2: UU #segLine divider (kFillBlackAlpha23 = #17000000).
  MUXC::Border div;
  div.Height(1.0);
  div.Background(Brush(kPanelDivider));
  div.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
  div.Margin(MUX::Thickness{0, is_info ? 0.0 : 8.0, 0, 6.0});
  MUXC::Grid::SetRow(div, 2);
  root.Children().Append(div);

  // Row 3: scrollable items / detail rows.
  MUXC::ScrollViewer scroll;
  scroll.MaxHeight(is_info ? 320.0 : 396.0);
  scroll.VerticalScrollBarVisibility(MUXC::ScrollBarVisibility::Auto);
  scroll.HorizontalScrollBarVisibility(MUXC::ScrollBarVisibility::Disabled);
  scroll.VerticalScrollMode(MUXC::ScrollMode::Auto);
  scroll.HorizontalScrollMode(MUXC::ScrollMode::Disabled);

  MUXC::StackPanel rows_host;
  rows_host.Spacing(is_info ? 0.0 : 2.0);
  scroll.Content(rows_host);
  panel.body_scroll = scroll;
  panel.rows_host = rows_host;
  MUXC::Grid::SetRow(scroll, 3);
  root.Children().Append(scroll);

  root.KeyDown([owner, req_id](winrt::Windows::Foundation::IInspectable const&,
                               MUXI::KeyRoutedEventArgs const& key_args) {
    if (key_args.Key() == WSys::VirtualKey::Escape) {
      key_args.Handled(true);
      auto it = g_remote_panels.find(owner);
      if (it != g_remote_panels.end() && it->second &&
          it->second->request_id == req_id) {
        ResolveRemotePanel(owner, /*ok=*/true, nullptr);
      }
    }
  });

  panel.root_grid = root;
  return root;
}

// ===========================================================================
// 2. Session-Owned Form Sheets (Per-owner_hwnd modal WinUI window)
// ===========================================================================

struct SessionSheetField {
  std::string rev;
  bool secure = false;
  bool live = false;
  MUXC::TextBox text_box{nullptr};
  MUXC::PasswordBox pass_box{nullptr};
};

struct SessionSheetInstance : std::enable_shared_from_this<SessionSheetInstance> {
  HWND owner_hwnd = nullptr;
  HWND sheet_hwnd = nullptr;
  HWND island_hwnd = nullptr;
  bool host_disabled = false;
  bool has_remote_session_id = false;
  std::string remote_session_id;
  std::string token;
  bool building = false;
  bool has_buttons = false;
  bool cancel_btn_enabled = false;
  bool primary_btn_enabled = false;
  std::string cancel_btn_id;
  std::string primary_btn_id;
  int logical_w = 420;
  int logical_h = 240;

  MUXH::DesktopWindowXamlSource source{nullptr};
  MUXH::DesktopWindowXamlSource::TakeFocusRequested_revoker focus_revoker;
  MUX::FrameworkElement::Loaded_revoker loaded_revoker;

  MUXC::Grid wrapper{nullptr};
  MUXC::TextBlock title_text{nullptr};
  MUXC::TextBlock message_text{nullptr};
  MUXC::ScrollViewer body_scroll{nullptr};
  MUXC::StackPanel groups_host{nullptr};
  MUXC::TextBlock error_text{nullptr};
  MUXC::Grid buttons_row{nullptr};

  std::unordered_map<std::string, SessionSheetField> fields;
  std::vector<std::string> field_order;
};

struct SessionSheetBuildingScope {
  SessionSheetInstance& s;
  bool prev = false;
  explicit SessionSheetBuildingScope(SessionSheetInstance& inst)
      : s(inst), prev(inst.building) {
    s.building = true;
  }
  ~SessionSheetBuildingScope() { s.building = prev; }
};

std::unordered_map<HWND, std::shared_ptr<SessionSheetInstance>> g_session_sheets;
bool g_session_sheet_class_registered = false;

std::shared_ptr<SessionSheetInstance> FindSessionSheetByHwnd(HWND sheet_hwnd) {
  for (auto& kv : g_session_sheets) {
    if (kv.second && kv.second->sheet_hwnd == sheet_hwnd) {
      return kv.second;
    }
  }
  return nullptr;
}

std::shared_ptr<SessionSheetInstance> FindSessionSheetByOwner(HWND owner_hwnd) {
  auto it = g_session_sheets.find(owner_hwnd);
  return it == g_session_sheets.end() ? nullptr : it->second;
}

std::string BuildSessionSheetFieldsJson(const SessionSheetInstance& s,
                                        std::string_view live_field_id = {}) {
  std::string json = "{";
  if (!live_field_id.empty()) {
    json += "\"id\":\"";
    json += MdJsonEscape(live_field_id);
    json += "\",";
  }
  json += "\"fields\":{";
  bool first = true;
  for (const auto& kv : s.fields) {
    std::string val;
    try {
      if (kv.second.secure && kv.second.pass_box) {
        val = WideToUtf8(kv.second.pass_box.Password());
      } else if (!kv.second.secure && kv.second.text_box) {
        val = WideToUtf8(kv.second.text_box.Text());
      }
    } catch (...) {
    }
    if (!first) {
      json.push_back(',');
    }
    first = false;
    json.push_back('"');
    json += MdJsonEscape(kv.first);
    json += "\":\"";
    json += MdJsonEscape(val);
    json.push_back('"');
  }
  json += "}}";
  return json;
}

void FocusSessionSheetInitialControl(SessionSheetInstance& s) {
  try {
    if (s.island_hwnd && IsWindow(s.island_hwnd)) {
      SetFocus(s.island_hwnd);
    }
    if (s.token.empty()) return;
    for (const auto& fid : s.field_order) {
      auto it = s.fields.find(fid);
      if (it == s.fields.end()) {
        continue;
      }
      if (it->second.secure && it->second.pass_box &&
          it->second.pass_box.IsEnabled()) {
        it->second.pass_box.Focus(MUX::FocusState::Programmatic);
        return;
      }
      if (!it->second.secure && it->second.text_box &&
          it->second.text_box.IsEnabled()) {
        auto box = it->second.text_box;
        box.Focus(MUX::FocusState::Programmatic);
        if (!s.token.empty()) box.SelectAll();
        return;
      }
    }
    if (s.source) {
      MUXH::XamlSourceFocusNavigationRequest req(
          MUXH::XamlSourceFocusNavigationReason::First);
      s.source.NavigateFocus(req);
    }
  } catch (...) {
  }
}

void CloseSessionSheetVisual(SessionSheetInstance& sheet) {
  sheet.loaded_revoker.revoke();
  sheet.focus_revoker.revoke();
  if (auto source = std::exchange(sheet.source, nullptr)) {
    try {
      source.Close();
    } catch (const winrt::hresult_error& e) {
      LogHresult("Close session sheet island failed", e.code());
    } catch (...) {
      LogDebug("Close session sheet island failed.");
    }
  }

  HWND sheet_hwnd = sheet.sheet_hwnd;
  sheet.sheet_hwnd = nullptr;
  sheet.island_hwnd = nullptr;

  if (sheet_hwnd && IsWindow(sheet_hwnd)) {
    DestroyWindow(sheet_hwnd);
  }
}

void CloseAndDestroySessionSheet(HWND owner_hwnd,
                                 bool emit_closed,
                                 bool restore_foreground,
                                 bool notify_chrome_modal_end) {
  auto it = g_session_sheets.find(owner_hwnd);
  if (it == g_session_sheets.end() || !it->second) {
    return;
  }
  auto sheet = std::move(it->second);
  g_session_sheets.erase(it);

  std::string token;
  token.swap(sheet->token);
  const HWND foreground = GetForegroundWindow();
  const bool restore = restore_foreground &&
                       (foreground == owner_hwnd || foreground == sheet->sheet_hwnd);

  if (sheet->host_disabled) {
    sheet->host_disabled = false;
    if (owner_hwnd && IsWindow(owner_hwnd) &&
        !IsWindowModalAlertOpen(owner_hwnd)) {
      EnableWindow(owner_hwnd, TRUE);
      if (restore && GetForegroundWindow() == foreground &&
          IsWindowEnabled(owner_hwnd) && IsWindowVisible(owner_hwnd) &&
          !IsIconic(owner_hwnd)) {
        SetForegroundWindow(owner_hwnd);
      }
    }
  }

  CloseSessionSheetVisual(*sheet);

  if (emit_closed && !token.empty()) {
    EmitSessionSheetEvent(owner_hwnd, token, "_closed");
  }

  if (notify_chrome_modal_end && !IsWindowModalAlertOpen(owner_hwnd)) {
    OnRemoteChromeModalChanged(owner_hwnd, /*modal_open=*/false);
  }
}

MUXC::Button MakeSessionRowButton(SessionSheetInstance& sheet,
                                  const MdJsonValue& spec,
                                  bool locked) {
  HWND owner_hwnd = sheet.owner_hwnd;
  std::string id = spec.GetString("id");
  std::string label = spec.GetString("label");
  std::string symbol = spec.GetString("symbol");
  bool primary = spec.GetBool("primary", false);
  bool enabled = !locked && spec.GetBool("enabled", true);

  MUXC::Button btn;
  btn.CornerRadius(UniformRadius(4.0));
  btn.VerticalAlignment(MUX::VerticalAlignment::Center);
  btn.IsEnabled(enabled);

  if (!symbol.empty()) {
    btn.Width(28.0);
    btn.Height(28.0);
    btn.Padding(MUX::Thickness{0, 0, 0, 0});
    StyleFlatButton(btn, kColorTransparent, kColorHover, kColorPressed,
                    kColorTextSecondary, kColorTextPrimary, kColorTextPrimary);
    btn.Content(MakePanelIcon(
        symbol, 13.0, enabled ? kColorTextSecondary : kColorActionDisabled));
    SetTooltipIfNonEmpty(btn, label);
  } else {
    btn.MinHeight(30.0);
    btn.Padding(MUX::Thickness{14, 4, 14, 4});
    btn.Content(MakePanelText(label, 13.0, kWeightNormal,
                              primary ? kColorWhite : kColorTextPrimary));
    if (primary) {
      StylePrimarySheetButton(btn);
    } else {
      StyleSecondarySheetButton(btn);
    }
  }

  btn.Click([owner_hwnd, weak = sheet.weak_from_this(), id](
                winrt::Windows::Foundation::IInspectable const&,
                MUX::RoutedEventArgs const&) {
    auto s = weak.lock();
    if (!s || s->building || s->token.empty() || id.empty()) {
      return;
    }
    EmitSessionSheetEvent(owner_hwnd, s->token, id,
                          BuildSessionSheetFieldsJson(*s));
  });
  return btn;
}

MUX::UIElement BuildSessionSheetFieldRow(SessionSheetInstance& s,
                                         const MdJsonValue& row,
                                         bool locked) {
  HWND owner = s.owner_hwnd;
  auto weak = s.weak_from_this();
  std::string id = row.GetString("id");
  std::string label = row.GetString("label");
  std::string placeholder = row.GetString("placeholder");
  std::string value = row.GetString("value");
  std::string rev = row.GetString("rev");
  bool secure = row.GetBool("secure", false);
  bool live = row.GetBool("live", false);
  int64_t max_len = std::max<int64_t>(0, row.GetInt("maxLength", 0));

  if (!id.empty()) {
    s.field_order.push_back(id);
  }

  MUXC::Grid grid;
  grid.Padding(MUX::Thickness{14, 9, 14, 9});
  grid.MinHeight(48.0);

  int col_field = 0;
  if (!label.empty()) {
    MUXC::ColumnDefinition c_lbl;
    c_lbl.Width(MUX::GridLength{112.0, MUX::GridUnitType::Pixel});
    grid.ColumnDefinitions().Append(c_lbl);
    col_field = 1;
  }
  MUXC::ColumnDefinition c_fld;
  c_fld.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  grid.ColumnDefinitions().Append(c_fld);

  if (!label.empty()) {
    auto lbl =
        MakePanelText(label, 13.0, kWeightMedium, kColorTextPrimary, true);
    lbl.VerticalAlignment(MUX::VerticalAlignment::Center);
    lbl.Margin(MUX::Thickness{0, 0, 10, 0});
    MUXC::Grid::SetColumn(lbl, 0);
    grid.Children().Append(lbl);
  }

  auto it = s.fields.find(id);
  bool need_create = (it == s.fields.end()) || (it->second.secure != secure) ||
                     (secure ? !it->second.pass_box : !it->second.text_box);
  if (need_create) {
    SessionSheetField entry;
    entry.rev = rev;
    entry.secure = secure;
    entry.live = live;
    if (secure) {
      MUXC::PasswordBox pb;
      pb.Height(34.0);
      pb.FontFamily(UiFont());
      pb.FontSize(13.0);
      pb.Foreground(Brush(kColorTextPrimary));
      pb.Background(Brush(kColorWhite));
      pb.BorderBrush(Brush(kColorFieldBorder));
      pb.BorderThickness(MUX::Thickness{1, 1, 1, 1});
      pb.CornerRadius(UniformRadius(4.0));
      pb.Padding(MUX::Thickness{10, 5, 10, 5});
      pb.VerticalContentAlignment(MUX::VerticalAlignment::Center);
      pb.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
      pb.PasswordRevealMode(MUXC::PasswordRevealMode::Peek);
      pb.Password(Utf8ToWide(value));
      pb.PasswordChanged(
          [owner, weak, id](winrt::Windows::Foundation::IInspectable const&,
                      MUX::RoutedEventArgs const&) {
            auto cur = weak.lock();
            if (!cur || cur->building || cur->token.empty()) {
              return;
            }
            auto fit = cur->fields.find(id);
            if (fit == cur->fields.end() || !fit->second.live) {
              return;
            }
            EmitSessionSheetEvent(owner, cur->token, "_field",
                                  BuildSessionSheetFieldsJson(*cur, id));
          });
      pb.KeyDown([owner, weak](winrt::Windows::Foundation::IInspectable const&,
                         MUXI::KeyRoutedEventArgs const& args) {
        if (args.Key() != WSys::VirtualKey::Enter) {
          return;
        }
        auto cur = weak.lock();
        if (!cur || cur->building || cur->token.empty() ||
            !cur->primary_btn_enabled || cur->primary_btn_id.empty()) {
          return;
        }
        args.Handled(true);
        EmitSessionSheetEvent(owner, cur->token, cur->primary_btn_id,
                              BuildSessionSheetFieldsJson(*cur));
      });
      entry.pass_box = pb;
    } else {
      MUXC::TextBox tb;
      tb.Height(34.0);
      tb.FontFamily(UiFont());
      tb.FontSize(13.0);
      tb.Foreground(Brush(kColorTextPrimary));
      tb.Background(Brush(kColorWhite));
      tb.BorderBrush(Brush(kColorFieldBorder));
      tb.BorderThickness(MUX::Thickness{1, 1, 1, 1});
      tb.CornerRadius(UniformRadius(4.0));
      tb.Padding(MUX::Thickness{10, 5, 10, 5});
      tb.VerticalContentAlignment(MUX::VerticalAlignment::Center);
      tb.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
      tb.Text(Utf8ToWide(value));
      tb.TextChanged([owner, weak, id](
                         winrt::Windows::Foundation::IInspectable const&,
                         MUXC::TextChangedEventArgs const&) {
        auto cur = weak.lock();
        if (!cur || cur->building || cur->token.empty()) {
          return;
        }
        auto fit = cur->fields.find(id);
        if (fit == cur->fields.end() || !fit->second.live) {
          return;
        }
        EmitSessionSheetEvent(owner, cur->token, "_field",
                              BuildSessionSheetFieldsJson(*cur, id));
      });
      tb.KeyDown([owner, weak](winrt::Windows::Foundation::IInspectable const&,
                         MUXI::KeyRoutedEventArgs const& args) {
        if (args.Key() != WSys::VirtualKey::Enter) {
          return;
        }
        auto cur = weak.lock();
        if (!cur || cur->building || cur->token.empty() ||
            !cur->primary_btn_enabled || cur->primary_btn_id.empty()) {
          return;
        }
        args.Handled(true);
        EmitSessionSheetEvent(owner, cur->token, cur->primary_btn_id,
                              BuildSessionSheetFieldsJson(*cur));
      });
      entry.text_box = tb;
    }
    it = s.fields.insert_or_assign(id, std::move(entry)).first;
  } else {
    it->second.live = live;
    if (it->second.rev != rev) {
      it->second.rev = rev;
      if (secure && it->second.pass_box) {
        it->second.pass_box.Password(Utf8ToWide(value));
      } else if (!secure && it->second.text_box) {
        it->second.text_box.Text(Utf8ToWide(value));
      }
    }
  }

  MUX::FrameworkElement control{nullptr};
  if (secure) {
    auto pb = it->second.pass_box;
    DetachFromPanel(pb);
    pb.PlaceholderText(Utf8ToWide(placeholder));
    pb.MaxLength(static_cast<int32_t>(max_len));
    pb.IsEnabled(!locked);
    control = pb;
  } else {
    auto tb = it->second.text_box;
    DetachFromPanel(tb);
    tb.PlaceholderText(Utf8ToWide(placeholder));
    tb.MaxLength(static_cast<int32_t>(max_len));
    tb.IsEnabled(!locked);
    control = tb;
  }

  MUXC::Grid::SetColumn(control, col_field);
  grid.Children().Append(control);
  return grid;
}

MUX::UIElement BuildSessionSheetRow(SessionSheetInstance& s,
                                    const MdJsonValue& row,
                                    bool locked) {
  HWND owner = s.owner_hwnd;
  auto weak = s.weak_from_this();
  std::string type = row.GetString("t");

  if (type == "field") {
    return BuildSessionSheetFieldRow(s, row, locked);
  }

  if (type == "info") {
    MUXC::Grid grid;
    grid.Padding(MUX::Thickness{14, 10, 14, 10});
    grid.MinHeight(42.0);
    MUXC::ColumnDefinition c0;
    c0.Width(MUX::GridLength{96.0, MUX::GridUnitType::Pixel});
    MUXC::ColumnDefinition c1;
    c1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
    grid.ColumnDefinitions().Append(c0);
    grid.ColumnDefinitions().Append(c1);

    auto lbl = MakePanelText(row.GetString("label"), 13.0, kWeightNormal,
                             kColorTextMuted, true);
    lbl.VerticalAlignment(MUX::VerticalAlignment::Center);
    lbl.Margin(MUX::Thickness{0, 0, 10, 0});
    MUXC::Grid::SetColumn(lbl, 0);
    grid.Children().Append(lbl);

    auto val = MakePanelText(row.GetString("value"), 13.0, kWeightNormal,
                             kColorTextPrimary, true);
    val.VerticalAlignment(MUX::VerticalAlignment::Center);
    MUXC::Grid::SetColumn(val, 1);
    grid.Children().Append(val);
    return grid;
  }

  if (type == "switch") {
    MUXC::Grid grid;
    grid.Padding(MUX::Thickness{14, 9, 14, 9});
    grid.MinHeight(44.0);
    MUXC::ColumnDefinition c0;
    c0.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
    MUXC::ColumnDefinition c1;
    c1.Width(MUX::GridLengthHelper::Auto());
    grid.ColumnDefinitions().Append(c0);
    grid.ColumnDefinitions().Append(c1);

    auto lbl = MakePanelText(row.GetString("label"), 13.0, kWeightMedium,
                             kColorTextPrimary, true);
    lbl.VerticalAlignment(MUX::VerticalAlignment::Center);
    MUXC::Grid::SetColumn(lbl, 0);
    grid.Children().Append(lbl);

    MUXC::ToggleSwitch sw;
    sw.OnContent(winrt::box_value(L""));
    sw.OffContent(winrt::box_value(L""));
    sw.MinWidth(0.0);
    sw.IsOn(row.GetBool("value", false));
    sw.IsEnabled(!locked && row.GetBool("enabled", true));
    auto res = sw.Resources();
    res.Insert(winrt::box_value(L"ToggleSwitchFillOn"), Brush(kColorAccent));
    res.Insert(winrt::box_value(L"ToggleSwitchFillOnPointerOver"),
               Brush(kColorAccentHover));
    res.Insert(winrt::box_value(L"ToggleSwitchFillOnPressed"),
               Brush(kColorAccentPressed));
    std::string id = row.GetString("id");
    sw.Toggled([owner, weak, id](winrt::Windows::Foundation::IInspectable const& snd,
                           MUX::RoutedEventArgs const&) {
      auto cur = weak.lock();
      if (!cur || cur->building || cur->token.empty() || id.empty()) {
        return;
      }
      auto t = snd.try_as<MUXC::ToggleSwitch>();
      if (!t) {
        return;
      }
      EmitSessionSheetEvent(owner, cur->token, id,
                            t.IsOn() ? "true" : "false");
    });
    MUXC::Grid::SetColumn(sw, 1);
    grid.Children().Append(sw);
    return grid;
  }

  if (type == "select") {
    MUXC::Grid grid;
    grid.Padding(MUX::Thickness{14, 9, 14, 9});
    grid.MinHeight(46.0);
    MUXC::ColumnDefinition c0;
    c0.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
    MUXC::ColumnDefinition c1;
    c1.Width(MUX::GridLengthHelper::Auto());
    grid.ColumnDefinitions().Append(c0);
    grid.ColumnDefinitions().Append(c1);

    auto lbl = MakePanelText(row.GetString("label"), 13.0, kWeightMedium,
                             kColorTextPrimary, true);
    lbl.VerticalAlignment(MUX::VerticalAlignment::Center);
    lbl.Margin(MUX::Thickness{0, 0, 10, 0});
    MUXC::Grid::SetColumn(lbl, 0);
    grid.Children().Append(lbl);

    MUXC::ComboBox combo;
    combo.MinWidth(148.0);
    combo.FontFamily(UiFont());
    combo.FontSize(13.0);
    combo.IsEnabled(!locked && row.GetBool("enabled", true));
    std::string cur_val = row.GetString("value");
    std::vector<std::string> opt_vals;
    int32_t sel_idx = -1;
    if (const MdJsonValue* opts = row.Find("options"); opts && opts->IsArray()) {
      for (size_t i = 0; i < opts->array_val.size(); ++i) {
        const auto& opt = opts->array_val[i];
        if (!opt.IsObject()) {
          continue;
        }
        std::string v = opt.GetString("value");
        std::string l = opt.GetString("label");
        MUXC::ComboBoxItem item;
        item.Content(winrt::box_value(Utf8ToWide(l)));
        combo.Items().Append(item);
        if (v == cur_val) {
          sel_idx = static_cast<int32_t>(opt_vals.size());
        }
        opt_vals.push_back(std::move(v));
      }
    }
    if (sel_idx >= 0) {
      combo.SelectedIndex(sel_idx);
    }
    std::string id = row.GetString("id");
    combo.SelectionChanged(
        [owner, weak, id, opt_vals](
            winrt::Windows::Foundation::IInspectable const& snd,
            MUXC::SelectionChangedEventArgs const&) {
          auto cur = weak.lock();
          if (!cur || cur->building || cur->token.empty() || id.empty()) {
            return;
          }
          auto cb = snd.try_as<MUXC::ComboBox>();
          if (!cb) {
            return;
          }
          int32_t idx = cb.SelectedIndex();
          if (idx < 0 || static_cast<size_t>(idx) >= opt_vals.size()) {
            return;
          }
          std::string raw = "\"" + MdJsonEscape(opt_vals[static_cast<size_t>(idx)]) + "\"";
          EmitSessionSheetEvent(owner, cur->token, id, raw);
        });
    MUXC::Grid::SetColumn(combo, 1);
    grid.Children().Append(combo);
    return grid;
  }

  if (type == "buttons" || type == "action") {
    MUXC::StackPanel sp;
    sp.Orientation(MUXC::Orientation::Horizontal);
    sp.Spacing(8.0);
    sp.Padding(MUX::Thickness{14, 9, 14, 9});
    if (const MdJsonValue* btns = row.Find("buttons");
        btns && btns->IsArray()) {
      for (const auto& spec : btns->array_val) {
        if (spec.IsObject()) {
          sp.Children().Append(MakeSessionRowButton(s, spec, locked));
        }
      }
    } else if (!row.GetString("id").empty()) {
      sp.Children().Append(MakeSessionRowButton(s, row, locked));
    }
    return sp;
  }

  // Fallback / "note" row.
  MUXC::Border note_box;
  note_box.Padding(MUX::Thickness{14, 10, 14, 10});
  std::string text = row.GetString("text");
  if (text.empty()) {
    text = row.GetString("label");
  }
  note_box.Child(
      MakePanelText(text, 12.5, kWeightNormal, kColorTextSecondary, true));
  return note_box;
}

void ResizeSessionSheetToContent(SessionSheetInstance& s) {
  if (!s.sheet_hwnd || !IsWindow(s.sheet_hwnd) || !s.wrapper) {
    return;
  }
  try {
    s.wrapper.Measure(winrt::Windows::Foundation::Size{
        static_cast<float>(s.logical_w), 640.0f});
    auto desired = s.wrapper.DesiredSize();
    if (desired.Height > 80.0f && desired.Height < 1200.0f) {
      int measured_h = std::clamp(
          static_cast<int>(std::ceil(desired.Height)) + 8, 168, 600);
      if (measured_h != s.logical_h) {
        s.logical_h = measured_h;
        DWORD style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_CLIPCHILDREN;
        DWORD ex_style = WS_EX_DLGMODALFRAME;
        UINT dpi = QueryPanelDpi(s.sheet_hwnd);
        RECT win_rc{};
        ComputeCenteredDialogRect(s.owner_hwnd, s.logical_w, s.logical_h, style,
                                  ex_style, dpi, &win_rc);
        SetWindowPos(s.sheet_hwnd, nullptr, win_rc.left, win_rc.top,
                     win_rc.right - win_rc.left, win_rc.bottom - win_rc.top,
                     SWP_NOZORDER | SWP_NOACTIVATE);
        RECT crc{};
        if (GetClientRect(s.sheet_hwnd, &crc) && s.source) {
          if (auto b = s.source.SiteBridge()) {
            b.MoveAndResize(winrt::Windows::Graphics::RectInt32{
                0, 0, std::max(0, static_cast<int>(crc.right - crc.left)),
                std::max(0, static_cast<int>(crc.bottom - crc.top))});
          }
        }
      }
    }
  } catch (...) {
  }
}

void RebuildSessionSheetContent(SessionSheetInstance& s,
                                const MdJsonValue& state) {
  SessionSheetBuildingScope guard(s);
  HWND owner = s.owner_hwnd;
  auto weak = s.weak_from_this();
  bool locked = state.GetBool("locked", false);

  std::string title = state.GetString("title");
  if (s.title_text) {
    s.title_text.Text(Utf8ToWide(title));
    s.title_text.Visibility(title.empty() ? MUX::Visibility::Collapsed
                                          : MUX::Visibility::Visible);
  }
  if (s.sheet_hwnd && IsWindow(s.sheet_hwnd) && !title.empty()) {
    SetWindowTextW(s.sheet_hwnd, Utf8ToWide(title).c_str());
  }

  std::string message = state.GetString("message");
  if (s.message_text) {
    s.message_text.Text(Utf8ToWide(message));
    s.message_text.Visibility(message.empty() ? MUX::Visibility::Collapsed
                                              : MUX::Visibility::Visible);
  }

  s.field_order.clear();
  if (s.groups_host) {
    s.groups_host.Children().Clear();
    if (const MdJsonValue* groups = state.Find("groups");
        groups && groups->IsArray()) {
      for (const auto& grp : groups->array_val) {
        if (!grp.IsObject()) {
          continue;
        }
        MUXC::StackPanel grp_col;
        grp_col.Spacing(6.0);

        std::string gtitle = grp.GetString("title");
        if (!gtitle.empty()) {
          auto gt = MakePanelText(gtitle, 12.0, kWeightSemiBold,
                                  kColorTextSecondary, true);
          gt.Margin(MUX::Thickness{2, 0, 2, 0});
          grp_col.Children().Append(gt);
        }

        MUXC::Border card;
        card.Background(Brush(kColorCardBg));
        card.BorderBrush(Brush(kColorCardBorder));
        card.BorderThickness(MUX::Thickness{1, 1, 1, 1});
        card.CornerRadius(UniformRadius(6.0));

        MUXC::StackPanel rows_sp;
        if (const MdJsonValue* rows = grp.Find("rows");
            rows && rows->IsArray()) {
          bool first = true;
          for (const auto& row : rows->array_val) {
            if (!row.IsObject()) {
              continue;
            }
            if (!first) {
              MUXC::Border sep;
              sep.Height(1.0);
              sep.Background(Brush(kColorDivider));
              sep.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
              sep.Margin(MUX::Thickness{14, 0, 14, 0});
              rows_sp.Children().Append(sep);
            }
            first = false;
            rows_sp.Children().Append(BuildSessionSheetRow(s, row, locked));
          }
        }
        card.Child(rows_sp);
        grp_col.Children().Append(card);

        std::string gfooter = grp.GetString("footer");
        if (!gfooter.empty()) {
          auto gf = MakePanelText(gfooter, 11.5, kWeightNormal, kColorTextMuted,
                                  true);
          gf.Margin(MUX::Thickness{2, 0, 2, 0});
          grp_col.Children().Append(gf);
        }
        s.groups_host.Children().Append(grp_col);
      }
    }
  }

  std::string err = state.GetString("error");
  if (s.error_text) {
    s.error_text.Text(Utf8ToWide(err));
    s.error_text.Visibility(err.empty() ? MUX::Visibility::Collapsed
                                        : MUX::Visibility::Visible);
  }

  s.has_buttons = false;
  s.cancel_btn_id.clear();
  s.cancel_btn_enabled = false;
  s.primary_btn_id.clear();
  s.primary_btn_enabled = false;

  if (s.buttons_row) {
    s.buttons_row.Children().Clear();
    MUXC::StackPanel left_sp;
    left_sp.Orientation(MUXC::Orientation::Horizontal);
    left_sp.Spacing(8.0);
    MUXC::Grid::SetColumn(left_sp, 0);

    MUXC::StackPanel right_sp;
    right_sp.Orientation(MUXC::Orientation::Horizontal);
    right_sp.HorizontalAlignment(MUX::HorizontalAlignment::Right);
    right_sp.Spacing(8.0);
    MUXC::Grid::SetColumn(right_sp, 1);

    if (const MdJsonValue* btns = state.Find("buttons");
        btns && btns->IsArray()) {
      for (const auto& spec : btns->array_val) {
        if (!spec.IsObject()) {
          continue;
        }
        s.has_buttons = true;
        std::string id = spec.GetString("id");
        std::string label = spec.GetString("label");
        bool primary = spec.GetBool("primary", false);
        bool cancel = spec.GetBool("cancel", false);
        bool destructive = spec.GetBool("destructive", false);
        bool leading = spec.GetBool("leading", false);
        bool enabled = !locked && spec.GetBool("enabled", true);

        if (cancel && s.cancel_btn_id.empty()) {
          s.cancel_btn_id = id;
          s.cancel_btn_enabled = enabled;
        }
        if (primary && s.primary_btn_id.empty()) {
          s.primary_btn_id = id;
          s.primary_btn_enabled = enabled;
        }

        MUXC::Button btn;
        btn.MinWidth(68.0);
        btn.Height(32.0);
        btn.Padding(MUX::Thickness{14, 0, 14, 0});
        btn.CornerRadius(UniformRadius(4.0));
        btn.IsEnabled(enabled);
        btn.Content(MakePanelText(
            label, 13.0, kWeightNormal,
            (primary || destructive) ? kColorWhite : kColorTextPrimary));
        if (destructive) {
          StyleDangerSheetButton(btn);
        } else if (primary) {
          StylePrimarySheetButton(btn);
        } else {
          StyleSecondarySheetButton(btn);
        }

        btn.Click([owner, weak, id](winrt::Windows::Foundation::IInspectable const&,
                              MUX::RoutedEventArgs const&) {
          auto cur = weak.lock();
          if (!cur || cur->building || cur->token.empty() || id.empty()) {
            return;
          }
          EmitSessionSheetEvent(owner, cur->token, id,
                                BuildSessionSheetFieldsJson(*cur));
        });

        if (leading) {
          left_sp.Children().Append(btn);
        } else {
          right_sp.Children().Append(btn);
        }
      }
    }

    s.buttons_row.Children().Append(left_sp);
    s.buttons_row.Children().Append(right_sp);
    s.buttons_row.Visibility(s.has_buttons ? MUX::Visibility::Visible
                                           : MUX::Visibility::Collapsed);
  }
}

LRESULT CALLBACK SessionSheetWndProc(HWND hwnd,
                                     UINT msg,
                                     WPARAM wparam,
                                     LPARAM lparam) {
  switch (msg) {
    case WM_SIZE:
      if (wparam != SIZE_MINIMIZED) {
        if (auto s = FindSessionSheetByHwnd(hwnd);
            s && s->source) {
          RECT rc{};
          if (GetClientRect(hwnd, &rc)) {
            try {
              if (auto b = s->source.SiteBridge()) {
                b.MoveAndResize(winrt::Windows::Graphics::RectInt32{
                    0, 0, std::max(0, static_cast<int>(rc.right - rc.left)),
                    std::max(0, static_cast<int>(rc.bottom - rc.top))});
                b.Show();
              }
            } catch (...) {
            }
          }
          return 0;
        }
      }
      break;

    case WM_DPICHANGED:
      if (auto s = FindSessionSheetByHwnd(hwnd);
          s && s->source) {
        const RECT* suggested = reinterpret_cast<const RECT*>(lparam);
        if (suggested) {
          SetWindowPos(hwnd, nullptr, suggested->left, suggested->top,
                       suggested->right - suggested->left,
                       suggested->bottom - suggested->top,
                       SWP_NOZORDER | SWP_NOACTIVATE);
        }
        RECT rc{};
        if (GetClientRect(hwnd, &rc)) {
          try {
            if (auto b = s->source.SiteBridge()) {
              b.MoveAndResize(winrt::Windows::Graphics::RectInt32{
                  0, 0, std::max(0, static_cast<int>(rc.right - rc.left)),
                  std::max(0, static_cast<int>(rc.bottom - rc.top))});
              b.Show();
            }
          } catch (...) {
          }
        }
        return 0;
      }
      break;

    case WM_ACTIVATE:
      if (LOWORD(wparam) == WA_ACTIVE) {
        if (auto s = FindSessionSheetByHwnd(hwnd)) {
          HWND focused = GetFocus();
          if (!IsHwndOrChild(s->island_hwnd, focused)) {
            FocusSessionSheetInitialControl(*s);
          }
          return 0;
        }
      }
      break;

    case WM_CLOSE:
      if (auto s = FindSessionSheetByHwnd(hwnd)) {
        if (!s->cancel_btn_id.empty()) {
          if (s->cancel_btn_enabled && !s->token.empty()) {
            EmitSessionSheetEvent(s->owner_hwnd, s->token, s->cancel_btn_id,
                                  BuildSessionSheetFieldsJson(*s));
          }
          return 0;
        }
        if (!s->has_buttons) {
          return 0;
        }
        CloseAndDestroySessionSheet(s->owner_hwnd, /*emit_closed=*/true,
                                    /*restore_foreground=*/true,
                                    /*notify_chrome_modal_end=*/true);
        return 0;
      }
      break;

    case WM_DESTROY:
      if (auto s = FindSessionSheetByHwnd(hwnd)) {
        s->sheet_hwnd = nullptr;
        s->island_hwnd = nullptr;
        CloseAndDestroySessionSheet(s->owner_hwnd, /*emit_closed=*/true,
                                    /*restore_foreground=*/false,
                                    /*notify_chrome_modal_end=*/true);
      }
      break;

    default:
      break;
  }
  return DefWindowProcW(hwnd, msg, wparam, lparam);
}

bool EnsureSessionSheetWindowClass() {
  if (g_session_sheet_class_registered) {
    return true;
  }
  HMODULE mod = GetDllModule();
  if (!mod) {
    return false;
  }
  WNDCLASSEXW wc{};
  wc.cbSize = sizeof(wc);
  wc.style = CS_HREDRAW | CS_VREDRAW;
  wc.lpfnWndProc = SessionSheetWndProc;
  wc.hInstance = mod;
  wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
  wc.hbrBackground = reinterpret_cast<HBRUSH>(COLOR_WINDOW + 1);
  wc.lpszClassName = kSessionSheetWindowClass;
  if (!RegisterClassExW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
    return false;
  }
  g_session_sheet_class_registered = true;
  return true;
}

}  // namespace

// ===========================================================================
// Public internal API declared in md_winui_internal.h
// ===========================================================================

bool ShowRemotePanel(HWND owner_hwnd, const MdJsonValue& args) {
  if (!owner_hwnd || !IsWindow(owner_hwnd) || !args.IsObject()) {
    return false;
  }
  int64_t request_id = args.GetInt("requestId", 0);
  std::string session_id = args.GetString("sessionID");
  std::string token = args.GetString("panelToken");
  if (request_id <= 0 || session_id.empty() || token.empty()) {
    return false;
  }
  if (HasActiveRemotePanel(owner_hwnd)) {
    return false;
  }

  MUX::FrameworkElement anchor{nullptr};
  bool align_right = true;
  const auto layout = args.GetString("layout");
  const bool quality = layout == "quality";
  const bool session_actions = layout == "keys" || layout == "displays";
  const bool session_card = layout == "controlCenter" || layout == "connectionInfo" ||
                            layout == "controlChoices" || quality;
  RECT anchor_bounds{};
  if (!GetRemotePanelAnchor(owner_hwnd, session_id, &anchor, &align_right,
                            session_card ? &anchor_bounds : nullptr) ||
      !anchor) {
    return false;
  }

  auto panel = std::make_shared<ActiveRemotePanel>();
  panel->owner_hwnd = owner_hwnd;
  panel->request_id = request_id;
  panel->session_id = session_id;
  panel->token = std::move(token);
  panel->close_label = args.GetString("close");
  panel->layout = layout;
  if (quality || session_actions) panel->session_palette.emplace();
  bool registered = false;

  try {
    auto content = BuildRemotePanelContent(*panel, args);
    ApplyPanelState(*panel, args);
    if (layout == "controlChoices") {
      const auto* items = args.Find("items");
      const auto count = items && items->IsArray() ? items->array_val.size() : 0;
      content.Height(std::clamp(56.0 + 32.0 * count, 104.0, 476.0));
    }

    const bool above = args.GetBool("above", false);
    if (session_card) {
      RECT client{};
      if (!GetClientRect(owner_hwnd, &client)) return false;
      const double dip = 96.0 / QueryPanelDpi(owner_hwnd);
      const double window_width = client.right * dip;
      const double window_height = client.bottom * dip;
      const double anchor_y = (above ? anchor_bounds.top : anchor_bounds.bottom) * dip;
      const double available_height = above ? anchor_y : window_height - anchor_y;
      const double scale = std::min({1.0, (window_width - 32) / content.Width(),
                                    (available_height - 20) / content.Height()});
      if (scale <= 0) return false;
      const double width = content.Width() * scale;
      const double height = content.Height() * scale;
      const double left = above && quality ? anchor_bounds.right * dip - 60 - width
          : above
          ? (layout == "connectionInfo" ? window_width - width - 20
                                         : (window_width - width) / 2)
          : (align_right ? anchor_bounds.right * dip - width : anchor_bounds.left * dip);
      const double top = above ? anchor_y - height - (quality ? 20 : 8) : anchor_y + 4;

      MUXC::Viewbox fit;
      fit.Child(content);
      MUXC::Border card;
      card.Width(width);
      card.Height(height);
      card.CornerRadius(UniformRadius(16));
      card.Background(quality ? (*panel->session_palette)({kColorWhite, session_night::card})
                              : Brush(kColorWhite));
      card.HorizontalAlignment(MUX::HorizontalAlignment::Left);
      card.VerticalAlignment(MUX::VerticalAlignment::Top);
      card.Margin({std::clamp(left, 12.0, window_width - width - 12), top, 0, 0});
      card.Shadow(MUXMedia::ThemeShadow{});
      card.Translation({0, 0, 16});
      card.Child(fit);

      MUXC::Grid root;
      if (quality) panel->session_palette->Bind(root);
      else root.RequestedTheme(MUX::ElementTheme::Light);
      root.TabFocusNavigation(MUXI::KeyboardNavigationMode::Cycle);
      MUXC::Border outside;
      outside.Background(Brush(kColorTransparent));
      auto dismiss = [weak = std::weak_ptr<ActiveRemotePanel>(panel)] {
        if (auto open = weak.lock(); open && open->overlay) {
          ResolveRemotePanel(open->owner_hwnd, /*ok=*/true, nullptr);
        }
      };
      outside.PointerPressed([dismiss](auto const&, const MUXI::PointerRoutedEventArgs& event) {
        event.Handled(true);
        dismiss();
      });
      root.PreviewKeyDown([dismiss](auto const&, const MUXI::KeyRoutedEventArgs& event) {
        if (event.Key() != WSys::VirtualKey::Escape) return;
        event.Handled(true);
        dismiss();
      });
      root.Children().Append(outside);
      root.Children().Append(card);

      // The chrome islands only cover the title bar or dock. Host these full
      // sized cards on the owner so their pixels and hit tests share its bounds.
      panel->overlay = MUXH::DesktopWindowXamlSource();
      auto source = panel->overlay;
      source.Initialize(winrt::Microsoft::UI::GetWindowIdFromWindow(owner_hwnd));
      source.Content(root);
      auto bridge = source.SiteBridge();
      bridge.ResizePolicy(winrt::Microsoft::UI::Content::ContentSizePolicy::
                              ResizeContentToParentWindow);
      if (!g_remote_panels.emplace(owner_hwnd, panel).second) {
        source.Close();
        return false;
      }
      registered = true;
      bridge.MoveInZOrderAtTop();
      bridge.Show();
      if (quality) SetFullscreenQualityOpen(owner_hwnd, true);
      source.NavigateFocus(MUXH::XamlSourceFocusNavigationRequest(
          MUXH::XamlSourceFocusNavigationReason::First));
      return true;
    }

    MUXC::Flyout flyout;
    auto placement = above
                         ? (layout == "keys" || layout == "displays"
                                ? MUXCP::FlyoutPlacementMode::TopEdgeAlignedLeft
                                : MUXCP::FlyoutPlacementMode::Top)
                         : align_right
                               ? MUXCP::FlyoutPlacementMode::BottomEdgeAlignedRight
                               : MUXCP::FlyoutPlacementMode::BottomEdgeAlignedLeft;
    flyout.Placement(placement);
    flyout.ShouldConstrainToRootBounds(false);
    flyout.LightDismissOverlayMode(MUXC::LightDismissOverlayMode::Off);
    flyout.Content(content);

    // UU Windows 4.50 popover card presenter styling (QMenu @0x40e0300).
    try {
      MUX::Style presenter_style(winrt::xaml_typename<MUXC::FlyoutPresenter>());
      auto add_setter = [&](MUX::DependencyProperty const& prop,
                            winrt::Windows::Foundation::IInspectable const& v) {
        MUX::Setter s;
        s.Property(prop);
        s.Value(v);
        presenter_style.Setters().Append(s);
      };
      const bool designed = session_actions;
      add_setter(MUXC::Control::BackgroundProperty(),
                 designed ? (*panel->session_palette)({kColorWhite, session_night::card})
                          : Brush(kPanelBg));
      add_setter(MUXC::Control::BorderBrushProperty(), Brush(kPanelBorder));
      const double border = designed ? 0.0 : 1.0;
      add_setter(MUXC::Control::BorderThicknessProperty(),
                 winrt::box_value(MUX::Thickness{border, border, border, border}));
      add_setter(MUXC::Control::CornerRadiusProperty(),
                 winrt::box_value(UniformRadius(designed ? 16.0 : 7.0)));
      add_setter(MUXC::Control::PaddingProperty(),
                 winrt::box_value(MUX::Thickness{0, 0, 0, 0}));
      add_setter(MUX::FrameworkElement::MinWidthProperty(),
                 winrt::box_value(designed ? content.Width() : 300.0));
      add_setter(MUX::FrameworkElement::MaxWidthProperty(),
                 winrt::box_value(designed ? content.Width() : 360.0));
      add_setter(MUX::FrameworkElement::MaxHeightProperty(),
                 winrt::box_value(484.0));
      flyout.FlyoutPresenterStyle(presenter_style);
    } catch (...) {
    }

    panel->closed_revoker = flyout.Closed(
        winrt::auto_revoke,
        [weak = std::weak_ptr<ActiveRemotePanel>(panel)](
            winrt::Windows::Foundation::IInspectable const&,
            winrt::Windows::Foundation::IInspectable const&) {
          if (auto closing = weak.lock(); closing && closing->flyout) {
            ResolveRemotePanel(closing->owner_hwnd, closing->presented, nullptr,
                               /*hide=*/false);
          }
        });

    MUXCP::FlyoutShowOptions opts;
    opts.Placement(placement);
    if (!g_remote_panels.emplace(owner_hwnd, panel).second) return false;
    registered = true;
    panel->flyout = flyout;
    flyout.ShowAt(anchor, opts);
    if (!panel->flyout) return true;  // A reentrant close already settled it.
    if (flyout.IsOpen()) {
      panel->presented = true;
      return true;
    }
  } catch (const winrt::hresult_error& e) {
    LogHresult("ShowRemotePanel failed", e.code());
  } catch (...) {
    LogDebug("ShowRemotePanel failed with unknown exception.");
  }

  auto it = g_remote_panels.find(owner_hwnd);
  if (it != g_remote_panels.end() && it->second == panel) {
    ResolveRemotePanel(owner_hwnd, /*ok=*/false, nullptr);
  } else if (panel->overlay) {
    try {
      panel->overlay.Close();
    } catch (const winrt::hresult_error& error) {
      LogHresult("Dispose remote panel overlay failed", error.code());
    }
  }
  return registered;  // Once registered, the result event owns the reply.
}

void UpdateRemotePanel(HWND owner_hwnd, const MdJsonValue& args) {
  auto it = g_remote_panels.find(owner_hwnd);
  if (it == g_remote_panels.end() || !it->second || !args.IsObject()) {
    return;
  }
  std::string session_id = args.GetString("sessionID");
  const auto panel = it->second;
  if (panel->session_id != session_id ||
      panel->token != args.GetString("panelToken")) {
    return;
  }
  try {
    ApplyPanelState(*panel, args);
  } catch (...) {
  }
}

void DismissRemotePanel(HWND owner_hwnd, const MdJsonValue& args) {
  auto it = g_remote_panels.find(owner_hwnd);
  if (it == g_remote_panels.end() || !it->second) {
    return;
  }
  if (it->second->session_id != args.GetString("sessionID") ||
      it->second->token != args.GetString("panelToken")) {
    return;
  }
  ResolveRemotePanel(owner_hwnd, /*ok=*/true, nullptr);
}

void CloseRemotePanel(HWND owner_hwnd) {
  if (HasActiveRemotePanel(owner_hwnd)) {
    ResolveRemotePanel(owner_hwnd, /*ok=*/true, nullptr);
  }
}

bool HasActiveRemotePanel(HWND owner_hwnd) {
  auto it = g_remote_panels.find(owner_hwnd);
  return it != g_remote_panels.end() && it->second != nullptr;
}

size_t GetActiveRemotePanelCount() {
  return g_remote_panels.size();
}

bool ShowSessionFormSheet(HWND owner_hwnd, const MdJsonValue& state) {
  if (!owner_hwnd || !IsWindow(owner_hwnd) || !state.IsObject()) {
    return false;
  }
  std::string token = state.GetString("sheet");
  if (token.empty()) {
    return false;
  }

  std::string remote_sid = state.GetString("remoteSessionID");
  if (!remote_sid.empty() && !CanShowRemoteFormSheet(owner_hwnd, remote_sid)) {
    return false;
  }
  if (IsWindowModalAlertOpen(owner_hwnd)) {
    return false;
  }
  if (!EnsureSessionSheetWindowClass()) {
    return false;
  }

  // Replace any previous sheet on this exact session window only.
  if (IsWindowSessionSheetOpen(owner_hwnd)) {
    CloseAndDestroySessionSheet(owner_hwnd, /*emit_closed=*/true,
                                /*restore_foreground=*/false,
                                /*notify_chrome_modal_end=*/false);
  }
  CloseRemotePanel(owner_hwnd);
  if (!IsWindowEnabled(owner_hwnd)) return false;

  auto inst = std::make_shared<SessionSheetInstance>();
  inst->owner_hwnd = owner_hwnd;
  inst->token = token;
  inst->has_remote_session_id = !remote_sid.empty();
  inst->remote_session_id = remote_sid;
  inst->logical_w =
      std::clamp(static_cast<int>(state.GetInt("width", 420)), 340, 560);
  inst->logical_h = 240;

  DWORD style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_CLIPCHILDREN;
  DWORD ex_style = WS_EX_DLGMODALFRAME;
  UINT dpi = QueryPanelDpi(owner_hwnd);
  RECT win_rc{};
  ComputeCenteredDialogRect(owner_hwnd, inst->logical_w, inst->logical_h, style,
                            ex_style, dpi, &win_rc);

  std::wstring caption = Utf8ToWide(state.GetString("title"));
  HWND hwnd = CreateWindowExW(ex_style, kSessionSheetWindowClass,
                              caption.c_str(), style, win_rc.left, win_rc.top,
                              win_rc.right - win_rc.left,
                              win_rc.bottom - win_rc.top, owner_hwnd, nullptr,
                              GetDllModule(), nullptr);
  if (!hwnd) {
    return false;
  }

  inst->sheet_hwnd = hwnd;
  UINT actual_dpi = QueryPanelDpi(hwnd);
  if (actual_dpi != dpi) {
    dpi = actual_dpi;
    ComputeCenteredDialogRect(owner_hwnd, inst->logical_w, inst->logical_h,
                              style, ex_style, dpi, &win_rc);
    SetWindowPos(hwnd, nullptr, win_rc.left, win_rc.top,
                 win_rc.right - win_rc.left, win_rc.bottom - win_rc.top,
                 SWP_NOZORDER | SWP_NOACTIVATE);
  }

  TryLightWindowTitleBar(hwnd);
  CopyWindowIcons(hwnd, owner_hwnd);

  try {
    winrt::Microsoft::UI::WindowId win_id =
        winrt::Microsoft::UI::GetWindowIdFromWindow(hwnd);
    inst->source = MUXH::DesktopWindowXamlSource();
    auto source = inst->source;
    source.Initialize(win_id);

    MUXC::Grid wrapper;
    wrapper.RequestedTheme(MUX::ElementTheme::Light);
    wrapper.Background(Brush(kColorWhite));
    wrapper.Padding(MUX::Thickness{22, 18, 22, 18});

    MUXC::RowDefinition r0;
    r0.Height(MUX::GridLengthHelper::Auto());
    MUXC::RowDefinition r1;
    r1.Height(MUX::GridLengthHelper::Auto());
    MUXC::RowDefinition r2;
    r2.Height(MUX::GridLength{1.0, MUX::GridUnitType::Star});
    MUXC::RowDefinition r3;
    r3.Height(MUX::GridLengthHelper::Auto());
    MUXC::RowDefinition r4;
    r4.Height(MUX::GridLengthHelper::Auto());
    wrapper.RowDefinitions().Append(r0);
    wrapper.RowDefinitions().Append(r1);
    wrapper.RowDefinitions().Append(r2);
    wrapper.RowDefinitions().Append(r3);
    wrapper.RowDefinitions().Append(r4);

    auto title_tb = MakePanelText("", 16.0, kWeightSemiBold, kColorTextPrimary,
                                  true);
    title_tb.Margin(MUX::Thickness{0, 0, 0, 10});
    MUXC::Grid::SetRow(title_tb, 0);
    wrapper.Children().Append(title_tb);

    auto msg_tb = MakePanelText("", 13.0, kWeightNormal, kColorTextSecondary,
                                true);
    msg_tb.Margin(MUX::Thickness{0, 0, 0, 10});
    msg_tb.Visibility(MUX::Visibility::Collapsed);
    MUXC::Grid::SetRow(msg_tb, 1);
    wrapper.Children().Append(msg_tb);

    MUXC::ScrollViewer body_scroll;
    body_scroll.MaxHeight(400.0);
    body_scroll.VerticalScrollBarVisibility(MUXC::ScrollBarVisibility::Auto);
    body_scroll.HorizontalScrollBarVisibility(
        MUXC::ScrollBarVisibility::Disabled);
    MUXC::StackPanel groups_host;
    groups_host.Spacing(12.0);
    body_scroll.Content(groups_host);
    MUXC::Grid::SetRow(body_scroll, 2);
    wrapper.Children().Append(body_scroll);

    auto err_tb =
        MakePanelText("", 12.0, kWeightNormal, kColorErrorText, true);
    err_tb.Margin(MUX::Thickness{0, 10, 0, 0});
    err_tb.Visibility(MUX::Visibility::Collapsed);
    MUXC::Grid::SetRow(err_tb, 3);
    wrapper.Children().Append(err_tb);

    MUXC::Grid buttons_row;
    buttons_row.Margin(MUX::Thickness{0, 16, 0, 0});
    MUXC::ColumnDefinition bc0;
    bc0.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
    MUXC::ColumnDefinition bc1;
    bc1.Width(MUX::GridLengthHelper::Auto());
    buttons_row.ColumnDefinitions().Append(bc0);
    buttons_row.ColumnDefinitions().Append(bc1);
    MUXC::Grid::SetRow(buttons_row, 4);
    wrapper.Children().Append(buttons_row);

    wrapper.PreviewKeyDown(
        [owner_hwnd, weak = inst->weak_from_this()](
            winrt::Windows::Foundation::IInspectable const&,
            MUXI::KeyRoutedEventArgs const& args) {
          if (args.Key() != WSys::VirtualKey::Escape) {
            return;
          }
          auto s = weak.lock();
          if (!s || s->token.empty()) {
            return;
          }
          if (!s->cancel_btn_id.empty()) {
            args.Handled(true);
            if (s->cancel_btn_enabled) {
              EmitSessionSheetEvent(owner_hwnd, s->token, s->cancel_btn_id,
                                    BuildSessionSheetFieldsJson(*s));
            }
          }
        });

    inst->wrapper = wrapper;
    inst->title_text = title_tb;
    inst->message_text = msg_tb;
    inst->body_scroll = body_scroll;
    inst->groups_host = groups_host;
    inst->error_text = err_tb;
    inst->buttons_row = buttons_row;

    inst->loaded_revoker = wrapper.Loaded(
        winrt::auto_revoke,
        [weak = inst->weak_from_this()](
            winrt::Windows::Foundation::IInspectable const&,
            MUX::RoutedEventArgs const&) {
          if (auto sheet = weak.lock(); sheet && !sheet->token.empty() &&
              sheet->host_disabled) {
            FocusSessionSheetInitialControl(*sheet);
          }
        });

    inst->focus_revoker = source.TakeFocusRequested(
        winrt::auto_revoke,
        [weak = inst->weak_from_this()](MUXH::DesktopWindowXamlSource const& src,
           MUXH::DesktopWindowXamlSourceTakeFocusRequestedEventArgs const&
               args) {
          auto sheet = weak.lock();
          if (!sheet || sheet->token.empty()) return;
          try {
            auto reason = args.Request().Reason();
            auto next =
                (reason == MUXH::XamlSourceFocusNavigationReason::Last ||
                 reason == MUXH::XamlSourceFocusNavigationReason::Left ||
                 reason == MUXH::XamlSourceFocusNavigationReason::Up)
                    ? MUXH::XamlSourceFocusNavigationReason::Last
                    : MUXH::XamlSourceFocusNavigationReason::First;
            MUXH::XamlSourceFocusNavigationRequest wrap(next);
            src.NavigateFocus(wrap);
          } catch (...) {
          }
        });

    RebuildSessionSheetContent(*inst, state);

    source.Content(wrapper);
    auto bridge = source.SiteBridge();
    if (bridge) {
      inst->island_hwnd =
          winrt::Microsoft::UI::GetWindowFromWindowId(bridge.WindowId());
    }
    if (!IsWindow(inst->island_hwnd)) {
      CloseSessionSheetVisual(*inst);
      return false;
    }
    ResizeSessionSheetToContent(*inst);

    RECT crc{};
    GetClientRect(hwnd, &crc);
    bridge.MoveAndResize(winrt::Windows::Graphics::RectInt32{
        0, 0, std::max(0, static_cast<int>(crc.right - crc.left)),
        std::max(0, static_cast<int>(crc.bottom - crc.top))});
    bridge.Show();

    if (!IsWindow(hwnd) || !IsWindowEnabled(owner_hwnd) ||
        !IsRemoteChromePanelsEnabled(owner_hwnd) ||
        (!remote_sid.empty() && !CanShowRemoteFormSheet(owner_hwnd, remote_sid)) ||
        IsWindowModalAlertOpen(owner_hwnd) ||
        !g_session_sheets.emplace(owner_hwnd, inst).second) {
      CloseSessionSheetVisual(*inst);
      return false;
    }
    inst->host_disabled = true;
    EnableWindow(owner_hwnd, FALSE);
    if (inst->token.empty()) return true;
    OnRemoteChromeModalChanged(owner_hwnd, /*modal_open=*/true);

    if (!inst->token.empty()) ShowWindow(hwnd, SW_SHOW);
    if (!inst->token.empty()) SetForegroundWindow(hwnd);
    if (!inst->token.empty()) FocusSessionSheetInitialControl(*inst);
    return true;
  } catch (const winrt::hresult_error& e) {
    LogHresult("ShowSessionFormSheet failed", e.code());
  } catch (...) {
    LogDebug("ShowSessionFormSheet failed with unknown exception.");
  }

  if (inst->token.empty()) return true;
  if (FindSessionSheetByOwner(owner_hwnd) == inst) {
    CloseAndDestroySessionSheet(owner_hwnd, /*emit_closed=*/false,
                                /*restore_foreground=*/true,
                                /*notify_chrome_modal_end=*/true);
  } else {
    CloseSessionSheetVisual(*inst);
  }
  return false;
}

void UpdateSessionFormSheet(HWND owner_hwnd, const MdJsonValue& state) {
  auto s = FindSessionSheetByOwner(owner_hwnd);
  if (!s || s->building || !state.IsObject()) {
    return;
  }
  std::string token = state.GetString("sheet");
  if (token.empty() || s->token != token) {
    return;
  }
  try {
    RebuildSessionSheetContent(*s, state);
    ResizeSessionSheetToContent(*s);
  } catch (...) {
  }
}

bool CloseSessionFormSheet(HWND owner_hwnd, const MdJsonValue& args) {
  auto s = FindSessionSheetByOwner(owner_hwnd);
  if (!s) {
    return true;
  }
  std::string token = args.IsObject() ? args.GetString("sheet") : std::string{};
  if (token.empty()) return false;
  if (s->token != token) return true;
  CloseAndDestroySessionSheet(owner_hwnd, /*emit_closed=*/false,
                              /*restore_foreground=*/true,
                              /*notify_chrome_modal_end=*/true);
  return true;
}

bool DismissSessionFormSheet(HWND owner_hwnd, bool restore_focus, bool remote_only) {
  auto s = FindSessionSheetByOwner(owner_hwnd);
  if (!s || (remote_only && !s->has_remote_session_id)) {
    return false;
  }
  CloseAndDestroySessionSheet(owner_hwnd, /*emit_closed=*/true,
                              /*restore_foreground=*/restore_focus,
                              /*notify_chrome_modal_end=*/restore_focus);
  return true;
}

bool IsWindowSessionSheetOpen(HWND owner_hwnd) {
  return FindSessionSheetByOwner(owner_hwnd) != nullptr;
}

bool HasAnySessionSheet() {
  return !g_session_sheets.empty();
}

size_t GetSessionSheetCount() {
  return g_session_sheets.size();
}

void CleanupWindowRemotePanels(HWND owner_hwnd) {
  if (!owner_hwnd) {
    return;
  }
  CloseRemotePanel(owner_hwnd);
  if (IsWindowSessionSheetOpen(owner_hwnd)) {
    CloseAndDestroySessionSheet(owner_hwnd, /*emit_closed=*/true,
                                /*restore_foreground=*/false,
                                /*notify_chrome_modal_end=*/false);
  }
}

void ShutdownRemotePanels() {
  std::vector<HWND> panel_owners;
  panel_owners.reserve(g_remote_panels.size());
  for (const auto& kv : g_remote_panels) {
    panel_owners.push_back(kv.first);
  }
  for (HWND owner : panel_owners) {
    ResolveRemotePanel(owner, /*ok=*/true, nullptr);
  }
  g_remote_panels.clear();

  std::vector<HWND> sheet_owners;
  sheet_owners.reserve(g_session_sheets.size());
  for (const auto& kv : g_session_sheets) {
    sheet_owners.push_back(kv.first);
  }
  for (HWND owner : sheet_owners) {
    CloseAndDestroySessionSheet(owner, /*emit_closed=*/false,
                                /*restore_foreground=*/false,
                                /*notify_chrome_modal_end=*/false);
  }
  g_session_sheets.clear();
}

}  // namespace md_winui_internal
