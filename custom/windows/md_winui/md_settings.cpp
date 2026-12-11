#include "pch.h"

#include "md_json.h"
#include "md_symbols.h"
#include "md_winui_internal.h"
#include "resource.h"

#include <algorithm>

namespace md_winui_internal {
namespace {

namespace MUXH = winrt::Microsoft::UI::Xaml::Hosting;
namespace MUXM = winrt::Microsoft::UI::Xaml::Markup;

constexpr wchar_t kSettingsWindowClass[] = L"MyDeskWinuiSettingsWindow";
constexpr int kSettingsLogicalWidth = 680;
constexpr int kSettingsLogicalHeight = 560;

// UU Windows 4.50 settings dialog specific palette (shared tokens in
// md_winui_internal.h).
constexpr WUI::Color kColorLockBannerBg{0x14, 0x3A, 0x7B, 0xFC};
constexpr WUI::Color kColorLockBannerBorder{0x2E, 0x3A, 0x7B, 0xFC};
constexpr WUI::Color kColorSecBtnBg{255, 0xFF, 0xFF, 0xFF};
constexpr WUI::Color kColorSecBtnHover{255, 0xF2, 0xF4, 0xF7};
constexpr WUI::Color kColorSecBtnPressed{255, 0xE4, 0xE8, 0xEE};
constexpr WUI::Color kColorSecBtnBorder{255, 0xD0, 0xD4, 0xDC};
constexpr WUI::Color kColorTabHover{255, 0xF4, 0xF7, 0xFA};
constexpr WUI::Color kColorKeycapBg{255, 0xF2, 0xF4, 0xF7};
constexpr WUI::Color kColorKeycapBorder{255, 0xD5, 0xDA, 0xE2};
constexpr WUI::Color kColorStatusOk{255, 0x2E, 0x9F, 0x5B};
constexpr WUI::Color kColorStatusWarn{255, 0xE0, 0x8A, 0x1E};

using GetDpiForWindowFn = UINT(WINAPI*)(HWND);
using AdjustWindowRectExForDpiFn = BOOL(WINAPI*)(LPRECT, DWORD, BOOL, DWORD, UINT);
using DwmSetWindowAttributeFn = HRESULT(WINAPI*)(HWND, DWORD, LPCVOID, DWORD);

struct PersistentField {
  std::string rev;
  bool secure = false;
  MUXC::TextBox text_box{nullptr};
  MUXC::PasswordBox pass_box{nullptr};
};

struct SettingsState {
  bool class_registered = false;
  bool open = false;
  bool building = false;
  bool shutting_down = false;
  bool hidden_for_modal = false;
  bool last_main_blocked = false;

  HWND hwnd = nullptr;
  HWND island_hwnd = nullptr;

  MUXH::DesktopWindowXamlSource source{nullptr};
  MUXH::DesktopWindowXamlSource::TakeFocusRequested_revoker focus_revoker;

  MUXC::Grid root{nullptr};
  MUXC::StackPanel tabs_host{nullptr};
  MUXC::ScrollViewer scroll{nullptr};
  MUXC::StackPanel groups_host{nullptr};
  winrt::weak_ref<MUXC::Button> proxy_button;

