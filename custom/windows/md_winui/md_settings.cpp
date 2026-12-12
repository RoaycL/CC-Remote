#include "pch.h"

#include "md_appearance.h"
#include "md_json.h"
#include "md_symbols.h"
#include "md_winui_internal.h"
#include "resource.h"

#include <winrt/Microsoft.UI.Xaml.Automation.Peers.h>

#include <algorithm>

namespace md_winui_internal {
namespace {

namespace MUXH = winrt::Microsoft::UI::Xaml::Hosting;
namespace MUXAP = winrt::Microsoft::UI::Xaml::Automation;

constexpr wchar_t kSettingsWindowClass[] = L"MyDeskWinuiSettingsWindow";
constexpr int kSettingsLogicalWidth = 1280;
constexpr int kSettingsLogicalHeight = 800;

struct SettingsColor {
  uint32_t light;
  uint32_t night;
  uint32_t general_light = 0;
};

constexpr SettingsColor kSettingsCanvas{0xFFF3F4F1, 0xFF141816};
constexpr SettingsColor kSettingsCard{0xFFFFFFFF, 0xFF1D2220};
constexpr SettingsColor kSettingsBorder{0xFFDADDDA, 0xFF2C3330, 0xFFE2E5E0};
constexpr SettingsColor kSettingsDivider{0xFFE9EBE7, 0xFF262C29, 0xFFEEF0EC};
constexpr SettingsColor kSettingsText{0xFF1C2320, 0xFFE9EDEA};
constexpr SettingsColor kSettingsSecondary{0xFF5C6660, 0xFFA7B0AB};
constexpr SettingsColor kSettingsMuted{0xFF737D76, 0xFF7A847E, 0xFF8A938D};
constexpr SettingsColor kSettingsFill{0xFFE4E7E1, 0xFF2A302D, 0xFFE6E8E3};
constexpr SettingsColor kSettingsHover{0xFFDBDFD8, 0xFF343B37};
constexpr SettingsColor kSettingsOff{0xFFBFC6BD, 0xFF4A524E, 0xFFC4C9C2};
constexpr SettingsColor kSettingsAccent{0xFF16805D, 0xFF2FA678, 0xFF16825D};
constexpr SettingsColor kSettingsAccentText{0xFF0E5F43, 0xFF4CC38A};
constexpr SettingsColor kSettingsAccentFill{0xFFDAEFE5, 0xFF173A2C, 0xFFDDF0E7};
constexpr SettingsColor kSettingsAccentSoftText{0xFF0E5F43, 0xFF6FD3A6};
constexpr SettingsColor kSettingsWarn{0xFFE08A1E, 0xFFE0A84A};
constexpr SettingsColor kSettingsDanger{0xFFE63E2A, 0xFFF07A66};
constexpr SettingsColor kSettingsOnlineDevice{0xFF396B5A, 0xFF396B5A};
constexpr SettingsColor kSettingsKeyBorder{0xFFDADDDA, 0xFF343B37};
constexpr SettingsColor kSettingsKeyFill{0xFFFFFFFF, 0xFF1D2220};
constexpr SettingsColor kSettingsKnob{0xFFFFFFFF, 0xFF1D2220};
constexpr SettingsColor kSettingsWhite{0xFFFFFFFF, 0xFFFFFFFF};
constexpr SettingsColor kSettingsClear{0, 0};
constexpr SettingsColor kSettingsIconHover{0xFFE9EEF1, 0xFF2A302D};
constexpr SettingsColor kSettingsIconPressed{0xFFDFE5E8, 0xFF343B37};
constexpr SettingsColor kSettingsDisabled{0xFFB0B3B8, 0xFF7A847E};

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
  MUXC::Button back{nullptr};
  MUXC::TextBlock title{nullptr};
  MUXC::StackPanel tabs_host{nullptr};
  MUXC::ScrollViewer scroll{nullptr};
  MUXC::StackPanel groups_host{nullptr};
  winrt::weak_ref<MUXC::Button> proxy_button;