  std::string active_tab;
  std::string last_title;
  MdJsonValue last_state;
  std::unordered_map<std::string, PersistentField> fields;
};

SettingsState g_settings;

struct BuildingScope {
  bool prev = false;
  BuildingScope() : prev(g_settings.building) { g_settings.building = true; }
  ~BuildingScope() { g_settings.building = prev; }
};

UINT QueryWindowDpi(HWND hwnd) {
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

void AdjustRectForDpi(RECT* rc, DWORD style, DWORD ex_style, UINT dpi) {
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

void TryStyleTitleBarLight(HWND hwnd) {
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
  // DWMWA_USE_IMMERSIVE_DARK_MODE (20) = FALSE (keep light caption bar).
  BOOL dark = FALSE;
  set_attr(hwnd, 20, &dark, sizeof(dark));
  // Win11 22000+: DWMWA_CAPTION_COLOR (35) = #FFFFFF, DWMWA_TEXT_COLOR (36) = #262626.
  // Silently ignored on Windows 10.
  if (MdWindowsBuild() < 22000) return;
  DWORD caption_bg = 0x00FFFFFF;
  DWORD caption_fg = 0x00262626;
  set_attr(hwnd, 35, &caption_bg, sizeof(caption_bg));
  set_attr(hwnd, 36, &caption_fg, sizeof(caption_fg));
}

void CopyOwnerWindowIcons(HWND settings_hwnd, HWND owner_hwnd) {
  if (!settings_hwnd || !owner_hwnd) {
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
    SendMessageW(settings_hwnd, WM_SETICON, ICON_SMALL,
                 reinterpret_cast<LPARAM>(small_icon));
  }
  if (big_icon) {
    SendMessageW(settings_hwnd, WM_SETICON, ICON_BIG,
                 reinterpret_cast<LPARAM>(big_icon));
  }
}

bool LayoutSettingsIsland(HWND hwnd) {
  if (!hwnd || !g_settings.source) {
    return false;
  }
  try {
    RECT rc{};
    if (!GetClientRect(hwnd, &rc)) {
      return false;
    }
    int w = std::max(0, static_cast<int>(rc.right - rc.left));
    int h = std::max(0, static_cast<int>(rc.bottom - rc.top));
    auto bridge = g_settings.source.SiteBridge();
    if (bridge) {
      bridge.MoveAndResize(winrt::Windows::Graphics::RectInt32{0, 0, w, h});
      bridge.Show();
      return true;
    }
  } catch (const winrt::hresult_error& e) {
    LogHresult("LayoutSettingsIsland failed", e.code());
  } catch (...) {
  }
  return false;
}

bool IsHwndOrChild(HWND parent, HWND target) {
  if (!parent || !target) {
    return false;
  }
  return parent == target || IsChild(parent, target) != FALSE;
}

void ComputeCenteredWindowRect(HWND owner,
                               DWORD style,
                               DWORD ex_style,
                               UINT dpi,
                               RECT* out_rect) {
  int client_w = MulDiv(kSettingsLogicalWidth, static_cast<int>(dpi), 96);
  int client_h = MulDiv(kSettingsLogicalHeight, static_cast<int>(dpi), 96);
  RECT adj{0, 0, client_w, client_h};
  AdjustRectForDpi(&adj, style, ex_style, dpi);
  int win_w = adj.right - adj.left;
  int win_h = adj.bottom - adj.top;

  HMONITOR mon =
      (owner && IsWindow(owner))
          ? MonitorFromWindow(owner, MONITOR_DEFAULTTONEAREST)
          : MonitorFromPoint(POINT{0, 0}, MONITOR_DEFAULTTOPRIMARY);
  MONITORINFO mi{};
  mi.cbSize = sizeof(mi);
  RECT work{0, 0, 1920, 1080};
  if (mon && GetMonitorInfoW(mon, &mi)) {
    work = mi.rcWork;
  }

  int work_w = std::max(320, static_cast<int>(work.right - work.left));
  int work_h = std::max(240, static_cast<int>(work.bottom - work.top));
  win_w = std::min(win_w, std::max(320, work_w - 24));
  win_h = std::min(win_h, std::max(240, work_h - 24));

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

MUXC::TextBlock MakeText(std::string_view text,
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

MUXC::FontIcon MakeIcon(std::string_view sf_symbol,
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

WUI::Color StatusColor(std::string_view name) {
  if (name == "ok") return kColorStatusOk;
  if (name == "warn") return kColorStatusWarn;
  if (name == "error") return kColorDanger;
  return kColorTextMuted;
}

MUXC::Border MakeDivider(double inset_h) {
  MUXC::Border line;
  line.Height(1.0);
  line.Background(Brush(kColorDivider));
  line.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
  line.Margin(MUX::Thickness{inset_h, 0, inset_h, 0});
  return line;
}

MUXC::Border MakeBadge(std::string_view text) {
  MUXC::Border chip;
  chip.Background(Brush(kColorAccentSoft));
  chip.CornerRadius(UniformRadius(4.0));
  chip.Padding(MUX::Thickness{6, 2, 6, 2});
  chip.VerticalAlignment(MUX::VerticalAlignment::Center);
  chip.Child(MakeText(text, 11.0, kWeightNormal, kColorAccent));
  return chip;
}

MUXC::Border MakeKeycap(std::string_view key) {
  MUXC::Border cap;
  cap.Background(Brush(kColorKeycapBg));
  cap.BorderBrush(Brush(kColorKeycapBorder));
  cap.BorderThickness(MUX::Thickness{1, 1, 1, 2});
  cap.CornerRadius(UniformRadius(4.0));
  cap.Padding(MUX::Thickness{7, 2, 7, 2});
  cap.MinWidth(24.0);
  cap.VerticalAlignment(MUX::VerticalAlignment::Center);
  auto tb = MakeText(key, 12.0, kWeightNormal, kColorTextPrimary);
  tb.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  cap.Child(tb);
  return cap;
}

void StyleSecondaryButton(MUXC::Button const& btn) {
  btn.Background(Brush(kColorSecBtnBg));
  btn.Foreground(Brush(kColorTextPrimary));
  btn.BorderBrush(Brush(kColorSecBtnBorder));
  btn.BorderThickness(MUX::Thickness{1, 1, 1, 1});
  auto res = btn.Resources();
  res.Insert(winrt::box_value(L"ButtonBackgroundPointerOver"),
             Brush(kColorSecBtnHover));
  res.Insert(winrt::box_value(L"ButtonBackgroundPressed"),
             Brush(kColorSecBtnPressed));
  res.Insert(winrt::box_value(L"ButtonForegroundPointerOver"),
             Brush(kColorTextPrimary));
  res.Insert(winrt::box_value(L"ButtonForegroundPressed"),
             Brush(kColorTextPrimary));
  res.Insert(winrt::box_value(L"ButtonBorderBrushPointerOver"),
             Brush(kColorSecBtnBorder));
  res.Insert(winrt::box_value(L"ButtonBorderBrushPressed"),
             Brush(kColorSecBtnBorder));
  res.Insert(winrt::box_value(L"ButtonBackgroundDisabled"),
             Brush(kColorCardBg));
  res.Insert(winrt::box_value(L"ButtonForegroundDisabled"),
             Brush(kColorActionDisabled));
  res.Insert(winrt::box_value(L"ButtonBorderBrushDisabled"),
             Brush(kColorCardBorder));
}

void StylePrimaryButton(MUXC::Button const& btn) {
  StyleFlatButton(btn, kColorAccent, kColorAccentHover, kColorAccentPressed,
                  kColorWhite, kColorWhite, kColorWhite);
  auto res = btn.Resources();
  res.Insert(winrt::box_value(L"ButtonBackgroundDisabled"),
             Brush(kColorAccentSoft));
  res.Insert(winrt::box_value(L"ButtonForegroundDisabled"), Brush(kColorWhite));
}

void StyleToggleSwitch(MUXC::ToggleSwitch const& sw) {
  auto res = sw.Resources();
  res.Insert(winrt::box_value(L"ToggleSwitchFillOn"), Brush(kColorAccent));
  res.Insert(winrt::box_value(L"ToggleSwitchFillOnPointerOver"),
             Brush(kColorAccentHover));
  res.Insert(winrt::box_value(L"ToggleSwitchFillOnPressed"),
             Brush(kColorAccentPressed));
}

std::string BuildFieldsEventValue() {
  std::string json = "{\"fields\":{";
  bool first = true;
  for (const auto& kv : g_settings.fields) {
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

MUXC::Button MakeActionButton(const MdJsonValue& spec, bool locked) {
  std::string id = spec.GetString("id");
  std::string label = spec.GetString("label");
  std::string symbol = spec.GetString("symbol");
  bool primary = spec.GetBool("primary", false);
  bool enabled = !locked && spec.GetBool("enabled", true);

  MUXC::Button btn;
  btn.CornerRadius(UniformRadius(4.0));
  btn.VerticalAlignment(MUX::VerticalAlignment::Center);
  btn.IsEnabled(enabled);
  if (id == "proxy" ||
      (id.rfind("nativeNetwork:", 0) == 0 &&
       id.compare(id.rfind(':') + 1, std::string::npos, "proxy") == 0)) {
    g_settings.proxy_button = winrt::make_weak(btn);
  }

  if (!symbol.empty()) {
    btn.Width(28.0);
    btn.Height(28.0);
    btn.Padding(MUX::Thickness{0, 0, 0, 0});
    StyleFlatButton(btn, kColorTransparent, kColorHover, kColorPressed,
                    kColorTextSecondary, kColorTextPrimary, kColorTextPrimary);
    btn.Content(MakeIcon(symbol, 13.0,
                         enabled ? kColorTextSecondary : kColorActionDisabled));
    SetTooltipIfNonEmpty(btn, label);
  } else {
    btn.MinHeight(30.0);
    btn.Padding(MUX::Thickness{14, 4, 14, 4});
    btn.Content(MakeText(label, 13.0, kWeightNormal,
                         primary ? kColorWhite : kColorTextPrimary));
    if (primary) {
      StylePrimaryButton(btn);
    } else {
      StyleSecondaryButton(btn);
    }
  }

  btn.Click([id](winrt::Windows::Foundation::IInspectable const&,
                 MUX::RoutedEventArgs const&) {
    try {
      if (g_settings.building || !g_settings.open || id.empty()) {
        return;
      }
      EmitSettingsEvent(id, BuildFieldsEventValue());
    } catch (...) {
    }
  });
  return btn;
}

void AppendButtons(MUXC::StackPanel const& host,
                   const MdJsonValue* buttons_arr,
                   bool locked) {
  if (!buttons_arr || !buttons_arr->IsArray()) {
    return;
  }
  for (const auto& spec : buttons_arr->array_val) {
    if (!spec.IsObject()) {
      continue;
    }
    host.Children().Append(MakeActionButton(spec, locked));
  }
}

void DetachFieldControl(MUX::FrameworkElement const& elem) {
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

MUX::UIElement BuildFieldRow(const MdJsonValue& row, bool locked) {
  std::string id = row.GetString("id");
  std::string label = row.GetString("label");
  std::string placeholder = row.GetString("placeholder");
  std::string value = row.GetString("value");
  std::string rev = row.GetString("rev");
  bool secure = row.GetBool("secure", false);
  bool enabled = !locked && row.GetBool("enabled", true);

  MUXC::Grid grid;
  grid.Padding(MUX::Thickness{16, 10, 16, 10});
  grid.MinHeight(50.0);

  if (!label.empty()) {
    MUXC::ColumnDefinition c0;
    c0.Width(MUX::GridLength{116.0, MUX::GridUnitType::Pixel});
    MUXC::ColumnDefinition c1;
    c1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
    grid.ColumnDefinitions().Append(c0);
    grid.ColumnDefinitions().Append(c1);

    auto lbl = MakeText(label, 13.5, kWeightMedium, kColorTextPrimary, true);
    lbl.VerticalAlignment(MUX::VerticalAlignment::Center);
    lbl.Margin(MUX::Thickness{0, 0, 12, 0});
    MUXC::Grid::SetColumn(lbl, 0);
    grid.Children().Append(lbl);
  }

  auto it = g_settings.fields.find(id);
  bool need_create = (it == g_settings.fields.end()) ||
                     (it->second.secure != secure) ||
                     (secure ? !it->second.pass_box : !it->second.text_box);
  if (need_create) {
    PersistentField entry;
    entry.rev = rev;
    entry.secure = secure;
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
      entry.text_box = tb;
    }
    it = g_settings.fields.insert_or_assign(id, std::move(entry)).first;
  } else if (it->second.rev != rev) {
    it->second.rev = rev;
    if (secure && it->second.pass_box) {
      it->second.pass_box.Password(Utf8ToWide(value));
    } else if (!secure && it->second.text_box) {
      it->second.text_box.Text(Utf8ToWide(value));
    }
  }

  MUX::FrameworkElement control{nullptr};
  if (secure) {
    auto pb = it->second.pass_box;
    DetachFieldControl(pb);
    pb.PlaceholderText(Utf8ToWide(placeholder));
    pb.IsEnabled(enabled);
    control = pb;
  } else {
    auto tb = it->second.text_box;
    DetachFieldControl(tb);
    tb.PlaceholderText(Utf8ToWide(placeholder));
    tb.IsEnabled(enabled);
    control = tb;
  }

  if (!label.empty()) {
    MUXC::Grid::SetColumn(control, 1);
  }
  grid.Children().Append(control);
  return grid;
}

MUX::UIElement BuildInfoRow(const MdJsonValue& row, bool locked) {
  MUXC::Grid grid;
  grid.Padding(MUX::Thickness{16, 12, 16, 12});
  grid.MinHeight(46.0);

  MUXC::ColumnDefinition c0;
  c0.Width(MUX::GridLength{104.0, MUX::GridUnitType::Pixel});
  MUXC::ColumnDefinition c1;
  c1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  MUXC::ColumnDefinition c2;
  c2.Width(MUX::GridLengthHelper::Auto());
  grid.ColumnDefinitions().Append(c0);
  grid.ColumnDefinitions().Append(c1);
  grid.ColumnDefinitions().Append(c2);

  auto lbl =
      MakeText(row.GetString("label"), 13.0, kWeightNormal, kColorTextMuted, true);
  lbl.VerticalAlignment(MUX::VerticalAlignment::Center);
  lbl.Margin(MUX::Thickness{0, 0, 12, 0});
  MUXC::Grid::SetColumn(lbl, 0);
  grid.Children().Append(lbl);

  WUI::Color val_color = (row.GetString("color") == "online")
                             ? kColorOnlineChipText
                             : kColorTextPrimary;
  auto val = MakeText(row.GetString("value"), 13.0, kWeightNormal, val_color, true);
  val.IsTextSelectionEnabled(true);
  val.VerticalAlignment(MUX::VerticalAlignment::Center);
  MUXC::Grid::SetColumn(val, 1);
  grid.Children().Append(val);

  if (const MdJsonValue* btns = row.Find("buttons");
      btns && btns->IsArray() && !btns->array_val.empty()) {
    MUXC::StackPanel right;
    right.Orientation(MUXC::Orientation::Horizontal);
    right.Spacing(8.0);
    right.Margin(MUX::Thickness{12, 0, 0, 0});
    right.VerticalAlignment(MUX::VerticalAlignment::Center);
    AppendButtons(right, btns, locked);
    MUXC::Grid::SetColumn(right, 2);
    grid.Children().Append(right);
  }
  return grid;
}

MUX::UIElement BuildStandardRow(const MdJsonValue& row, bool locked) {
  std::string kind = row.GetString("t");
  std::string id = row.GetString("id");
  std::string title = row.GetString("title");
  std::string desc = row.GetString("desc");
  std::string symbol = row.GetString("symbol");
  std::string symbol_color = row.GetString("symbolColor");
  std::string badge = row.GetString("badge");
  bool muted = row.GetBool("muted", false);

  MUXC::Grid grid;
  grid.Padding(MUX::Thickness{16, 12, 16, 12});
  grid.MinHeight(50.0);

  MUXC::ColumnDefinition c0;
  c0.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  MUXC::ColumnDefinition c1;
  c1.Width(MUX::GridLengthHelper::Auto());
  grid.ColumnDefinitions().Append(c0);
  grid.ColumnDefinitions().Append(c1);

  // Left: optional leading status icon + title/description stack.
  MUXC::StackPanel text_stack;
  text_stack.Spacing(3.0);
  text_stack.VerticalAlignment(MUX::VerticalAlignment::Center);
  text_stack.Margin(MUX::Thickness{0, 0, 16, 0});

  if (!title.empty()) {
    auto title_tb = MakeText(
        title, 14.0, kWeightMedium,
        muted ? kColorTextMuted : kColorTextPrimary, true);
    text_stack.Children().Append(title_tb);
  }
  if (!desc.empty()) {
    auto desc_tb = MakeText(desc, 12.0, kWeightNormal, kColorTextMuted, true);
    if (kind == "button") {
      desc_tb.IsTextSelectionEnabled(true);
    }
    text_stack.Children().Append(desc_tb);
  }

  if (!symbol.empty()) {
    MUXC::Grid left_with_icon;
    MUXC::ColumnDefinition ic0;
    ic0.Width(MUX::GridLengthHelper::Auto());
    MUXC::ColumnDefinition ic1;
    ic1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
    left_with_icon.ColumnDefinitions().Append(ic0);
    left_with_icon.ColumnDefinitions().Append(ic1);

    auto icon = MakeIcon(symbol, 16.0, StatusColor(symbol_color));
    icon.VerticalAlignment(MUX::VerticalAlignment::Top);
    icon.Margin(MUX::Thickness{0, 2, 10, 0});
    MUXC::Grid::SetColumn(icon, 0);
    MUXC::Grid::SetColumn(text_stack, 1);
    left_with_icon.Children().Append(icon);
    left_with_icon.Children().Append(text_stack);
    MUXC::Grid::SetColumn(left_with_icon, 0);
    grid.Children().Append(left_with_icon);
  } else {
    MUXC::Grid::SetColumn(text_stack, 0);
    grid.Children().Append(text_stack);
  }

  // Right: trailing controls.
  MUXC::StackPanel trailing;
  trailing.Orientation(MUXC::Orientation::Horizontal);
  trailing.Spacing(8.0);
  trailing.VerticalAlignment(MUX::VerticalAlignment::Center);

  if (!badge.empty()) {
    trailing.Children().Append(MakeBadge(badge));
  }

  if (kind == "toggle") {
    AppendButtons(trailing, row.Find("buttons"), locked);
    bool enabled = !locked && row.GetBool("enabled", true);
    bool value = row.GetBool("value", false);

    MUXC::ToggleSwitch sw;
    sw.OnContent(winrt::box_value(L""));
    sw.OffContent(winrt::box_value(L""));
    sw.MinWidth(0.0);
    sw.Padding(MUX::Thickness{0, 0, 0, 0});
    sw.VerticalAlignment(MUX::VerticalAlignment::Center);
    StyleToggleSwitch(sw);
    sw.IsEnabled(enabled);
    sw.IsOn(value);
    sw.Toggled([id](winrt::Windows::Foundation::IInspectable const& sender,
                    MUX::RoutedEventArgs const&) {
      try {
        if (g_settings.building || !g_settings.open || id.empty()) {
          return;
        }
        if (auto ts = sender.try_as<MUXC::ToggleSwitch>()) {
          EmitSettingsEvent(id, ts.IsOn() ? "true" : "false");
        }
      } catch (...) {
      }
    });
    trailing.Children().Append(sw);
  } else if (kind == "select") {
    MUXC::ComboBox cb;
    cb.MinWidth(180.0);
    cb.MaxWidth(260.0);
    cb.Height(32.0);
    cb.FontFamily(UiFont());
    cb.FontSize(13.0);
    cb.Foreground(Brush(kColorTextPrimary));
    cb.Background(Brush(kColorWhite));
    cb.BorderBrush(Brush(kColorFieldBorder));
    cb.BorderThickness(MUX::Thickness{1, 1, 1, 1});
    cb.CornerRadius(UniformRadius(4.0));
    cb.VerticalAlignment(MUX::VerticalAlignment::Center);
    cb.IsEnabled(!locked && row.GetBool("enabled", true));

    int32_t item_count = 0;
    if (const MdJsonValue* opts = row.Find("options"); opts && opts->IsArray()) {
      for (const auto& opt : opts->array_val) {
        MUXC::ComboBoxItem item;
        item.Content(winrt::box_value(Utf8ToWide(opt.string_val)));
        item.FontFamily(UiFont());
        item.FontSize(13.0);
        item.Foreground(Brush(kColorTextPrimary));
        cb.Items().Append(item);
        ++item_count;
      }
    }
    int32_t initial_idx = static_cast<int32_t>(row.GetInt("index", -1));
    if (initial_idx >= 0 && initial_idx < item_count) {
      cb.SelectedIndex(initial_idx);
    } else {
      initial_idx = -1;
    }

    cb.SelectionChanged(
        [id, initial_idx](winrt::Windows::Foundation::IInspectable const& sender,
                          MUXC::SelectionChangedEventArgs const&) {
          try {
            if (g_settings.building || !g_settings.open || id.empty()) {
              return;
            }
            if (auto box = sender.try_as<MUXC::ComboBox>()) {
              int32_t chosen = box.SelectedIndex();
              // The initial index can undo a General change still in flight.
              if (chosen >= 0 &&
                  (chosen != initial_idx || id == "nativeGeneral:idlePause")) {
                EmitSettingsEvent(id, std::to_string(chosen));
              }
            }
          } catch (...) {
          }
        });
    trailing.Children().Append(cb);
  } else if (kind == "keys") {
    const MdJsonValue* keys = row.Find("keys");
    if (!keys || !keys->IsArray() || keys->array_val.empty()) {
      auto empty_tb =
          MakeText(row.GetString("empty"), 12.0, kWeightNormal, kColorTextMuted);
      empty_tb.VerticalAlignment(MUX::VerticalAlignment::Center);
      empty_tb.Margin(MUX::Thickness{0, 0, 4, 0});
      trailing.Children().Append(empty_tb);
    } else {
      MUXC::StackPanel caps;
      caps.Orientation(MUXC::Orientation::Horizontal);
      caps.Spacing(4.0);
      caps.VerticalAlignment(MUX::VerticalAlignment::Center);
      caps.Margin(MUX::Thickness{0, 0, 4, 0});
      for (const auto& k : keys->array_val) {
        caps.Children().Append(MakeKeycap(k.string_val));
      }
      trailing.Children().Append(caps);
    }
    AppendButtons(trailing, row.Find("buttons"), locked);
  } else {
    AppendButtons(trailing, row.Find("buttons"), locked);
  }

  MUXC::Grid::SetColumn(trailing, 1);
  grid.Children().Append(trailing);
  return grid;
}

MUX::UIElement BuildRow(const MdJsonValue& row, bool locked) {
  std::string kind = row.GetString("t");
  if (kind == "field") {
    return BuildFieldRow(row, locked);
  }
  if (kind == "info") {
    return BuildInfoRow(row, locked);
  }
  return BuildStandardRow(row, locked);
}

MUX::UIElement BuildLockBanner(const MdJsonValue& lock) {
  MUXC::Border banner;
  banner.Background(Brush(kColorLockBannerBg));
  banner.BorderBrush(Brush(kColorLockBannerBorder));
  banner.BorderThickness(MUX::Thickness{1, 1, 1, 1});
  banner.CornerRadius(UniformRadius(4.0));
  banner.Padding(MUX::Thickness{14, 10, 12, 10});

  MUXC::Grid grid;
  MUXC::ColumnDefinition c0;
  c0.Width(MUX::GridLengthHelper::Auto());
  MUXC::ColumnDefinition c1;
  c1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  MUXC::ColumnDefinition c2;
  c2.Width(MUX::GridLengthHelper::Auto());
  grid.ColumnDefinitions().Append(c0);
  grid.ColumnDefinitions().Append(c1);
  grid.ColumnDefinitions().Append(c2);

  auto icon = MakeIcon("lock", 14.0, kColorAccent);
  icon.Margin(MUX::Thickness{0, 0, 10, 0});
  MUXC::Grid::SetColumn(icon, 0);

  auto text =
      MakeText(lock.GetString("text"), 13.0, kWeightNormal, kColorTextPrimary, true);
  text.VerticalAlignment(MUX::VerticalAlignment::Center);
  text.Margin(MUX::Thickness{0, 0, 12, 0});
  MUXC::Grid::SetColumn(text, 1);

  MUXC::Button unlock_btn;
  unlock_btn.MinHeight(30.0);
  unlock_btn.Padding(MUX::Thickness{14, 4, 14, 4});
  unlock_btn.CornerRadius(UniformRadius(4.0));
  unlock_btn.VerticalAlignment(MUX::VerticalAlignment::Center);
  unlock_btn.Content(
      MakeText(lock.GetString("button"), 13.0, kWeightNormal, kColorWhite));
  StylePrimaryButton(unlock_btn);
  std::string unlock_id = lock.GetString("id", "_unlock");
  unlock_btn.Click([unlock_id](winrt::Windows::Foundation::IInspectable const&,
                               MUX::RoutedEventArgs const&) {
    try {
      if (g_settings.building || !g_settings.open) {
        return;
      }
      EmitSettingsEvent(unlock_id, BuildFieldsEventValue());
    } catch (...) {
    }
  });
  MUXC::Grid::SetColumn(unlock_btn, 2);

  grid.Children().Append(icon);
  grid.Children().Append(text);
  grid.Children().Append(unlock_btn);
  banner.Child(grid);
  return banner;
}

MUX::UIElement BuildGroup(const MdJsonValue& group, bool locked, bool native_grant) {
  MUXC::StackPanel container;
  container.Spacing(0.0);

  std::string header = group.GetString("header");
  const MdJsonValue* action = group.Find("action");
  bool has_action = action && action->IsObject() && !action->GetString("id").empty();

  if (!header.empty() || has_action) {
    MUXC::Grid hdr;
    hdr.Margin(MUX::Thickness{2, 0, 2, 6});
    MUXC::ColumnDefinition c0;
    c0.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
    MUXC::ColumnDefinition c1;
    c1.Width(MUX::GridLengthHelper::Auto());
    hdr.ColumnDefinitions().Append(c0);
    hdr.ColumnDefinitions().Append(c1);

    if (!header.empty()) {
      auto h_tb = MakeText(header, 13.0, kWeightNormal, kColorTextSecondary);
      h_tb.VerticalAlignment(MUX::VerticalAlignment::Center);
      MUXC::Grid::SetColumn(h_tb, 0);
      hdr.Children().Append(h_tb);
    }

    if (has_action) {
      std::string action_id = action->GetString("id");
      std::string action_label = action->GetString("label");
      MUXC::Button link;
      link.Padding(MUX::Thickness{6, 2, 6, 2});
      link.CornerRadius(UniformRadius(4.0));
      link.VerticalAlignment(MUX::VerticalAlignment::Center);
      StyleFlatButton(link, kColorTransparent, kColorHover, kColorPressed,
                      kColorAccent, kColorAccentHover, kColorAccentPressed);
      link.Content(MakeText(action_label, 12.5, kWeightNormal, kColorAccent));
      link.Click([action_id](winrt::Windows::Foundation::IInspectable const&,
                             MUX::RoutedEventArgs const&) {
        try {
          if (g_settings.building || !g_settings.open || action_id.empty()) {
            return;
          }
          EmitSettingsEvent(action_id, BuildFieldsEventValue());
        } catch (...) {
        }
      });
      MUXC::Grid::SetColumn(link, 1);
      hdr.Children().Append(link);
    }
    container.Children().Append(hdr);
  }

  bool plain = group.GetBool("plain", false);
  bool has_unlocked_row = false;
  MUXC::StackPanel rows_stack;
  rows_stack.Spacing(0.0);

  if (const MdJsonValue* rows = group.Find("rows"); rows && rows->IsArray()) {
    for (size_t i = 0; i < rows->array_val.size(); ++i) {
      const auto& row = rows->array_val[i];
      if (!row.IsObject()) {
        continue;
      }
      if (i > 0 && !plain) {
        rows_stack.Children().Append(MakeDivider(16.0));
      }
      const bool allow_while_locked = native_grant && row.GetBool("allowWhileLocked");
      has_unlocked_row |= allow_while_locked;
      rows_stack.Children().Append(BuildRow(row, locked && !allow_while_locked));
    }
  }

  MUXC::Border card;
  if (!plain) {
    // UU Windows 4.50 settings card: white bg, R4, 1px kBorderBlackAlpha24.
    card.Background(Brush(kColorWhite));
    card.BorderBrush(Brush(kColorFieldBorder));
    card.BorderThickness(MUX::Thickness{1, 1, 1, 1});
    card.CornerRadius(UniformRadius(4.0));
  }
  if (locked) {
    card.Opacity(0.55);
    card.IsHitTestVisible(has_unlocked_row);
  }
  card.Child(rows_stack);
  container.Children().Append(card);

  std::string footer = group.GetString("footer");
  if (!footer.empty()) {
    auto footer_tb =
        MakeText(footer, 12.0, kWeightNormal, kColorTextMuted, true);
    footer_tb.Margin(MUX::Thickness{4, 6, 4, 0});
    container.Children().Append(footer_tb);
  }

  return container;
}

void RebuildTabs(const MdJsonValue& state, std::string_view active_tab) {
  if (!g_settings.tabs_host) {
    return;
  }
  g_settings.tabs_host.Children().Clear();

  const MdJsonValue* tabs = state.Find("tabs");
  if (!tabs || !tabs->IsArray()) {
    return;
  }

  for (const auto& tab : tabs->array_val) {
    if (!tab.IsObject()) {
      continue;
    }
    std::string id = tab.GetString("id");
    std::string label = tab.GetString("label");
    std::string symbol = tab.GetString("symbol", "gearshape");
    bool selected = (id == active_tab);

    MUXC::Button btn;
    btn.Height(46.0);
    btn.Padding(MUX::Thickness{6, 0, 6, 0});
    btn.CornerRadius(UniformRadius(0.0));
    btn.VerticalContentAlignment(MUX::VerticalAlignment::Stretch);
    btn.Tag(winrt::box_value(winrt::to_hstring(id)));
    StyleFlatButton(btn, kColorTransparent, kColorTabHover, kColorHover,
                    selected ? kColorTextPrimary : kColorTextSecondary,
                    kColorTextPrimary, kColorTextPrimary);

    MUXC::Grid inner;
    MUXC::RowDefinition r0;
    r0.Height(MUX::GridLength{1.0, MUX::GridUnitType::Star});
    MUXC::RowDefinition r1;
    r1.Height(MUX::GridLength{3.0, MUX::GridUnitType::Pixel});
    inner.RowDefinitions().Append(r0);
    inner.RowDefinitions().Append(r1);

    MUXC::StackPanel content;
    content.Orientation(MUXC::Orientation::Horizontal);
    content.Spacing(6.0);
    content.VerticalAlignment(MUX::VerticalAlignment::Center);
    content.Children().Append(
        MakeIcon(symbol, 14.0, selected ? kColorAccent : kColorTextSecondary));
    content.Children().Append(
        MakeText(label, 14.0, kWeightNormal,
                 selected ? kColorTextPrimary : kColorTextSecondary));
    MUXC::Grid::SetRow(content, 0);
    inner.Children().Append(content);

    // UU Windows active tab underline indicator (3px tall, brand blue).
    MUXC::Border indicator;
    indicator.Height(3.0);
    indicator.CornerRadius(UniformRadius(1.5));
    indicator.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
    indicator.Background(Brush(selected ? kColorAccent : kColorTransparent));
    MUXC::Grid::SetRow(indicator, 1);
    inner.Children().Append(indicator);

    btn.Content(inner);
    btn.Click([id](winrt::Windows::Foundation::IInspectable const&,
                   MUX::RoutedEventArgs const&) {
      try {
        if (g_settings.building || !g_settings.open || id.empty() ||
            id == g_settings.active_tab) {
          return;
        }
        std::string quoted = "\"";
        quoted += MdJsonEscape(id);
        quoted.push_back('"');
        EmitSettingsEvent("_tab", quoted);
      } catch (...) {
      }
    });
    g_settings.tabs_host.Children().Append(btn);
  }
}

void UpdateTabSelection(std::string_view previous_tab, std::string_view active_tab) {
  const auto previous = winrt::to_hstring(previous_tab);
  const auto active = winrt::to_hstring(active_tab);
  for (const auto& child : g_settings.tabs_host.Children()) {
    auto btn = child.as<MUXC::Button>();
    const auto id = winrt::unbox_value<winrt::hstring>(btn.Tag());
    if (id != previous && id != active) continue;

    const bool selected = id == active;
    auto foreground = Brush(selected ? kColorTextPrimary : kColorTextSecondary);
    btn.Foreground(foreground);
    auto inner = btn.Content().as<MUXC::Grid>();
    auto content = inner.Children().GetAt(0).as<MUXC::StackPanel>();
    content.Children().GetAt(0).as<MUXC::FontIcon>().Foreground(
        Brush(selected ? kColorAccent : kColorTextSecondary));
    content.Children().GetAt(1).as<MUXC::TextBlock>().Foreground(foreground);
    inner.Children().GetAt(1).as<MUXC::Border>().Background(
        Brush(selected ? kColorAccent : kColorTransparent));
  }
}

void RebuildForm(const MdJsonValue& state, bool reset_scroll) {
  if (!g_settings.groups_host) {
    return;
  }

  BuildingScope scope;

  // Save focused field & selection before detaching persisted input controls.
  std::string focused_field_id;
  int32_t sel_start = 0;
  int32_t sel_len = 0;
  bool focused_is_text = false;
  for (auto& kv : g_settings.fields) {
    try {
      if (kv.second.secure && kv.second.pass_box) {
        if (kv.second.pass_box.FocusState() != MUX::FocusState::Unfocused) {
          focused_field_id = kv.first;
        }
        DetachFieldControl(kv.second.pass_box);
      } else if (!kv.second.secure && kv.second.text_box) {
        if (kv.second.text_box.FocusState() != MUX::FocusState::Unfocused) {
          focused_field_id = kv.first;
          sel_start = kv.second.text_box.SelectionStart();
          sel_len = kv.second.text_box.SelectionLength();
          focused_is_text = true;
        }
        DetachFieldControl(kv.second.text_box);
      }
    } catch (...) {
    }
  }

  g_settings.proxy_button = {};
  g_settings.groups_host.Children().Clear();

  const MdJsonValue* lock = state.Find("lock");
  bool has_lock = lock && lock->IsObject();
  bool banner_shown = false;

  if (const MdJsonValue* groups = state.Find("groups");
      groups && groups->IsArray()) {
    for (const auto& group : groups->array_val) {
      if (!group.IsObject()) {
        continue;
      }
      bool locked = group.GetBool("locked", false) && has_lock;
      if (locked && !banner_shown) {
        g_settings.groups_host.Children().Append(BuildLockBanner(*lock));
        banner_shown = true;
      }
      g_settings.groups_host.Children().Append(
          BuildGroup(group, locked, state.GetBool("nativeCoreSettingsGrant")));
    }
  }

  if (reset_scroll && g_settings.scroll) {
    try {
      g_settings.scroll.ChangeView(
          nullptr, winrt::Windows::Foundation::IReference<double>(0.0), nullptr,
          true);
    } catch (...) {
    }
  }

  if (!focused_field_id.empty()) {
    auto it = g_settings.fields.find(focused_field_id);
    if (it != g_settings.fields.end()) {
      try {
        if (it->second.secure && it->second.pass_box &&
            it->second.pass_box.Parent()) {
          it->second.pass_box.Focus(MUX::FocusState::Programmatic);
        } else if (!it->second.secure && it->second.text_box &&
                   it->second.text_box.Parent()) {
          it->second.text_box.Focus(MUX::FocusState::Programmatic);
          if (focused_is_text) {
            int32_t text_len =
                static_cast<int32_t>(it->second.text_box.Text().size());
            int32_t clamped_start = std::clamp(sel_start, 0, text_len);
            int32_t clamped_len =
                std::clamp(sel_len, 0, text_len - clamped_start);
            it->second.text_box.Select(clamped_start, clamped_len);
          }
        }
      } catch (...) {
      }
    }
  }
}

MUXC::Grid BuildFallbackSettingsRoot() {
  MUXC::Grid root;
  root.RequestedTheme(MUX::ElementTheme::Light);
  root.Background(Brush(kColorContentBg));

  MUXC::RowDefinition r0;
  r0.Height(MUX::GridLengthHelper::Auto());
  MUXC::RowDefinition r1;
  r1.Height(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  root.RowDefinitions().Append(r0);
  root.RowDefinitions().Append(r1);

  MUXC::Border tab_bar;
  tab_bar.Background(Brush(kColorWhite));
  tab_bar.BorderBrush(Brush(kColorChromeLine));
  tab_bar.BorderThickness(MUX::Thickness{0, 0, 0, 1});
  MUXC::Grid::SetRow(tab_bar, 0);

  MUXC::StackPanel tabs_host;
  tabs_host.Orientation(MUXC::Orientation::Horizontal);
  tabs_host.Padding(MUX::Thickness{24, 0, 24, 0});
  tabs_host.Spacing(24.0);
  tab_bar.Child(tabs_host);

  MUXC::ScrollViewer scroll;
  scroll.VerticalScrollBarVisibility(MUXC::ScrollBarVisibility::Auto);
  scroll.HorizontalScrollBarVisibility(MUXC::ScrollBarVisibility::Disabled);
  MUXC::Grid::SetRow(scroll, 1);

  MUXC::StackPanel groups_host;
  groups_host.Padding(MUX::Thickness{24, 18, 24, 24});
  groups_host.Spacing(14.0);
  scroll.Content(groups_host);

  root.Children().Append(tab_bar);
  root.Children().Append(scroll);

  g_settings.root = root;
  g_settings.tabs_host = tabs_host;
  g_settings.scroll = scroll;
  g_settings.groups_host = groups_host;
  return root;
}

void ReleaseXamlSource() {
  BuildingScope scope;
  g_settings.focus_revoker.revoke();
  g_settings.proxy_button = {};

  for (auto& kv : g_settings.fields) {
    if (kv.second.text_box) {
      DetachFieldControl(kv.second.text_box);
      kv.second.text_box = nullptr;
    }
    if (kv.second.pass_box) {
      DetachFieldControl(kv.second.pass_box);
      kv.second.pass_box = nullptr;
    }
  }
  g_settings.fields.clear();

  if (g_settings.tabs_host) {
    try {
      g_settings.tabs_host.Children().Clear();
    } catch (...) {
    }
  }
  if (g_settings.groups_host) {
    try {
      g_settings.groups_host.Children().Clear();
    } catch (...) {
    }
  }

  g_settings.root = nullptr;
  g_settings.tabs_host = nullptr;
  g_settings.scroll = nullptr;
  g_settings.groups_host = nullptr;
  g_settings.island_hwnd = nullptr;

  if (g_settings.source) {
    try {
      g_settings.source.Content(nullptr);
      g_settings.source.Close();
    } catch (...) {
    }
    g_settings.source = nullptr;
  }

  g_settings.active_tab.clear();
  g_settings.last_title.clear();
  g_settings.last_state.Clear();
}

LRESULT CALLBACK SettingsWndProc(HWND hwnd,
                                 UINT msg,
                                 WPARAM wparam,
                                 LPARAM lparam) {
  switch (msg) {
    case WM_SIZE:
      if (wparam != SIZE_MINIMIZED && hwnd == g_settings.hwnd) {
        LayoutSettingsIsland(hwnd);
      }
      return 0;

    case WM_DPICHANGED:
      if (hwnd == g_settings.hwnd) {
        const RECT* suggested = reinterpret_cast<const RECT*>(lparam);
        if (suggested) {
          SetWindowPos(hwnd, nullptr, suggested->left, suggested->top,
                       suggested->right - suggested->left,
                       suggested->bottom - suggested->top,
                       SWP_NOZORDER | SWP_NOACTIVATE);
        }
        LayoutSettingsIsland(hwnd);
        return 0;
      }
      break;

    case WM_ACTIVATE:
      if (hwnd == g_settings.hwnd && LOWORD(wparam) == WA_ACTIVE &&
          g_settings.source) {
        HWND focused = GetFocus();
        if (!IsHwndOrChild(g_settings.island_hwnd, focused)) {
          try {
            MUXH::XamlSourceFocusNavigationRequest req(
                MUXH::XamlSourceFocusNavigationReason::First);
            g_settings.source.NavigateFocus(req);
          } catch (...) {
          }
        }
        return 0;
      }
      break;

    case WM_CLOSE:
      if (hwnd == g_settings.hwnd) {
        CloseSettingsWindow(/*emit_closed=*/true);
        return 0;
      }
      break;

    case WM_DESTROY:
      if (hwnd == g_settings.hwnd) {
        bool was_open = g_settings.open;
        g_settings.hwnd = nullptr;
        g_settings.open = false;
        g_settings.hidden_for_modal = false;
        OnSettingsWindowClosing();
        ReleaseXamlSource();
        if (was_open && !g_settings.shutting_down) {
          EmitSettingsEvent("_closed");
        }
        return 0;
      }
      break;

    default:
      break;
  }
  return DefWindowProcW(hwnd, msg, wparam, lparam);
}

bool EnsureWindowClassRegistered() {
  if (g_settings.class_registered) {
    return true;
  }
  HMODULE mod = GetDllModule();
  if (!mod) {
    return false;
  }
  WNDCLASSEXW wc{};
  wc.cbSize = sizeof(wc);
  wc.style = CS_HREDRAW | CS_VREDRAW;
  wc.lpfnWndProc = SettingsWndProc;
  wc.hInstance = mod;
  wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
  wc.hbrBackground = reinterpret_cast<HBRUSH>(COLOR_WINDOW + 1);
  wc.lpszClassName = kSettingsWindowClass;

  if (!RegisterClassExW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
    LogDebug("RegisterClassExW(MyDeskWinuiSettingsWindow) failed.");
    return false;
  }
  g_settings.class_registered = true;
  return true;
}

bool CreateSettingsWindow(std::string_view title_utf8) {
  if (!EnsureWindowClassRegistered()) {
    return false;
  }
  HWND owner = GetHostHwnd();
  DWORD style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_CLIPCHILDREN;
  DWORD ex_style = 0;

  UINT initial_dpi = QueryWindowDpi(owner);
  RECT rect{};
  ComputeCenteredWindowRect(owner, style, ex_style, initial_dpi, &rect);

  std::wstring title_w =
      Utf8ToWide(title_utf8.empty() ? "\xE8\xAE\xBE\xE7\xBD\xAE" : title_utf8);
  HWND hwnd = CreateWindowExW(
      ex_style, kSettingsWindowClass, title_w.c_str(), style, rect.left,
      rect.top, rect.right - rect.left, rect.bottom - rect.top, owner, nullptr,
      GetDllModule(), nullptr);
  if (!hwnd) {
    LogDebug("CreateWindowExW(MyDeskWinuiSettingsWindow) failed.");
    return false;
  }

  // Re-adjust once if the window landed on a monitor with a different DPI.
  UINT actual_dpi = QueryWindowDpi(hwnd);
  if (actual_dpi != initial_dpi) {
    RECT adj{};
    ComputeCenteredWindowRect(owner, style, ex_style, actual_dpi, &adj);
    SetWindowPos(hwnd, nullptr, adj.left, adj.top, adj.right - adj.left,
                 adj.bottom - adj.top, SWP_NOZORDER | SWP_NOACTIVATE);
  }

  TryStyleTitleBarLight(hwnd);
  CopyOwnerWindowIcons(hwnd, owner);

  try {
    winrt::Microsoft::UI::WindowId win_id =
        winrt::Microsoft::UI::GetWindowIdFromWindow(hwnd);
    MUXH::DesktopWindowXamlSource source;
    source.Initialize(win_id);

    MUX::FrameworkElement fe{nullptr};
    std::wstring xaml = LoadXamlResource(IDR_SETTINGS_XAML);
    if (!xaml.empty()) {
      try {
        fe = LoadEmbeddedXaml(xaml).try_as<MUX::FrameworkElement>();
      } catch (const winrt::hresult_error& e) {
        LogHresult("XamlReader::Load(SettingsWindow.xaml) failed; using fallback",
                   e.code());
      }
    }

    if (fe) {
      g_settings.root = fe.try_as<MUXC::Grid>();
      g_settings.tabs_host =
          fe.FindName(L"TabsHost").try_as<MUXC::StackPanel>();
      g_settings.scroll =
          fe.FindName(L"SettingsScroll").try_as<MUXC::ScrollViewer>();
      g_settings.groups_host =
          fe.FindName(L"GroupsHost").try_as<MUXC::StackPanel>();
    }
    if (!g_settings.root || !g_settings.tabs_host || !g_settings.scroll ||
        !g_settings.groups_host) {
      fe = BuildFallbackSettingsRoot();
    }

    g_settings.focus_revoker = source.TakeFocusRequested(
        winrt::auto_revoke,
        [](MUXH::DesktopWindowXamlSource const& src,
           MUXH::DesktopWindowXamlSourceTakeFocusRequestedEventArgs const&
               args) {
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

    source.Content(fe);
    auto bridge = source.SiteBridge();
    if (!bridge) {
      LogDebug("Settings SiteBridge() returned null.");
      source.Close();
      ReleaseXamlSource();
      DestroyWindow(hwnd);
      return false;
    }
    HWND island_hwnd =
        winrt::Microsoft::UI::GetWindowFromWindowId(bridge.WindowId());
    if (!island_hwnd) {
      LogDebug("GetWindowFromWindowId(settings) returned null.");
      source.Close();
      ReleaseXamlSource();
      DestroyWindow(hwnd);
      return false;
    }

    g_settings.hwnd = hwnd;
    g_settings.island_hwnd = island_hwnd;
    g_settings.source = std::move(source);
    if (LayoutSettingsIsland(hwnd)) return true;
  } catch (const winrt::hresult_error& e) {
    LogHresult("CreateSettingsWindow failed", e.code());
  } catch (...) {
    LogDebug("CreateSettingsWindow failed with unknown exception.");
  }

  ReleaseXamlSource();
  DestroyWindow(hwnd);
  return false;
}

}  // namespace

bool ShowSettingsWindow(const MdJsonValue& state) {
  if (!state.IsObject()) {
    return false;
  }
  if ((!g_settings.hwnd || !IsWindow(g_settings.hwnd)) &&
      !CreateSettingsWindow(state.GetString("title"))) {
    return false;
  }

  try {
    UpdateSettingsWindow(state);
  } catch (...) {
    LogDebug("Settings presentation failed; using Flutter.");
    CloseSettingsWindow(/*emit_closed=*/false);
    return false;
  }
  const bool opening = !g_settings.open;
  g_settings.open = true;
  g_settings.hidden_for_modal = false;

  if (IsIconic(g_settings.hwnd)) {
    ShowWindow(g_settings.hwnd, SW_RESTORE);
  } else {
    ShowWindow(g_settings.hwnd, SW_SHOW);
  }
  SetForegroundWindow(g_settings.hwnd);
  if (opening) {
    // Keep the first tab focused for accessibility without implying a Tab press.
    if (auto first = MUX::Input::FocusManager::FindFirstFocusableElement(g_settings.root)
                         .try_as<MUX::UIElement>()) {
      first.Focus(MUX::FocusState::Pointer);
    }
  }
  return true;
}

void UpdateSettingsWindow(const MdJsonValue& state) {
  if (!g_settings.hwnd || !IsWindow(g_settings.hwnd) || !state.IsObject()) {
    return;
  }

  const bool general_readback = state.GetBool("nativeCoreGeneralReadback") &&
                                state.GetString("tab") == "general";
  const bool readback = general_readback || state.GetBool("nativeCoreSettingsReadback");
  if (!readback && state == g_settings.last_state) return;
  if (g_settings.last_state.GetBool("nativeCoreSettingsGrant") &&
      !state.GetBool("nativeCoreSettingsGrant")) {
    OnSettingsWindowClosing();
    DismissNativeAlerts(g_settings.hwnd, MdJsonValue{});
  }
  auto changed = [&](std::string_view key) {
    const auto* before = g_settings.last_state.Find(key);
    const auto* after = state.Find(key);
    return before && after ? !(*before == *after) : before != after;
  };

  std::string title = state.GetString("title");
  if (!title.empty() && title != g_settings.last_title) {
    g_settings.last_title = title;
    SetWindowTextW(g_settings.hwnd, Utf8ToWide(title).c_str());
  }

  auto tab = state.GetString("tab");
  const bool tab_switched = tab != g_settings.active_tab;

  BuildingScope scope;
  if (changed("tabs")) {
    RebuildTabs(state, tab);
  } else if (tab_switched) {
    UpdateTabSelection(g_settings.active_tab, tab);
  }
  g_settings.active_tab = std::move(tab);
  if (readback || tab_switched || changed("groups") || changed("lock")) {
    RebuildForm(state, tab_switched);
  }
  g_settings.last_state = state;
}

bool CloseSettingsWindow(bool emit_closed) {
  HWND hwnd = g_settings.hwnd;
  bool was_open = g_settings.open || (hwnd != nullptr);
  if (!was_open) {
    return false;
  }

  g_settings.hwnd = nullptr;
  g_settings.open = false;
  g_settings.hidden_for_modal = false;

  OnSettingsWindowClosing();
  if (hwnd && g_settings.last_state.GetBool("nativeCoreSettingsGrant")) {
    DismissNativeAlerts(hwnd, MdJsonValue{});
  }
  ReleaseXamlSource();

  if (hwnd && IsWindow(hwnd)) {
    DestroyWindow(hwnd);
  }
  if (emit_closed && !g_settings.shutting_down) {
    EmitSettingsEvent("_closed");
  }
  return true;
}

bool IsSettingsWindowOpen() {
  return g_settings.open && g_settings.hwnd != nullptr &&
         IsWindow(g_settings.hwnd) != FALSE;
}

HWND GetSettingsHwnd() {
  return (g_settings.hwnd != nullptr && IsWindow(g_settings.hwnd) != FALSE)
             ? g_settings.hwnd
             : nullptr;
}

MUX::XamlRoot GetSettingsXamlRoot() {
  if (!IsSettingsWindowOpen() || !IsWindowVisible(g_settings.hwnd) ||
      !g_settings.root) {
    return nullptr;
  }
  try {
    return g_settings.root.XamlRoot();
  } catch (...) {
    return nullptr;
  }
}

void FocusSettingsProxyButton() {
  if (!IsSettingsWindowOpen() || GetActiveWindow() != g_settings.hwnd ||
      g_settings.active_tab != "network") {
    return;
  }
  try {
    if (auto button = g_settings.proxy_button.get();
        button && button.XamlRoot() && button.IsEnabled()) {
      button.Focus(MUX::FocusState::Programmatic);
    }
  } catch (const winrt::hresult_error& e) {
    LogHresult("FocusSettingsProxyButton failed", e.code());
  }
}

void OnMainShellBlockingChanged(bool shell_on, bool blocked) {
  bool prev_blocked = g_settings.last_main_blocked;
  g_settings.last_main_blocked = blocked;

  if (!g_settings.hwnd || !IsWindow(g_settings.hwnd)) {
    g_settings.hidden_for_modal = false;
    return;
  }

  // Owned Win32 windows always float above their owner. When a settings action
  // opens a Flutter fallback modal dialog in the main window (blocked: false ->
  // true), temporarily hide the settings window without closing it so the
  // Flutter dialog is never covered; restore it once the dialog closes.
  if (!prev_blocked && blocked) {
    if (IsWindowVisible(g_settings.hwnd)) {
      g_settings.hidden_for_modal = true;
      ShowWindow(g_settings.hwnd, SW_HIDE);
      HWND owner = GetHostHwnd();
      if (owner && IsWindow(owner)) {
        SetForegroundWindow(owner);
      }
    }
  } else if (g_settings.hidden_for_modal && shell_on && !blocked) {
    g_settings.hidden_for_modal = false;
    ShowWindow(g_settings.hwnd, SW_SHOW);
    SetForegroundWindow(g_settings.hwnd);
  }
}

void ShutdownSettingsWindow() {
  g_settings.shutting_down = true;
  CloseSettingsWindow(/*emit_closed=*/false);
  g_settings.last_main_blocked = false;
  g_settings.shutting_down = false;
}

}  // namespace md_winui_internal