  std::string active_tab;
  std::string last_title;
  MdJsonValue last_state;
  std::unordered_map<std::string, PersistentField> fields;
  std::map<const SettingsColor*, MUXMedia::SolidColorBrush> brushes;
};

SettingsState g_settings;

WUI::Color ResolveColor(const SettingsColor& color) {
  const auto argb = IsDarkAppearance() ? color.night :
      (color.general_light && g_settings.active_tab == "general"
          ? color.general_light : color.light);
  return {static_cast<uint8_t>(argb >> 24), static_cast<uint8_t>(argb >> 16),
          static_cast<uint8_t>(argb >> 8), static_cast<uint8_t>(argb)};
}

using md_winui_internal::Brush;

MUXMedia::SolidColorBrush Brush(const SettingsColor& color) {
  auto& brushes = g_settings.brushes;
  if (auto it = brushes.find(&color); it != brushes.end()) return it->second;
  return brushes.emplace(&color, Brush(ResolveColor(color))).first->second;
}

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

void RefreshSettingsAppearance(HWND hwnd) {
  for (const auto& [color, brush] : g_settings.brushes) {
    brush.Color(ResolveColor(*color));
  }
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
  BOOL dark = IsDarkAppearance();
  set_attr(hwnd, 20, &dark, sizeof(dark));
  // Win11 22000+: match the settings canvas and text in the native caption.
  // Silently ignored on Windows 10.
  if (MdWindowsBuild() < 22000) return;
  const auto canvas = ResolveColor(kSettingsCanvas);
  const auto text = ResolveColor(kSettingsText);
  DWORD caption_bg = RGB(canvas.R, canvas.G, canvas.B);
  DWORD caption_fg = RGB(text.R, text.G, text.B);
  set_attr(hwnd, 35, &caption_bg, sizeof(caption_bg));
  set_attr(hwnd, 36, &caption_fg, sizeof(caption_fg));
  DWORD frame = dark ? RGB(0x34, 0x3B, 0x37) : 0xFFFFFFFF;
  set_attr(hwnd, 34, &frame, sizeof(frame));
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
                         const SettingsColor& color,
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
                        const SettingsColor& color) {
  MUXC::FontIcon icon;
  icon.FontFamily(IconFont());
  icon.Glyph(MdMapSfSymbol(sf_symbol));
  icon.FontSize(size);
  icon.Foreground(Brush(color));
  icon.VerticalAlignment(MUX::VerticalAlignment::Center);
  return icon;
}

const SettingsColor& StatusColor(std::string_view name) {
  if (name == "ok") return kSettingsAccentText;
  if (name == "warn") return kSettingsWarn;
  if (name == "error") return kSettingsDanger;
  return kSettingsMuted;
}

MUXC::Border MakeDivider() {
  MUXC::Border line;
  line.Height(1.0);
  line.Background(Brush(kSettingsDivider));
  line.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
  return line;
}

MUXC::Border MakeBadge(std::string_view text) {
  MUXC::Border chip;
  chip.Background(Brush(kSettingsAccentFill));
  chip.CornerRadius(UniformRadius(6.0));
  chip.Padding(MUX::Thickness{8, 2, 8, 2});
  chip.VerticalAlignment(MUX::VerticalAlignment::Center);
  chip.Child(MakeText(text, 11.0, kWeightSemiBold, kSettingsAccentSoftText));
  return chip;
}

MUXC::Border MakeKeycap(std::string_view key) {
  MUXC::Border cap;
  cap.Background(Brush(kSettingsKeyFill));
  cap.BorderBrush(Brush(kSettingsKeyBorder));
  cap.BorderThickness(MUX::Thickness{1, 1, 1, 1});
  cap.CornerRadius(UniformRadius(6.0));
  cap.Padding(MUX::Thickness{6, 2, 6, 2});
  cap.MinWidth(24.0);
  cap.VerticalAlignment(MUX::VerticalAlignment::Center);
  auto tb = MakeText(key, 12.0, kWeightNormal, kSettingsText);
  tb.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  cap.Child(tb);
  return cap;
}

void StyleFlatButton(MUXC::Button const& btn,
                     const SettingsColor& normal_bg,
                     const SettingsColor& hover_bg,
                     const SettingsColor& pressed_bg,
                     const SettingsColor& normal_fg,
                     const SettingsColor& hover_fg,
                     const SettingsColor& pressed_fg) {
  const auto clear = Brush(kSettingsClear);
  btn.Background(Brush(normal_bg));
  btn.Foreground(Brush(normal_fg));
  btn.BorderBrush(clear);
  btn.BorderThickness(MUX::Thickness{0, 0, 0, 0});
  auto resources = btn.Resources();
  resources.Insert(winrt::box_value(L"ButtonBackgroundPointerOver"), Brush(hover_bg));
  resources.Insert(winrt::box_value(L"ButtonBackgroundPressed"), Brush(pressed_bg));
  resources.Insert(winrt::box_value(L"ButtonForegroundPointerOver"), Brush(hover_fg));
  resources.Insert(winrt::box_value(L"ButtonForegroundPressed"), Brush(pressed_fg));
  resources.Insert(winrt::box_value(L"ButtonBorderBrushPointerOver"), clear);
  resources.Insert(winrt::box_value(L"ButtonBorderBrushPressed"), clear);
}

void StyleSecondaryButton(MUXC::Button const& btn) {
  StyleFlatButton(btn, kSettingsFill, kSettingsHover, kSettingsOff,
                  kSettingsText, kSettingsText, kSettingsText);
}

void StylePrimaryButton(MUXC::Button const& btn) {
  StyleFlatButton(btn, kSettingsAccent, kSettingsAccentText, kSettingsAccentText,
                  kSettingsWhite, kSettingsWhite, kSettingsWhite);
}

void ResizeGeneralSwitchParts(MUX::DependencyObject const& node) {
  if (auto element = node.try_as<MUX::FrameworkElement>()) {
    const auto name = element.Name();
    if (name == L"OuterBorder" || name == L"SwitchKnobBounds") {
      auto track = element.as<MUXS::Rectangle>();
      track.Width(48.0);
      track.Height(28.0);
      track.RadiusX(14.0);
      track.RadiusY(14.0);
    } else if (name == L"SwitchKnob") {
      // Keep the template's existing 20 px thumb travel.
      element.Width(28.0);
      element.Height(28.0);
    } else if (name == L"SwitchKnobOff" || name == L"SwitchKnobOn") {
      element.MinWidth(22.0);
      element.MinHeight(22.0);
      element.Margin(MUX::Thickness{0, 0, 0, 0});
      if (auto off = element.try_as<MUXS::Rectangle>()) {
        off.RadiusX(11.0);
        off.RadiusY(11.0);
      } else if (auto on = element.try_as<MUXC::Border>()) {
        on.CornerRadius(UniformRadius(11.0));
      }
    } else if (name == L"SwitchAreaGrid") {
      element.Margin(MUX::Thickness{0, 0, 0, 0});
      if (auto layout = element.Parent().try_as<MUXC::Grid>()) {
        layout.ColumnDefinitions().GetAt(1).Width({0.0, MUX::GridUnitType::Pixel});
      }
    }
  }
  for (int i = 0; i < MUXMedia::VisualTreeHelper::GetChildrenCount(node); ++i) {
    ResizeGeneralSwitchParts(MUXMedia::VisualTreeHelper::GetChild(node, i));
  }
}

void StyleToggleSwitch(MUXC::ToggleSwitch const& sw) {
  auto res = sw.Resources();
  const bool general = g_settings.active_tab == "general";
  if (general) {
    res.Insert(winrt::box_value(L"ToggleSwitchPreContentMargin"), winrt::box_value(0.0));
    res.Insert(winrt::box_value(L"ToggleSwitchPostContentMargin"), winrt::box_value(0.0));
    sw.Width(48.0);
    sw.Loaded([](auto const& sender, auto const&) {
      ResizeGeneralSwitchParts(sender.template as<MUX::DependencyObject>());
    });
  }
  for (const auto* suffix : {L"", L"PointerOver", L"Pressed"}) {
    const auto& on = suffix[0] ? kSettingsAccentText : kSettingsAccent;
    const auto& off = suffix[0] ? kSettingsMuted : kSettingsOff;
    const auto& knob = general ? kSettingsWhite : kSettingsKnob;
    auto set = [&](const wchar_t* part, const SettingsColor& color) {
      res.Insert(winrt::box_value(winrt::hstring(std::wstring(L"ToggleSwitch") +
                                                part + suffix)), Brush(color));
    };
    set(L"FillOn", on);
    set(L"StrokeOn", on);
    set(L"FillOff", off);
    set(L"StrokeOff", off);
    set(L"KnobFillOff", knob);
    set(L"KnobFillOn", knob);
  }
}

void AddColumn(MUXC::Grid const& grid, MUX::GridLength width) {
  MUXC::ColumnDefinition column;
  column.Width(width);
  grid.ColumnDefinitions().Append(column);
}

std::string BuildFieldsEventValue() {
  std::string json = "{\"fields\":{";
  bool first = true;
  for (const auto& kv : g_settings.fields) {
    std::string val;
    try {
      if (kv.second.secure && kv.second.pass_box && kv.second.pass_box.Parent()) {
        val = WideToUtf8(kv.second.pass_box.Password());
      } else if (!kv.second.secure && kv.second.text_box && kv.second.text_box.Parent()) {
        val = WideToUtf8(kv.second.text_box.Text());
      } else {
        continue;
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

MUXC::Button MakeActionButton(const MdJsonValue& spec, bool locked, bool link = false) {
  std::string id = spec.GetString("id");
  std::string label = spec.GetString("label");
  std::string symbol = spec.GetString("symbol");
  bool primary = spec.GetBool("primary", false);
  bool enabled = !locked && !id.empty() && spec.GetBool("enabled", true);
  link |= spec.GetBool("link");

  MUXC::Button btn;
  btn.CornerRadius(UniformRadius(13.0));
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
    StyleFlatButton(btn, kSettingsClear, kSettingsIconHover, kSettingsIconPressed,
                    kSettingsSecondary, kSettingsText, kSettingsText);
    btn.Content(MakeIcon(symbol, 13.0,
                         enabled ? kSettingsSecondary : kSettingsDisabled));
    SetTooltipIfNonEmpty(btn, label);
  } else {
    btn.MinHeight(26.0);
    btn.Padding(link ? MUX::Thickness{4, 3, 4, 3} : MUX::Thickness{14, 3, 14, 3});
    if (link) {
      StyleFlatButton(btn, kSettingsClear, kSettingsCanvas, kSettingsFill,
                      kSettingsAccentText, kSettingsAccentText, kSettingsAccentText);
    } else if (primary) {
      StylePrimaryButton(btn);
    } else {
      StyleSecondaryButton(btn);
    }
    btn.Content(MakeText(label, 12.0, kWeightSemiBold,
                         link ? kSettingsAccentText :
                         (primary ? kSettingsWhite : kSettingsText)));
  }
  if (!label.empty()) MUXAP::AutomationProperties::SetName(btn, Utf8ToWide(label));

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

  MUXC::StackPanel field;
  field.Padding(MUX::Thickness{18, 6, 18, 8});
  field.Spacing(4.0);
  if (!label.empty()) {
    field.Children().Append(MakeText(label, 12.0, kWeightNormal, kSettingsSecondary, true));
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
      pb.Height(35.0);
      pb.FontFamily(UiFont());
      pb.FontSize(13.0);
      pb.Foreground(Brush(kSettingsText));
      pb.Background(Brush(kSettingsCanvas));
      pb.BorderBrush(Brush(kSettingsBorder));
      pb.BorderThickness(MUX::Thickness{1, 1, 1, 1});
      pb.CornerRadius(UniformRadius(8.0));
      pb.Padding(MUX::Thickness{10, 5, 10, 5});
      pb.VerticalContentAlignment(MUX::VerticalAlignment::Center);
      pb.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
      pb.PasswordRevealMode(MUXC::PasswordRevealMode::Peek);
      pb.Password(Utf8ToWide(value));
      entry.pass_box = pb;
    } else {
      MUXC::TextBox tb;
      tb.Height(35.0);
      tb.FontFamily(MUXMedia::FontFamily(L"Cascadia Mono, Consolas, Microsoft YaHei UI"));
      tb.FontSize(13.0);
      tb.Foreground(Brush(kSettingsText));
      tb.Background(Brush(kSettingsCanvas));
      tb.BorderBrush(Brush(kSettingsBorder));
      tb.BorderThickness(MUX::Thickness{1, 1, 1, 1});
      tb.CornerRadius(UniformRadius(8.0));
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

  MUXAP::AutomationProperties::SetName(control, Utf8ToWide(label));
  field.Children().Append(control);
  return field;
}

MUX::UIElement BuildInfoRow(const MdJsonValue& row, bool locked) {
  MUXC::Grid grid;
  grid.Padding(MUX::Thickness{18, 8, 18, 8});
  grid.MinHeight(44.0);
  grid.ColumnSpacing(10.0);
  AddColumn(grid, {1.0, MUX::GridUnitType::Star});
  AddColumn(grid, MUX::GridLengthHelper::Auto());

  MUXC::StackPanel labels;
  labels.Spacing(2.0);
  labels.VerticalAlignment(MUX::VerticalAlignment::Center);
  labels.Children().Append(MakeText(row.GetString("title", row.GetString("label")),
                                    13.0, kWeightNormal, kSettingsText, true));
  if (auto desc = row.GetString("desc"); !desc.empty()) {
    labels.Children().Append(MakeText(desc, 11.0, kWeightNormal, kSettingsMuted, true));
  }
  grid.Children().Append(labels);

  MUXC::StackPanel right;
  right.Orientation(MUXC::Orientation::Horizontal);
  right.Spacing(8.0);
  right.VerticalAlignment(MUX::VerticalAlignment::Center);
  if (auto value = row.GetString("value"); !value.empty()) {
    const auto& color = row.GetString("color") == "online"
                           ? kSettingsAccentText : kSettingsSecondary;
    auto text = MakeText(value, 13.0, kWeightNormal, color);
    text.FontFamily(MUXMedia::FontFamily(L"Cascadia Mono, Consolas, Microsoft YaHei UI"));
    text.MaxWidth(180.0);
    text.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
    text.IsTextSelectionEnabled(true);
    text.VerticalAlignment(MUX::VerticalAlignment::Center);
    right.Children().Append(text);
  }
  if (auto badge = row.GetString("badge"); !badge.empty()) {
    right.Children().Append(MakeBadge(badge));
  }
  AppendButtons(right, row.Find("buttons"), locked || !row.GetBool("enabled", true));
  MUXC::Grid::SetColumn(right, 1);
  grid.Children().Append(right);
  return grid;
}

void LoadSettingsAvatar(std::string_view source, MUXS::Ellipse const& face) {
  constexpr size_t kMaxAvatarBytes = 128 * 1024;
  const auto comma = source.find(',');
  if (source.substr(0, 11) != "data:image/" || comma == std::string_view::npos ||
      source.size() - comma - 1 > 4 * ((kMaxAvatarBytes + 2) / 3)) return;
  std::vector<uint8_t> bytes;
  if (!MdBase64Decode(source.substr(comma + 1), &bytes) || bytes.empty() ||
      bytes.size() > kMaxAvatarBytes) return;

  auto dispatcher = GetDispatcherQueue();
  auto alive = GetLifetime();
  if (!dispatcher || !alive) return;
  auto target = winrt::make_weak(face);
  try {
    namespace Streams = winrt::Windows::Storage::Streams;
    Streams::InMemoryRandomAccessStream stream;
    Streams::DataWriter writer(stream.GetOutputStreamAt(0));
    writer.WriteBytes(winrt::array_view<uint8_t const>(bytes));
    writer.StoreAsync().Completed([writer, stream, dispatcher, alive, target](
                                     auto const& op, auto status) {
      if (!alive->load() || status != winrt::Windows::Foundation::AsyncStatus::Completed) return;
      try {
        (void)op.GetResults();
        writer.DetachStream();
        stream.Seek(0);
        dispatcher.TryEnqueue([stream, alive, target]() {
          if (!alive->load()) return;
          try {
            if (auto view = target.get()) {
              MUXImaging::BitmapImage bitmap;
              bitmap.DecodePixelWidth(128);
              bitmap.SetSource(stream);
              MUXMedia::ImageBrush brush;
              brush.ImageSource(bitmap);
              brush.Stretch(MUXMedia::Stretch::UniformToFill);
              view.Fill(brush);
            }
          } catch (const winrt::hresult_error& e) {
            LogHresult("Settings avatar decode failed", e.code());
          }
        });
      } catch (const winrt::hresult_error& e) {
        LogHresult("Settings avatar stream failed", e.code());
      }
    });
  } catch (const winrt::hresult_error& e) {
    LogHresult("Settings avatar stream failed", e.code());
  }
}

MUX::UIElement BuildProfileRow(const MdJsonValue& row, bool locked) {
  MUXC::Grid profile;
  profile.Padding(MUX::Thickness{18, 15, 18, 15});
  profile.ColumnSpacing(14.0);
  profile.MinHeight(112.0);
  AddColumn(profile, MUX::GridLengthHelper::Auto());
  AddColumn(profile, {1.0, MUX::GridUnitType::Star});
  AddColumn(profile, MUX::GridLengthHelper::Auto());

  MUXC::Grid avatar;
  avatar.Width(64.0);
  avatar.Height(64.0);
  avatar.VerticalAlignment(MUX::VerticalAlignment::Center);
  MUXS::Ellipse background;
  background.Fill(Brush(kSettingsAccent));
  avatar.Children().Append(background);
  auto initial = MakeText(row.GetString("initial"), 28.0, kWeightSemiBold, kSettingsWhite);
  initial.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  initial.VerticalAlignment(MUX::VerticalAlignment::Center);
  avatar.Children().Append(initial);
  if (auto source = row.GetString("avatar"); !source.empty()) {
    MUXS::Ellipse image;
    avatar.Children().Append(image);
    LoadSettingsAvatar(source, image);
  }
  if (row.GetBool("busy")) {
    MUXS::Ellipse shade;
    shade.Fill(Brush(WUI::Color{100, 0, 0, 0}));
    avatar.Children().Append(shade);
    MUXC::ProgressRing progress;
    progress.Width(22.0);
    progress.Height(22.0);
    progress.IsActive(true);
    progress.Foreground(Brush(kSettingsWhite));
    avatar.Children().Append(progress);
  }
  profile.Children().Append(avatar);

  MUXC::StackPanel details;
  details.Spacing(4.0);
  details.VerticalAlignment(MUX::VerticalAlignment::Center);
  auto name = MakeText(row.GetString("title"), 17.0, kWeightSemiBold, kSettingsText, true);
  if (const auto* nickname = row.Find("nickname"); nickname && nickname->IsObject()) {
    auto button = MakeActionButton(*nickname, locked, true);
    button.Padding(MUX::Thickness{0, 0, 0, 0});
    button.MinHeight(22.0);
    button.Content(name);
    SetTooltipIfNonEmpty(button, nickname->GetString("label"));
    details.Children().Append(button);
  } else {
    details.Children().Append(name);
  }
  details.Children().Append(
      MakeText(row.GetString("desc"), 11.0, kWeightNormal, kSettingsMuted, true));
  if (const auto* retry = row.Find("retry"); retry && retry->IsObject()) {
    details.Children().Append(MakeActionButton(*retry, locked, true));
  }
  MUXC::StackPanel actions;
  actions.Orientation(MUXC::Orientation::Horizontal);
  actions.Spacing(6.0);
  AppendButtons(actions, row.Find("buttons"), locked);
  details.Children().Append(actions);
  MUXC::Grid::SetColumn(details, 1);
  profile.Children().Append(details);
  if (const auto* sign_out = row.Find("signOut"); sign_out && sign_out->IsObject()) {
    auto button = MakeActionButton(*sign_out, locked);
    MUXC::Grid::SetColumn(button, 2);
    profile.Children().Append(button);
  }
  return profile;
}

MUX::UIElement BuildDeviceRow(const MdJsonValue& row) {
  const bool online = row.GetBool("online");
  MUXC::Grid device;
  device.MinHeight(56.0);
  device.Padding(MUX::Thickness{18, 8, 18, 8});
  device.ColumnSpacing(12.0);
  AddColumn(device, MUX::GridLengthHelper::Auto());
  AddColumn(device, {1.0, MUX::GridUnitType::Star});
  AddColumn(device, MUX::GridLengthHelper::Auto());

  MUXC::Border tile;
  tile.Width(44.0);
  tile.Height(30.0);
  tile.CornerRadius(UniformRadius(6.0));
  tile.VerticalAlignment(MUX::VerticalAlignment::Center);
  tile.Background(Brush(online ? kSettingsOnlineDevice : kSettingsOff));
  tile.Child(MakeIcon(row.GetString("symbol", "display"), 15.0,
                      online ? kSettingsWhite : kSettingsText));
  device.Children().Append(tile);

  MUXC::StackPanel details;
  details.Spacing(3.0);
  details.VerticalAlignment(MUX::VerticalAlignment::Center);
  MUXC::StackPanel heading;
  heading.Orientation(MUXC::Orientation::Horizontal);
  heading.Spacing(6.0);
  auto name = MakeText(row.GetString("title"), 13.0, kWeightSemiBold, kSettingsText);
  name.MaxWidth(220.0);
  name.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  SetTooltipIfNonEmpty(name, row.GetString("title"));
  heading.Children().Append(name);
  if (auto tag = row.GetString("tag"); !tag.empty()) heading.Children().Append(MakeBadge(tag));
  details.Children().Append(heading);
  if (auto desc = row.GetString("desc"); !desc.empty()) {
    details.Children().Append(MakeText(desc, 11.0, kWeightNormal, kSettingsMuted, true));
  }
  MUXC::Grid::SetColumn(details, 1);
  device.Children().Append(details);

  if (auto text = row.GetString("status"); !text.empty()) {
    MUXC::StackPanel status;
    status.Orientation(MUXC::Orientation::Horizontal);
    status.VerticalAlignment(MUX::VerticalAlignment::Center);
    status.Spacing(6.0);
    MUXS::Ellipse dot;
    dot.Width(7.0);
    dot.Height(7.0);
    dot.VerticalAlignment(MUX::VerticalAlignment::Center);
    dot.Fill(Brush(online ? kSettingsAccent : kSettingsOff));
    status.Children().Append(dot);
    status.Children().Append(MakeText(text, 12.0, kWeightNormal,
                                      online ? kSettingsAccentText : kSettingsMuted));
    MUXC::Grid::SetColumn(status, 2);
    device.Children().Append(status);
  }
  return device;
}

// Use the bare action name for layout only. Handlers send the original ID.
std::string_view SettingsActionName(std::string_view id) {
  auto prefix = id.substr(0, id.find(':'));
  if (prefix == "nativeGeneral" && prefix.size() < id.size()) {
    return id.substr(prefix.size() + 1);
  }
  if (prefix == "nativeSecurity" || prefix == "nativeKeyboard" || prefix == "nativeNetwork") {
    auto divider = id.find(':', prefix.size() + 1);
    if (divider != std::string_view::npos) return id.substr(divider + 1);
  }
  return id;
}

std::string_view RowAction(const MdJsonValue& row) {
  const MdJsonValue* id = row.Find("id");
  if (!id) {
    const auto* buttons = row.Find("buttons");
    if (buttons && buttons->IsArray() && !buttons->array_val.empty()) {
      id = buttons->array_val.front().Find("id");
    }
  }
  return id ? SettingsActionName(id->string_val) : std::string_view{};
}

MUXC::Border BuildSegments(const MdJsonValue& row, const MdJsonValue& options,
                           double width, bool locked) {
  auto id = row.GetString("id");
  auto selected = row.GetInt("index", -1);
  const auto* subtitles = row.Find("subtitles");
  const auto* disabled_options = row.Find("disabledOptions");
  const auto help = row.GetString("help", row.GetString("title"));
  const double height = row.GetDouble("segmentHeight");
  MUXC::Border track;
  track.Width(width);
  if (height > 0.0) track.Height(height);
  track.Padding(MUX::Thickness{3, 3, 3, 3});
  track.CornerRadius(UniformRadius(10.0));
  track.Background(Brush(kSettingsFill));
  MUXC::Grid items;
  items.ColumnSpacing(g_settings.active_tab == "general" ? 0.0 : 1.0);
  for (int32_t i = 0; i < static_cast<int32_t>(options.array_val.size()); ++i) {
    AddColumn(items, {1.0, MUX::GridUnitType::Star});
    auto label = options.array_val[i].string_val;
    bool active = i == selected;
    MUXC::Button choice;
    choice.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
    choice.VerticalAlignment(MUX::VerticalAlignment::Stretch);
    choice.MinHeight(26.0);
    choice.Padding(subtitles ? MUX::Thickness{0, 0, 0, 0} : MUX::Thickness{4, 2, 4, 2});
    choice.CornerRadius(UniformRadius(8.0));
    const bool disabled = locked || id.empty() ||
        (disabled_options && disabled_options->IsArray() &&
         std::any_of(disabled_options->array_val.begin(), disabled_options->array_val.end(),
                     [i](const auto& option) { return option.AsInt(-1) == i; }));
    choice.IsEnabled(!disabled);
    if (active) {
      StylePrimaryButton(choice);
      if (disabled) choice.Opacity(0.6);
    } else {
      StyleFlatButton(choice, kSettingsClear, kSettingsHover, kSettingsOff,
                      kSettingsSecondary, kSettingsText, kSettingsText);
    }
    auto text = MakeText(label, 12.0, active ? kWeightSemiBold : kWeightNormal,
                         active ? kSettingsWhite : kSettingsSecondary, !subtitles);
    text.TextAlignment(MUX::TextAlignment::Center);
    if (subtitles && subtitles->IsArray() && i < static_cast<int32_t>(subtitles->array_val.size())) {
      MUXC::StackPanel labels;
      labels.Children().Append(text);
      const auto& subtitle = subtitles->array_val[i].string_val;
      auto hint = MakeText(subtitle, 10.0, kWeightNormal,
                           active ? kSettingsWhite : kSettingsMuted);
      hint.TextAlignment(MUX::TextAlignment::Center);
      labels.Children().Append(hint);
      choice.Content(labels);
      if (!subtitle.empty()) label += ", " + subtitle;
    } else {
      choice.Content(text);
    }
    if (disabled && !active) choice.Opacity(0.6);
    MUXAP::AutomationProperties::SetName(choice, Utf8ToWide(label));
    MUXAP::AutomationProperties::SetHelpText(choice, Utf8ToWide(help));
    SetTooltipIfNonEmpty(choice, row.GetString("help"));
    choice.Click([id, i, active](auto const&, auto const&) {
      try {
        if (!g_settings.building && g_settings.open &&
            (!active || id == "nativeGeneral:idlePause")) {
          EmitSettingsEvent(id, std::to_string(i));
        }
      } catch (...) {
      }
    });
    MUXC::Grid::SetColumn(choice, i);
    items.Children().Append(choice);
  }
  track.Child(items);
  return track;
}

MUX::UIElement BuildStandardRow(const MdJsonValue& row, bool locked, bool compact) {
  std::string kind = row.GetString("t");
  std::string id = row.GetString("id");
  std::string title = row.GetString("title");
  std::string desc = row.GetString("desc");
  std::string symbol = row.GetString("symbol");
  std::string symbol_color = row.GetString("symbolColor");
  std::string badge = row.GetString("badge");
  bool muted = row.GetBool("muted", false);
  const auto action = SettingsActionName(id);
  const bool general = g_settings.active_tab == "general";

  MUXC::Grid grid;
  grid.Padding(compact ? MUX::Thickness{14, 6, 14, 6} :
                         MUX::Thickness{18, 8, 18, 8});
  grid.MinHeight(compact || kind == "keys" ? 44.0 : 48.0);
  if (general) {
    const auto row_action = RowAction(row);
    grid.MinHeight(row_action == "defaultQuality" ? 62.0 :
                   row_action == "defaultFps" ? 52.0 :
                   row_action == "idlePause" ? 64.0 :
                   row_action == "awakeOut" ? 46.0 :
                   row_action == "checkUpdate" ? 44.0 :
                   desc.empty() ? 48.0 : 50.0);
  }
  SetTooltipIfNonEmpty(grid, row.GetString("help"));
  AddColumn(grid, {1.0, MUX::GridUnitType::Star});
  AddColumn(grid, MUX::GridLengthHelper::Auto());

  // Left: optional leading status icon + title/description stack.
  MUXC::StackPanel text_stack;
  text_stack.Spacing(2.0);
  text_stack.VerticalAlignment(MUX::VerticalAlignment::Center);
  text_stack.Margin(MUX::Thickness{0, 0, general ? 12.0 : 10.0, 0});

  if (!title.empty()) {
    auto title_tb = MakeText(
        title, 13.0, kWeightNormal,
        muted ? kSettingsMuted : kSettingsText, true);
    if (general) title_tb.LineHeight(16.0);
    text_stack.Children().Append(title_tb);
  }
  if (!desc.empty()) {
    auto desc_tb = MakeText(desc, general ? 11.5 : 11.0, kWeightNormal,
                            kSettingsMuted, true);
    if (general) desc_tb.LineHeight(14.0);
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
  locked |= !row.GetBool("enabled", true);

  if (!badge.empty()) {
    trailing.Children().Append(MakeBadge(badge));
  }

  if (kind == "toggle") {
    AppendButtons(trailing, row.Find("buttons"), locked);
    bool enabled = !locked && !id.empty();
    bool value = row.GetBool("value", false);

    MUXC::ToggleSwitch sw;
    sw.OnContent(winrt::box_value(L""));
    sw.OffContent(winrt::box_value(L""));
    sw.MinWidth(0.0);
    sw.Padding(MUX::Thickness{0, 0, 0, 0});
    sw.VerticalAlignment(MUX::VerticalAlignment::Center);
    StyleToggleSwitch(sw);
    MUXAP::AutomationProperties::SetName(sw, Utf8ToWide(title));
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
    const MdJsonValue* options = row.Find("options");
    double width = row.GetDouble("segmentWidth");
    if (width <= 0.0) {
      if (action == "idlePause") width = 300.0;
      if (action == "tempLength") width = 180.0;
      if (action == "keyboardMode") width = 270.0;
    }
    if (width > 0.0 && options && options->IsArray() && options->array_val.size() > 1) {
      trailing.Children().Append(BuildSegments(row, *options, std::min(width, 300.0), locked));
      MUXC::Grid::SetColumn(trailing, 1);
      grid.Children().Append(trailing);
      return grid;
    }
    MUXC::ComboBox cb;
    cb.MinWidth(94.0);
    cb.MaxWidth(240.0);
    cb.MinHeight(30.0);
    if (general) {
      cb.Height(30.0);
      cb.Padding(MUX::Thickness{10, 0, 5, 0});
      if (g_settings.last_title == "设置" || g_settings.last_title == "設定") {
        if (action == "closeWindow") cb.Width(120.0);
        if (action == "lang" || action == "appearance") cb.Width(94.0);
        if (cb.Width() > 0.0) {
          cb.Loaded([](auto const& sender, auto const&) {
            auto control = sender.template as<MUX::DependencyObject>();
            if (MUXMedia::VisualTreeHelper::GetChildrenCount(control) == 0) return;
            auto grid = MUXMedia::VisualTreeHelper::GetChild(control, 0)
                            .try_as<MUXC::Grid>();
            if (grid && grid.ColumnDefinitions().Size() == 2) {
              grid.ColumnDefinitions().GetAt(1).Width({26.0, MUX::GridUnitType::Pixel});
            }
          });
        }
      }
    }
    cb.FontFamily(UiFont());
    cb.FontSize(13.0);
    cb.Foreground(Brush(kSettingsText));
    cb.Background(Brush(kSettingsCanvas));
    cb.BorderBrush(Brush(kSettingsBorder));
    cb.BorderThickness(MUX::Thickness{1, 1, 1, 1});
    cb.CornerRadius(UniformRadius(8.0));
    cb.VerticalAlignment(MUX::VerticalAlignment::Center);
    cb.IsEnabled(!locked && !id.empty());
    MUXAP::AutomationProperties::SetName(cb, Utf8ToWide(title));

    int32_t item_count = 0;
    if (options && options->IsArray()) {
      for (const auto& opt : options->array_val) {
        MUXC::ComboBoxItem item;
        item.Content(winrt::box_value(Utf8ToWide(opt.string_val)));
        item.FontFamily(UiFont());
        item.FontSize(13.0);
        item.Foreground(Brush(kSettingsText));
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
                if (id == "appearance") box.SelectedIndex(initial_idx);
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
          MakeText(row.GetString("empty"), 12.0, kWeightNormal, kSettingsMuted);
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

MUX::UIElement BuildRow(const MdJsonValue& row, bool locked, bool compact = false) {
  std::string kind = row.GetString("t");
  if (kind == "field") {
    return BuildFieldRow(row, locked);
  }
  const auto* value = row.Find("value");
  if (kind == "info" || (kind == "button" && value && value->IsString())) {
    return BuildInfoRow(row, locked);
  }
  if (kind == "profile") return BuildProfileRow(row, locked || !row.GetBool("enabled", true));
  if (kind == "device") return BuildDeviceRow(row);
  return BuildStandardRow(row, locked, compact);
}

MUX::UIElement BuildLockBanner(const MdJsonValue& lock) {
  MUXC::Border banner;
  banner.Background(Brush(kSettingsAccentFill));
  banner.BorderBrush(Brush(kSettingsBorder));
  banner.BorderThickness(MUX::Thickness{1, 1, 1, 1});
  banner.CornerRadius(UniformRadius(12.0));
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

  auto icon = MakeIcon("lock", 14.0, kSettingsAccentText);
  icon.Margin(MUX::Thickness{0, 0, 10, 0});
  MUXC::Grid::SetColumn(icon, 0);

  auto text =
      MakeText(lock.GetString("text"), 13.0, kWeightNormal, kSettingsText, true);
  text.VerticalAlignment(MUX::VerticalAlignment::Center);
  text.Margin(MUX::Thickness{0, 0, 12, 0});
  MUXC::Grid::SetColumn(text, 1);

  MUXC::Button unlock_btn;
  unlock_btn.MinHeight(30.0);
  unlock_btn.Padding(MUX::Thickness{14, 4, 14, 4});
  unlock_btn.CornerRadius(UniformRadius(14.0));
  unlock_btn.VerticalAlignment(MUX::VerticalAlignment::Center);
  unlock_btn.Content(
      MakeText(lock.GetString("button"), 13.0, kWeightNormal, kSettingsWhite));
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

struct SettingsCard {
  const MdJsonValue* spec = nullptr;
  std::string header;
  int column = 0;
  bool grid = false;
  std::vector<const MdJsonValue*> rows;
};

std::string SettingsLabel(std::string_view title, const char* cn, const char* tw,
                          const char* en) {
  if (title == "设置") return cn;
  if (title == "設定") return tw;
  return en;
}

std::vector<SettingsCard> PlaceCards(const MdJsonValue& state,
                                    const MdJsonValue& groups) {
  const auto tab = state.GetString("tab");
  const auto title = state.GetString("title");
  const auto label = [&](const char* cn, const char* tw, const char* en) {
    return SettingsLabel(title, cn, tw, en);
  };
  std::vector<SettingsCard> cards;
  SettingsCard startup{nullptr, label("启动与后台", "啟動與背景", "Startup and background")};
  SettingsCard controlled{nullptr, label("被控时", "被控時", "While being controlled")};
  SettingsCard display{nullptr, label("远控画面", "遠端畫面", "Remote display"), 1};
  SettingsCard protection{nullptr, label("其他保护", "其他防護", "Other protections"), 1};

  for (const auto& group : groups.array_val) {
    if (!group.IsObject()) continue;
    SettingsCard card{&group, group.GetString("header"),
                      group.GetInt("column") == 1 ? 1 : 0, group.GetBool("grid")};
    if (const auto* rows = group.Find("rows"); rows && rows->IsArray()) {
      for (const auto& row : rows->array_val) {
        if (row.IsObject()) card.rows.push_back(&row);
      }
    }
    if (card.rows.empty() && card.header.empty() &&
        !group.Find("action") && !group.Find("footer")) {
      continue;
    }
    if (group.Find("column") || card.rows.empty()) {
      cards.push_back(std::move(card));
      continue;
    }
    const auto first = RowAction(*card.rows.front());
    if (tab == "general") {
      if (first == "wakeAgent" || first == "wakeSetup") {
        card.column = 1;
      } else if (card.header.empty() && !group.GetBool("locked") && !group.GetBool("plain") &&
                 !group.Find("action") && !group.Find("footer")) {
        for (auto* row : card.rows) {
          const auto id = RowAction(*row);
          if (id == "dragOverlay" || id == "wallpaper") {
            controlled.rows.push_back(row);
          } else if (id == "idlePause" || id == "defaultQuality" || id == "defaultFps") {
            display.rows.push_back(row);
          } else {
            startup.rows.push_back(row);
          }
        }
        continue;
      }
    } else if (tab == "security") {
      if (first.substr(0, 5) == "vault") {
        cards.insert(cards.begin(), std::move(card));
        continue;
      }
      if (first == "sameAccount") {
        card.header = label("同账号设备", "同帳號裝置", "Devices on this account");
      } else if (first == "approve") {
        card.header = label("连接本设备", "連線本裝置", "Connecting to this device");
      } else if (first == "keyboard") {
        card.column = 1;
        card.grid = true;
      } else if (first == "whitelist" || first == "virtualDisplay" || first == "pin") {
        card.column = 1;
        if (card.header.empty() && !group.GetBool("plain") &&
            !group.Find("action") && !group.Find("footer") &&
            (!protection.spec || group.GetBool("locked") == protection.spec->GetBool("locked"))) {
          if (!protection.spec) protection.spec = &group;
          protection.rows.insert(protection.rows.end(), card.rows.begin(), card.rows.end());
          continue;
        }
      }
    } else if (tab == "keyboard") {
      card.column = first == "shortcuts" ? 0 : 1;
    } else if (tab == "network") {
      card.column = first == "relay" || first == "idServer" ? 0 : 1;
      if ((first == "proxy" || first == "clearProxy" || first == "ipDirect") &&
          card.header.empty()) {
        card.header = label("连接方式", "連線方式", "Connection methods");
      }
    }
    cards.push_back(std::move(card));
  }
  auto position = cards.begin();
  for (auto* card : {&startup, &controlled, &display}) {
    if (!card->rows.empty()) position = cards.insert(position, std::move(*card)) + 1;
  }
  if (!protection.rows.empty()) cards.push_back(std::move(protection));
  return cards;
}

MUX::UIElement BuildServerActions(const MdJsonValue& row, const MdJsonValue& buttons,
                                  bool locked) {
  MUXC::StackPanel area;
  area.Padding(MUX::Thickness{18, 8, 18, 12});
  area.Spacing(8.0);
  if (const auto text = row.GetString("title"); !text.empty()) {
    area.Children().Append(MakeText(text, 11.0, kWeightNormal, kSettingsMuted, true));
  }
  MUXC::Grid actions;
  AddColumn(actions, {1.0, MUX::GridUnitType::Star});
  AddColumn(actions, MUX::GridLengthHelper::Auto());
  MUXC::StackPanel secondary;
  secondary.Orientation(MUXC::Orientation::Horizontal);
  secondary.Spacing(8.0);
  actions.Children().Append(secondary);
  for (const auto& spec : buttons.array_val) {
    if (!spec.IsObject()) continue;
    auto button = MakeActionButton(spec, locked || !row.GetBool("enabled", true));
    if (spec.GetBool("primary")) {
      MUXC::Grid::SetColumn(button, 1);
      actions.Children().Append(button);
    } else {
      secondary.Children().Append(button);
    }
  }
  area.Children().Append(actions);
  return area;
}

MUX::UIElement BuildGroup(const SettingsCard& placement, bool has_lock,
                          bool native_grant) {
  const MdJsonValue empty;
  const auto& group = placement.spec ? *placement.spec : empty;
  const bool locked = group.GetBool("locked") && has_lock;
  const bool plain = group.GetBool("plain");
  MUXC::StackPanel container;
  const MdJsonValue* action = group.Find("action");
  const bool has_action = action && action->IsObject() && !action->GetString("id").empty();

  if (!placement.header.empty() || has_action) {
    MUXC::Grid hdr;
    const bool general = g_settings.active_tab == "general";
    hdr.Padding(general ? MUX::Thickness{18, 12, 18, 3} :
                          MUX::Thickness{18, 10, 18, 3});
    hdr.MinHeight(general ? 35.0 : 36.0);
    hdr.ColumnSpacing(8.0);
    AddColumn(hdr, {1.0, MUX::GridUnitType::Star});
    AddColumn(hdr, MUX::GridLengthHelper::Auto());

    if (!placement.header.empty()) {
      auto header = MakeText(placement.header, 14.0, kWeightBold, kSettingsText, true);
      MUXAP::AutomationProperties::SetHeadingLevel(
          header, MUXAP::Peers::AutomationHeadingLevel::Level2);
      header.VerticalAlignment(MUX::VerticalAlignment::Center);
      hdr.Children().Append(header);
    }

    if (has_action) {
      bool link = SettingsActionName(action->GetString("id")) == "relayGuide";
      auto button = MakeActionButton(*action, locked && !link, link);
      MUXC::Grid::SetColumn(button, 1);
      hdr.Children().Append(button);
    }
    container.Children().Append(hdr);
  }

  bool has_unlocked_row = false;
  MUXC::StackPanel rows_stack;
  MUXC::Grid tiles{nullptr};
  if (placement.grid) {
    tiles = MUXC::Grid();
    tiles.Padding(MUX::Thickness{14, 6, 14, 14});
    tiles.ColumnSpacing(8.0);
    tiles.RowSpacing(8.0);
    AddColumn(tiles, {1.0, MUX::GridUnitType::Star});
    AddColumn(tiles, {1.0, MUX::GridUnitType::Star});
    rows_stack.Children().Append(tiles);
  }
  bool previous_field = false;
  for (size_t i = 0; i < placement.rows.size(); ++i) {
    const auto& row = *placement.rows[i];
    const bool allow_while_locked = native_grant && row.GetBool("allowWhileLocked");
    const bool row_locked = locked && !allow_while_locked;
    has_unlocked_row |= allow_while_locked;
    if (tiles) {
      if (i % 2 == 0) {
        MUXC::RowDefinition definition;
        definition.Height(MUX::GridLengthHelper::Auto());
        tiles.RowDefinitions().Append(definition);
      }
      MUXC::Border tile;
      tile.Background(Brush(kSettingsCanvas));
      tile.CornerRadius(UniformRadius(10.0));
      tile.Child(BuildRow(row, row_locked, true));
      MUXC::Grid::SetRow(tile, static_cast<int>(i / 2));
      MUXC::Grid::SetColumn(tile, static_cast<int>(i % 2));
      tiles.Children().Append(tile);
    } else {
      const bool field = row.GetString("t") == "field";
      const auto* buttons = row.Find("buttons");
      const bool server_actions = buttons && buttons->IsArray() &&
          (row.GetBool("actionsFooter") ||
           (g_settings.active_tab == "network" && RowAction(row) == "test"));
      if (i > 0 && !plain && !previous_field && !field) {
        rows_stack.Children().Append(MakeDivider());
      }
      rows_stack.Children().Append(server_actions ? BuildServerActions(row, *buttons, row_locked)
                                                  : BuildRow(row, row_locked));
      previous_field = field;
    }
  }
  if (locked) {
    rows_stack.Opacity(0.55);
    rows_stack.IsHitTestVisible(has_unlocked_row);
  }
  container.Children().Append(rows_stack);

  std::string footer = group.GetString("footer");
  if (!footer.empty()) {
    auto footer_tb = MakeText(footer, 11.0, kWeightNormal, kSettingsMuted, true);
    footer_tb.Margin(MUX::Thickness{18, 4, 18, 12});
    container.Children().Append(footer_tb);
  }

  MUXC::Border card;
  if (!plain) {
    card.Background(Brush(kSettingsCard));
    card.BorderBrush(Brush(kSettingsBorder));
    card.BorderThickness(MUX::Thickness{1, 1, 1, 1});
    card.CornerRadius(UniformRadius(14.0));
  }
  card.Child(container);
  return card;
}

void RebuildTabs(const MdJsonValue& state, std::string_view active_tab) {
  if (!g_settings.tabs_host) {
    return;
  }
  bool restore_focus = false;
  for (const auto& child : g_settings.tabs_host.Children()) {
    if (auto button = child.try_as<MUXC::Button>()) {
      restore_focus |= button.FocusState() != MUX::FocusState::Unfocused;
    }
  }
  g_settings.tabs_host.Children().Clear();

  const MdJsonValue* tabs = state.Find("tabs");
  if (!tabs || !tabs->IsArray()) {
    return;
  }

  MUXC::Button selected_button{nullptr};
  for (const auto& tab : tabs->array_val) {
    if (!tab.IsObject()) continue;
    std::string id = tab.GetString("id");
    std::string label = tab.GetString("label");
    if (id.empty() || label.empty()) continue;
    bool selected = (id == active_tab);

    MUXC::Button btn;
    const bool general = active_tab == "general";
    btn.MinHeight(general && !selected ? 35.0 : 37.0);
    if (general) btn.Margin(MUX::Thickness{0, 0, 0, 2});
    btn.Padding(MUX::Thickness{12, 4, 12, 4});
    btn.CornerRadius(UniformRadius(10.0));
    btn.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
    btn.HorizontalContentAlignment(MUX::HorizontalAlignment::Left);
    const auto& color = selected ? kSettingsText : kSettingsSecondary;
    StyleFlatButton(btn, selected ? kSettingsCard : kSettingsClear,
                    kSettingsFill, kSettingsHover, color, kSettingsText, kSettingsText);
    btn.BorderThickness(MUX::Thickness{1, 1, 1, 1});
    if (selected) {
      btn.BorderBrush(Brush(kSettingsBorder));
      selected_button = btn;
    }
    btn.Content(MakeText(label, 14.0, selected ? kWeightBold : kWeightNormal, color, true));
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
    if (id == "account") {
      g_settings.tabs_host.Children().InsertAt(0, btn);
    } else {
      g_settings.tabs_host.Children().Append(btn);
    }
  }
  if (restore_focus && selected_button) selected_button.Focus(MUX::FocusState::Programmatic);
}

void AppendCards(const MdJsonValue& state, const MdJsonValue& groups, bool has_lock) {
  const auto cards = PlaceCards(state, groups);
  const auto native_grant = state.GetBool("nativeCoreSettingsGrant");
  const auto on_right = [](const SettingsCard& card) { return card.column == 1; };
  const auto right_count = std::count_if(cards.begin(), cards.end(), on_right);
  if (right_count == 0 || static_cast<size_t>(right_count) == cards.size()) {
    for (const auto& card : cards) {
      g_settings.groups_host.Children().Append(BuildGroup(card, has_lock, native_grant));
    }
    return;
  }
  MUXC::Grid columns;
  columns.ColumnSpacing(16.0);
  AddColumn(columns, {1.0, MUX::GridUnitType::Star});
  AddColumn(columns, {1.0, MUX::GridUnitType::Star});
  for (int i = 0; i < 2; ++i) {
    MUXC::RowDefinition definition;
    definition.Height(MUX::GridLengthHelper::Auto());
    columns.RowDefinitions().Append(definition);
  }
  MUXC::StackPanel left;
  MUXC::StackPanel right;
  left.Spacing(14.0);
  right.Spacing(14.0);
  MUXC::Grid::SetColumn(right, 1);
  columns.Children().Append(left);
  columns.Children().Append(right);
  for (const auto& card : cards) {
    auto column = on_right(card) ? right : left;
    column.Children().Append(BuildGroup(card, has_lock, native_grant));
  }
  columns.SizeChanged([](winrt::Windows::Foundation::IInspectable const& sender,
                         MUX::SizeChangedEventArgs const& args) {
    if ((args.NewSize().Width < 780) == (args.PreviousSize().Width < 780) &&
        args.PreviousSize().Width != 0) return;
    auto grid = sender.as<MUXC::Grid>();
    auto first = grid.Children().GetAt(0).as<MUX::FrameworkElement>();
    auto second = grid.Children().GetAt(1).as<MUX::FrameworkElement>();
    const bool narrow = args.NewSize().Width < 780;
    grid.ColumnSpacing(narrow ? 0.0 : 16.0);
    grid.RowSpacing(narrow ? 14.0 : 0.0);
    MUXC::Grid::SetColumnSpan(first, narrow ? 2 : 1);
    MUXC::Grid::SetColumn(second, narrow ? 0 : 1);
    MUXC::Grid::SetColumnSpan(second, narrow ? 2 : 1);
    MUXC::Grid::SetRow(second, narrow ? 1 : 0);
  });
  g_settings.groups_host.Children().Append(columns);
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
          break;
        }
      } else if (!kv.second.secure && kv.second.text_box) {
        if (kv.second.text_box.FocusState() != MUX::FocusState::Unfocused) {
          focused_field_id = kv.first;
          sel_start = kv.second.text_box.SelectionStart();
          sel_len = kv.second.text_box.SelectionLength();
          focused_is_text = true;
          break;
        }
      }
    } catch (...) {
    }
  }
  for (const auto& kv : g_settings.fields) {
    if (kv.second.secure) {
      DetachFieldControl(kv.second.pass_box);
    } else {
      DetachFieldControl(kv.second.text_box);
    }
  }

  g_settings.proxy_button = {};
  g_settings.groups_host.Children().Clear();

  const MdJsonValue* lock = state.Find("lock");
  bool has_lock = lock && lock->IsObject();
  if (has_lock) g_settings.groups_host.Children().Append(BuildLockBanner(*lock));

  if (const MdJsonValue* groups = state.Find("groups");
      groups && groups->IsArray()) {
    AppendCards(state, *groups, has_lock);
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
  AddColumn(root, {204.0, MUX::GridUnitType::Pixel});
  AddColumn(root, {1.0, MUX::GridUnitType::Star});

  MUXC::RowDefinition r0;
  r0.Height(MUX::GridLength{64.0, MUX::GridUnitType::Pixel});
  MUXC::RowDefinition r1;
  r1.Height(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  root.RowDefinitions().Append(r0);
  root.RowDefinitions().Append(r1);

  MUXC::StackPanel header;
  header.Orientation(MUXC::Orientation::Horizontal);
  header.Margin(MUX::Thickness{28, 0, 28, 0});
  header.Spacing(14.0);
  header.VerticalAlignment(MUX::VerticalAlignment::Center);
  MUXC::Grid::SetColumnSpan(header, 2);
  g_settings.back = MUXC::Button();
  g_settings.title = MakeText("", 20.0, kWeightBold, kSettingsText);
  g_settings.title.VerticalAlignment(MUX::VerticalAlignment::Center);
  header.Children().Append(g_settings.back);
  header.Children().Append(g_settings.title);

  MUXC::ScrollViewer navigation;
  navigation.VerticalScrollBarVisibility(MUXC::ScrollBarVisibility::Auto);
  navigation.HorizontalScrollBarVisibility(MUXC::ScrollBarVisibility::Disabled);
  navigation.HorizontalContentAlignment(MUX::HorizontalAlignment::Stretch);
  MUXC::Grid::SetRow(navigation, 1);
  MUXC::StackPanel tabs_host;
  tabs_host.Margin(MUX::Thickness{28, 4, 0, 24});
  navigation.Content(tabs_host);

  MUXC::ScrollViewer scroll;
  scroll.VerticalScrollBarVisibility(MUXC::ScrollBarVisibility::Auto);
  scroll.HorizontalScrollBarVisibility(MUXC::ScrollBarVisibility::Disabled);
  scroll.HorizontalContentAlignment(MUX::HorizontalAlignment::Stretch);
  MUXC::Grid::SetRow(scroll, 1);
  MUXC::Grid::SetColumn(scroll, 1);

  MUXC::StackPanel groups_host;
  groups_host.Padding(MUX::Thickness{24, 4, 28, 24});
  groups_host.Spacing(14.0);
  scroll.Content(groups_host);

  root.Children().Append(header);
  root.Children().Append(navigation);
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
  g_settings.back = nullptr;
  g_settings.title = nullptr;
  g_settings.tabs_host = nullptr;
  g_settings.scroll = nullptr;
  g_settings.groups_host = nullptr;
  g_settings.brushes.clear();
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
      g_settings.back = fe.FindName(L"SettingsBack").try_as<MUXC::Button>();
      g_settings.title = fe.FindName(L"SettingsTitle").try_as<MUXC::TextBlock>();
      g_settings.tabs_host =
          fe.FindName(L"TabsHost").try_as<MUXC::StackPanel>();
      g_settings.scroll =
          fe.FindName(L"SettingsScroll").try_as<MUXC::ScrollViewer>();
      g_settings.groups_host =
          fe.FindName(L"GroupsHost").try_as<MUXC::StackPanel>();
    }
    if (!g_settings.root || !g_settings.back || !g_settings.title ||
        !g_settings.tabs_host || !g_settings.scroll || !g_settings.groups_host) {
      fe = BuildFallbackSettingsRoot();
    }
    auto back = g_settings.back;
    back.Width(36.0);
    back.Height(36.0);
    back.Padding(MUX::Thickness{0, 0, 0, 0});
    back.CornerRadius(UniformRadius(8.0));
    back.Content(MakeIcon("chevron.left", 14.0, kSettingsText));
    StyleSecondaryButton(back);
    back.Click([](auto const&, auto const&) {
      if (g_settings.open && g_settings.hwnd) {
        PostMessageW(g_settings.hwnd, WM_CLOSE, 0, 0);
      }
    });
    g_settings.title.FontFamily(UiFont());
    g_settings.title.Foreground(Brush(kSettingsText));
    g_settings.root.Background(Brush(kSettingsCanvas));
    RegisterAppearanceRoot(g_settings.root, [hwnd](bool) {
      if (g_settings.hwnd == hwnd) RefreshSettingsAppearance(hwnd);
    });
    RefreshSettingsAppearance(hwnd);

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
    if (auto first = MUX::Input::FocusManager::FindFirstFocusableElement(g_settings.tabs_host)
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
    const auto wide = Utf8ToWide(title);
    SetWindowTextW(g_settings.hwnd, wide.c_str());
    g_settings.title.Text(wide);
  }
  if (changed("back") || changed("title")) {
    auto back = state.GetString("back", SettingsLabel(title, "返回", "返回", "Back"));
    SetTooltipIfNonEmpty(g_settings.back, back);
    MUXAP::AutomationProperties::SetName(g_settings.back, Utf8ToWide(back));
  }

  std::string tab = state.GetString("tab");
  bool tab_switched = (tab != g_settings.active_tab);
  g_settings.active_tab = tab;
  if (tab_switched) RefreshSettingsAppearance(g_settings.hwnd);

  BuildingScope scope;
  if (tab_switched || changed("tabs")) RebuildTabs(state, tab);
  if (readback || tab_switched || changed("groups") || changed("lock") ||
      changed("nativeCoreSettingsGrant") || changed("title")) {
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
