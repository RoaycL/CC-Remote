#include "pch.h"

#include "md_session_palette.h"

#include "md_json.h"
#include "md_symbols.h"
#include "md_winui_internal.h"
#include "md_status_dialogs.h"
#include "md_session_cards.h"

namespace md_winui_internal {
namespace {

namespace MUXH = winrt::Microsoft::UI::Xaml::Hosting;
namespace WSS = winrt::Windows::Storage::Streams;
namespace WSys = winrt::Windows::System;

constexpr wchar_t kAlertWindowClass[] = L"MyDeskWinuiStackedAlert";
constexpr wchar_t kMenuHostWindowClass[] = L"MyDeskWinuiMenuHost";
constexpr wchar_t kToastWindowClass[] = L"MyDeskWinuiSessionToast";

// UU Windows 4.50 dialog / toast specific palette (shared tokens in
// md_winui_internal.h).
constexpr WUI::Color kColorSecBtnBg{255, 0xFF, 0xFF, 0xFF};
constexpr WUI::Color kColorSecBtnHover{255, 0xF2, 0xF4, 0xF7};
constexpr WUI::Color kColorSecBtnPressed{255, 0xE4, 0xE8, 0xEE};
constexpr WUI::Color kColorSecBtnBorder{255, 0xD0, 0xD4, 0xDC};
constexpr WUI::Color kColorKeycapBg{255, 0xF2, 0xF4, 0xF7};
constexpr WUI::Color kColorKeycapBorder{255, 0xD5, 0xDA, 0xE2};
constexpr WUI::Color kColorCodeBg{255, 0xF4, 0xF5, 0xF7};
constexpr WUI::Color kColorCodeBorder{255, 0xE5, 0xE6, 0xEB};
constexpr WUI::Color kColorStatusOk{255, 0x2E, 0x9F, 0x5B};
constexpr WUI::Color kColorStatusWarn{255, 0xE0, 0x8A, 0x1E};
constexpr WUI::Color kColorToastBg{0xE6, 0x22, 0x25, 0x2A};
constexpr WUI::Color kColorToastBorder{0x24, 0xFF, 0xFF, 0xFF};
constexpr WUI::Color kColorCaptureBorderEmpty{0x0F, 0x00, 0x00, 0x00};

using GetDpiForWindowFn = UINT(WINAPI*)(HWND);
using AdjustWindowRectExForDpiFn = BOOL(WINAPI*)(LPRECT, DWORD, BOOL, DWORD, UINT);
using DwmSetWindowAttributeFn = HRESULT(WINAPI*)(HWND, DWORD, LPCVOID, DWORD);

UINT QueryDpi(HWND hwnd) {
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

void AdjustRectDpi(RECT* rc, DWORD style, DWORD ex_style, UINT dpi) {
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

void TryLightTitleBar(HWND hwnd) {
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

void CopyOwnerIcons(HWND dst_hwnd, HWND owner_hwnd) {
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

bool IsHwndOrChildLocal(HWND ancestor, HWND target) {
  if (!ancestor || !target) {
    return false;
  }
  return target == ancestor || IsChild(ancestor, target) != FALSE;
}

RECT GetMonitorBoundsForWindow(HWND owner, bool full_monitor) {
  HMONITOR mon =
      (owner && IsWindow(owner))
          ? MonitorFromWindow(owner, MONITOR_DEFAULTTONEAREST)
          : MonitorFromPoint(POINT{0, 0}, MONITOR_DEFAULTTOPRIMARY);
  MONITORINFO mi{};
  mi.cbSize = sizeof(mi);
  if (mon && GetMonitorInfoW(mon, &mi)) {
    return full_monitor ? mi.rcMonitor : mi.rcWork;
  }
  return RECT{0, 0, 1920, 1080};
}

void ComputeCenteredAlertRect(HWND owner,
                              int logical_w,
                              int logical_h,
                              DWORD style,
                              DWORD ex_style,
                              UINT dpi,
                              RECT* out_rect) {
  int client_w = MulDiv(logical_w, static_cast<int>(dpi), 96);
  int client_h = MulDiv(logical_h, static_cast<int>(dpi), 96);
  RECT adj{0, 0, client_w, client_h};
  AdjustRectDpi(&adj, style, ex_style, dpi);
  int win_w = adj.right - adj.left;
  int win_h = adj.bottom - adj.top;

  RECT work = GetMonitorBoundsForWindow(owner, /*full_monitor=*/false);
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

int EstimateMessageHeightDip(std::string_view msg, double inner_w) {
  if (msg.empty()) {
    return 0;
  }
  double max_line_w = std::max(160.0, inner_w);
  double cur_w = 0.0;
  int lines = 1;
  size_t i = 0;
  while (i < msg.size()) {
    unsigned char c = static_cast<unsigned char>(msg[i]);
    if (c == '\n') {
      ++lines;
      cur_w = 0.0;
      ++i;
      continue;
    }
    if (c == '\r') {
      ++i;
      continue;
    }
    double glyph_w = 7.5;
    size_t step = 1;
    if (c >= 0xF0) {
      glyph_w = 14.0;
      step = 4;
    } else if (c >= 0xE0) {
      glyph_w = 13.5;
      step = 3;
    } else if (c >= 0xC0) {
      glyph_w = 9.0;
      step = 2;
    }
    if (cur_w + glyph_w > max_line_w) {
      ++lines;
      cur_w = glyph_w;
    } else {
      cur_w += glyph_w;
    }
    i += step;
  }
  return std::min(260, lines * 20 + 8);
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

MUXC::Border MakeKeycap(std::string_view key, bool large) {
  MUXC::Border cap;
  if (large) {
    cap.Background(Brush(kColorAccentSoft));
    cap.BorderBrush(Brush(WUI::Color{0x40, 0x3A, 0x7B, 0xFC}));
    cap.BorderThickness(MUX::Thickness{0, 0, 0, 2});
    cap.CornerRadius(UniformRadius(6.0));
    cap.Padding(MUX::Thickness{10, 4, 10, 4});
    cap.MinWidth(34.0);
    cap.Height(34.0);
    cap.VerticalAlignment(MUX::VerticalAlignment::Center);
    auto tb = MakeText(key, 16.0, kWeightSemiBold, kColorAccent);
    tb.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    tb.VerticalAlignment(MUX::VerticalAlignment::Center);
    cap.Child(tb);
  } else {
    cap.Background(Brush(kColorKeycapBg));
    cap.BorderBrush(Brush(kColorKeycapBorder));
    cap.BorderThickness(MUX::Thickness{1, 1, 1, 2});
    cap.CornerRadius(UniformRadius(4.0));
    cap.Padding(MUX::Thickness{7, 2, 7, 2});
    cap.MinWidth(24.0);
    cap.VerticalAlignment(MUX::VerticalAlignment::Center);
    auto tb = MakeText(key, 12.0, kWeightSemiBold, kColorTextPrimary);
    tb.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    cap.Child(tb);
  }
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

void StyleDangerButton(MUXC::Button const& btn) {
  StyleFlatButton(btn, kColorDanger, kColorDangerHover, kColorDangerPressed,
                  kColorWhite, kColorWhite, kColorWhite);
  auto res = btn.Resources();
  res.Insert(winrt::box_value(L"ButtonBackgroundDisabled"),
             Brush(kColorDangerSoft));
  res.Insert(winrt::box_value(L"ButtonForegroundDisabled"),
             Brush(kColorDanger));
}

void StyleToggleSwitch(MUXC::ToggleSwitch const& sw) {
  auto res = sw.Resources();
  res.Insert(winrt::box_value(L"ToggleSwitchFillOn"), Brush(kColorAccent));
  res.Insert(winrt::box_value(L"ToggleSwitchFillOnPointerOver"),
             Brush(kColorAccentHover));
  res.Insert(winrt::box_value(L"ToggleSwitchFillOnPressed"),
             Brush(kColorAccentPressed));
}

void DetachElement(MUX::FrameworkElement const& elem) {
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

// ---------------------------------------------------------------------------
// Captcha base64 PNG cache (shared by sheet field rows with "image")
// ---------------------------------------------------------------------------

struct CaptchaCacheEntry {
  std::string b64;
  MUXImaging::BitmapImage bitmap{nullptr};
};

std::vector<CaptchaCacheEntry> g_captcha_cache;

MUXImaging::BitmapImage LookupCaptchaCache(std::string_view b64) {
  for (const auto& entry : g_captcha_cache) {
    if (entry.b64 == b64 && entry.bitmap) {
      return entry.bitmap;
    }
  }
  return nullptr;
}

void StoreCaptchaCache(std::string b64, MUXImaging::BitmapImage const& bmp) {
  if (b64.empty() || !bmp) {
    return;
  }
  for (auto& entry : g_captcha_cache) {
    if (entry.b64 == b64) {
      entry.bitmap = bmp;
      return;
    }
  }
  if (g_captcha_cache.size() >= 4) {
    g_captcha_cache.erase(g_captcha_cache.begin());
  }
  g_captcha_cache.push_back(CaptchaCacheEntry{std::move(b64), bmp});
}

void DecodeCaptchaAsync(std::string b64, MUXC::Image const& target_image) {
  auto alive = GetLifetime();
  auto dq = GetDispatcherQueue();
  if (!alive || !dq || b64.empty()) {
    return;
  }
  std::vector<uint8_t> bytes;
  if (!MdBase64Decode(b64, &bytes) || bytes.empty()) {
    return;
  }
  auto weak_img = winrt::make_weak(target_image);
  try {
    WSS::InMemoryRandomAccessStream stream;
    WSS::DataWriter writer(stream.GetOutputStreamAt(0));
    writer.WriteBytes(winrt::array_view<uint8_t const>(
        bytes.data(), bytes.data() + bytes.size()));
    auto store_op = writer.StoreAsync();
    store_op.Completed([writer, stream, dq, alive, weak_img,
                        b64 = std::move(b64)](
                           auto const& op,
                           winrt::Windows::Foundation::AsyncStatus status) {
      if (status != winrt::Windows::Foundation::AsyncStatus::Completed ||
          !alive->load()) {
        return;
      }
      try {
        (void)op.GetResults();
        writer.DetachStream();
        stream.Seek(0);
      } catch (...) {
        return;
      }
      dq.TryEnqueue([stream, alive, weak_img, b64 = std::move(b64)]() mutable {
        if (!alive->load()) {
          return;
        }
        try {
          MUXImaging::BitmapImage bmp;
          bmp.DecodePixelWidth(192);
          bmp.SetSource(stream);
          StoreCaptchaCache(std::move(b64), bmp);
          if (auto img = weak_img.get()) {
            img.Source(bmp);
          }
        } catch (...) {
        }
      });
    });
  } catch (...) {
  }
}

// ---------------------------------------------------------------------------
// 1. Form Sheets (MdFormSheet / MdForm via WinUI ContentDialog)
// ---------------------------------------------------------------------------

struct MainWindowModalHost {
  MUXH::DesktopWindowXamlSource source{nullptr};
  HWND owner_hwnd = nullptr;
  HWND return_focus = nullptr;

  ~MainWindowModalHost() { Close(); }

  MUX::XamlRoot Open(HWND owner = GetHostHwnd()) {
    // The page XamlRoot excludes the sidebar and title bar.
    owner_hwnd = owner;
    return_focus = GetFocus();
    source = MUXH::DesktopWindowXamlSource();
    source.Initialize(winrt::Microsoft::UI::GetWindowIdFromWindow(owner));
    MUXC::Grid root;
    root.Background(Brush(kColorTransparent));
    source.Content(root);
    auto bridge = source.SiteBridge();
    bridge.ResizePolicy(winrt::Microsoft::UI::Content::ContentSizePolicy::
                            ResizeContentToParentWindow);
    bridge.MoveInZOrderAtTop();
    bridge.Show();
    return root.XamlRoot();
  }

  void Close() {
    auto closing = std::exchange(source, nullptr);
    HWND owner = std::exchange(owner_hwnd, nullptr);
    HWND focus = std::exchange(return_focus, nullptr);
    if (!closing) return;
    try {
      closing.Close();
    } catch (const winrt::hresult_error& e) {
      LogHresult("Closing main window modal source failed", e.code());
    }
    if (IsHwndOrChildLocal(owner, GetActiveWindow()) &&
        IsHwndOrChildLocal(owner, focus)) {
      SetFocus(focus);
    }
  }
};

enum class SheetTarget {
  Main = 0,
  Settings = 1,
};

enum class AccountSheetKind { None, Login, Register };

constexpr WUI::Color kAccountInk{255, 0x1C, 0x23, 0x20};
constexpr WUI::Color kAccountSecondary{255, 0x5C, 0x66, 0x60};
constexpr WUI::Color kAccountMuted{255, 0x8A, 0x93, 0x8D};
constexpr WUI::Color kAccountField{255, 0xF3, 0xF4, 0xF1};
constexpr WUI::Color kAccountBorder{255, 0xE2, 0xE5, 0xE0};
constexpr WUI::Color kAccountAccent{255, 0x16, 0x82, 0x5D};
constexpr WUI::Color kAccountAccentHover{255, 0x12, 0x72, 0x51};
constexpr WUI::Color kAccountAccentPressed{255, 0x0F, 0x60, 0x45};
constexpr WUI::Color kAccountSecondaryButton{255, 0xE6, 0xE8, 0xE3};
constexpr WUI::Color kAccountCaptcha{255, 0xE9, 0xEC, 0xE6};

struct SheetField {
  std::string rev;
  bool secure = false;
  bool live = false;
  MUXC::TextBox text_box{nullptr};
  MUXC::PasswordBox pass_box{nullptr};
};

struct SheetSlot {
  bool dialog_showing = false;
  bool programmatic_close = false;
  bool notify_on_close = false;
  bool building = false;
  bool capture = false;
  bool has_buttons = false;
  bool cancel_btn_enabled = false;
  bool primary_btn_enabled = false;
  uint64_t generation = 0;
  AccountSheetKind account = AccountSheetKind::None;

  std::string token;
  std::string cancel_btn_id;
  std::string primary_btn_id;
  std::string last_state_sig;

  MainWindowModalHost window_modal;
  MUXC::ContentDialog dialog{nullptr};
  MUXC::Grid container{nullptr};
  MUXC::StackPanel title_row{nullptr};
  MUXC::TextBlock message_text{nullptr};
  MUXC::ScrollViewer body_scroll{nullptr};
  MUXC::StackPanel groups_host{nullptr};
  MUXC::TextBlock error_text{nullptr};
  MUXC::Grid buttons_row{nullptr};
  MUXC::ContentControl capture_focus_host{nullptr};
  MUXC::ProgressBar download_progress{nullptr};
  MUXC::TextBlock download_text{nullptr};
  MUXC::TextBlock download_percent{nullptr};

  MUXC::ContentDialog::Closing_revoker closing_revoker;
  MUXC::ContentDialog::Opened_revoker opened_revoker;
  MUX::UIElement::PreviewKeyDown_revoker key_down_revoker;
  MUX::UIElement::PreviewKeyUp_revoker key_up_revoker;

  std::unordered_map<std::string, SheetField> fields;
  std::vector<std::string> field_order;

  bool has_pending = false;
  MdJsonValue pending_state;
};

SheetSlot g_sheets[2];

SheetSlot& SlotFor(SheetTarget target) {
  return g_sheets[static_cast<int>(target)];
}

struct SheetBuildingScope {
  SheetSlot& slot;
  bool prev = false;
  explicit SheetBuildingScope(SheetSlot& s) : slot(s), prev(s.building) {
    slot.building = true;
  }
  ~SheetBuildingScope() { slot.building = prev; }
};

bool IsAlertContentDialogShowingOnMain();

std::string BuildSheetFieldsJson(const SheetSlot& slot,
                                 std::string_view live_field_id = {}) {
  std::string json = "{";
  if (!live_field_id.empty()) {
    json += "\"id\":\"";
    json += MdJsonEscape(live_field_id);
    json += "\",";
  }
  json += "\"fields\":{";
  bool first = true;
  for (const auto& kv : slot.fields) {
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

bool IsModifierVirtualKey(WSys::VirtualKey vk) {
  switch (vk) {
    case WSys::VirtualKey::Control:
    case WSys::VirtualKey::LeftControl:
    case WSys::VirtualKey::RightControl:
    case WSys::VirtualKey::Menu:
    case WSys::VirtualKey::LeftMenu:
    case WSys::VirtualKey::RightMenu:
    case WSys::VirtualKey::Shift:
    case WSys::VirtualKey::LeftShift:
    case WSys::VirtualKey::RightShift:
    case WSys::VirtualKey::LeftWindows:
    case WSys::VirtualKey::RightWindows:
      return true;
    default:
      return false;
  }
}

std::string BuildCaptureModsJson() {
  bool ctrl = (GetKeyState(VK_CONTROL) & 0x8000) != 0;
  bool alt = (GetKeyState(VK_MENU) & 0x8000) != 0;
  bool shift = (GetKeyState(VK_SHIFT) & 0x8000) != 0;
  bool win = ((GetKeyState(VK_LWIN) | GetKeyState(VK_RWIN)) & 0x8000) != 0;

  // On Windows keyboards with AltGr, pressing AltGr sets both LCtrl and RAlt.
  bool alt_gr = ((GetKeyState(VK_RMENU) & 0x8000) != 0) &&
                ((GetKeyState(VK_LCONTROL) & 0x8000) != 0);
  if (alt_gr) {
    ctrl = false;
    alt = false;
  }

  std::string out = "[";
  bool first = true;
  auto add = [&](const char* name) {
    if (!first) out.push_back(',');
    first = false;
    out.push_back('"');
    out += name;
    out.push_back('"');
  };
  if (win) add("cmd");
  if (ctrl) add("ctrl");
  if (alt) add("alt");
  if (shift) add("shift");
  out.push_back(']');
  return out;
}

std::string VirtualKeyFallbackChars(WSys::VirtualKey vk) {
  UINT code = static_cast<UINT>(vk);
  UINT ch = MapVirtualKeyW(code, MAPVK_VK_TO_CHAR) & 0xFFFFu;
  if (ch >= 0x20 && ch < 0x7F) {
    char c = static_cast<char>(ch);
    return std::string(1, c);
  }
  return {};
}

void HandleSheetCaptureKey(SheetTarget target,
                           MUXI::KeyRoutedEventArgs const& args,
                           bool is_down) {
  auto& slot = SlotFor(target);
  if (!slot.capture || slot.token.empty()) {
    return;
  }
  auto vk = args.Key();
  if (is_down && vk == WSys::VirtualKey::Escape) {
    // Let ContentDialog handle Esc to trigger the cancel button.
    return;
  }
  auto status = args.KeyStatus();
  if (is_down && status.WasKeyDown) {
    args.Handled(true);
    return;
  }

  bool is_mod = IsModifierVirtualKey(vk);
  if (!is_down && !is_mod) {
    return;
  }

  args.Handled(true);
  bool alt_gr = ((GetKeyState(VK_RMENU) & 0x8000) != 0) &&
                ((GetKeyState(VK_LCONTROL) & 0x8000) != 0);

  std::string json = "{\"mods\":";
  json += BuildCaptureModsJson();
  if (is_down && !is_mod) {
    int scan = static_cast<int>(status.ScanCode) |
               (status.IsExtendedKey ? 0xE000 : 0);
    json += ",\"keyCode\":";
    json += std::to_string(scan);
    std::string chars = VirtualKeyFallbackChars(vk);
    if (!chars.empty()) {
      json += ",\"chars\":\"";
      json += MdJsonEscape(chars);
      json.push_back('"');
    }
    if (alt_gr) {
      json += ",\"altGr\":true";
    }
  }
  json.push_back('}');
  EmitSheetEvent(slot.token, "key", json);
}

MUXC::Button MakeSheetRowButton(SheetTarget target,
                                const MdJsonValue& spec,
                                bool locked) {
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

  btn.Click([target, id](winrt::Windows::Foundation::IInspectable const&,
                         MUX::RoutedEventArgs const&) {
    try {
      auto& slot = SlotFor(target);
      if (slot.building || slot.token.empty() || id.empty()) {
        return;
      }
      EmitSheetEvent(slot.token, id, BuildSheetFieldsJson(slot));
    } catch (...) {
    }
  });
  return btn;
}

void AppendSheetButtons(SheetTarget target,
                        MUXC::StackPanel const& host,
                        const MdJsonValue* buttons_arr,
                        bool locked) {
  if (!buttons_arr || !buttons_arr->IsArray()) {
    return;
  }
  for (const auto& spec : buttons_arr->array_val) {
    if (!spec.IsObject()) {
      continue;
    }
    host.Children().Append(MakeSheetRowButton(target, spec, locked));
  }
}

struct AccountFieldLabels {
  std::string label;
  std::string placeholder;
};

MUX::UIElement BuildSheetFieldRow(SheetTarget target,
                                  const MdJsonValue& row,
                                  bool locked,
                                  const AccountFieldLabels* account = nullptr) {
  auto& slot = SlotFor(target);
  std::string id = row.GetString("id");
  std::string label = account ? std::string{} : row.GetString("label");
  std::string placeholder =
      account ? account->placeholder : row.GetString("placeholder");
  std::string value = row.GetString("value");
  std::string rev = row.GetString("rev");
  bool secure = row.GetBool("secure", false);
  bool live = row.GetBool("live", false);
  int64_t max_len = row.GetInt("maxLength", 0);
  if (max_len < 0) max_len = 0;

  bool has_image = (row.Find("image") != nullptr) ||
                   (row.Find("imageText") != nullptr);

  if (!id.empty()) {
    slot.field_order.push_back(id);
  }

  MUXC::Grid grid;
  if (!account) {
    grid.Padding(MUX::Thickness{14, 9, 14, 9});
    grid.MinHeight(48.0);
  }

  int col_field = 0;
  if (!label.empty()) {
    MUXC::ColumnDefinition c_lbl;
    c_lbl.Width(MUX::GridLength{108.0, MUX::GridUnitType::Pixel});
    grid.ColumnDefinitions().Append(c_lbl);
    col_field = 1;
  }
  MUXC::ColumnDefinition c_fld;
  c_fld.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  grid.ColumnDefinitions().Append(c_fld);
  int col_img = col_field + 1;
  if (has_image) {
    MUXC::ColumnDefinition c_img;
    c_img.Width(MUX::GridLengthHelper::Auto());
    grid.ColumnDefinitions().Append(c_img);
  }

  if (!label.empty()) {
    auto lbl = MakeText(label, 13.0, kWeightMedium, kColorTextPrimary, true);
    lbl.VerticalAlignment(MUX::VerticalAlignment::Center);
    lbl.Margin(MUX::Thickness{0, 0, 10, 0});
    MUXC::Grid::SetColumn(lbl, 0);
    grid.Children().Append(lbl);
  }

  auto it = slot.fields.find(id);
  bool need_create = (it == slot.fields.end()) ||
                     (it->second.secure != secure) ||
                     (secure ? !it->second.pass_box : !it->second.text_box);
  if (need_create) {
    SheetField entry;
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
      if (account) {
        pb.PasswordChar(L"\u2022");
        if (id == "confirm") {
          pb.PasswordRevealMode(MUXC::PasswordRevealMode::Hidden);
        }
      }
      pb.Password(Utf8ToWide(value));
      pb.PasswordChanged([target, id](
                             winrt::Windows::Foundation::IInspectable const&,
                             MUX::RoutedEventArgs const&) {
        try {
          auto& s = SlotFor(target);
          if (s.building || s.token.empty()) return;
          auto fit = s.fields.find(id);
          if (fit == s.fields.end() || !fit->second.live) return;
          EmitSheetEvent(s.token, "_field", BuildSheetFieldsJson(s, id));
        } catch (...) {
        }
      });
      pb.KeyDown([target](winrt::Windows::Foundation::IInspectable const&,
                          MUXI::KeyRoutedEventArgs const& args) {
        try {
          if (args.Key() != WSys::VirtualKey::Enter) return;
          auto& s = SlotFor(target);
          if (s.capture || s.token.empty() || !s.primary_btn_enabled ||
              s.primary_btn_id.empty()) {
            return;
          }
          args.Handled(true);
          EmitSheetEvent(s.token, s.primary_btn_id, BuildSheetFieldsJson(s));
        } catch (...) {
        }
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
      tb.TextChanged([target, id](
                         winrt::Windows::Foundation::IInspectable const&,
                         MUXC::TextChangedEventArgs const&) {
        try {
          auto& s = SlotFor(target);
          if (s.building || s.token.empty()) return;
          auto fit = s.fields.find(id);
          if (fit == s.fields.end() || !fit->second.live) return;
          EmitSheetEvent(s.token, "_field", BuildSheetFieldsJson(s, id));
        } catch (...) {
        }
      });
      tb.KeyDown([target](winrt::Windows::Foundation::IInspectable const&,
                          MUXI::KeyRoutedEventArgs const& args) {
        try {
          if (args.Key() != WSys::VirtualKey::Enter) return;
          auto& s = SlotFor(target);
          if (s.capture || s.token.empty() || !s.primary_btn_enabled ||
              s.primary_btn_id.empty()) {
            return;
          }
          args.Handled(true);
          EmitSheetEvent(s.token, s.primary_btn_id, BuildSheetFieldsJson(s));
        } catch (...) {
        }
      });
      entry.text_box = tb;
    }
    it = slot.fields.insert_or_assign(id, std::move(entry)).first;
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
    DetachElement(pb);
    pb.PlaceholderText(Utf8ToWide(placeholder));
    pb.MaxLength(static_cast<int32_t>(max_len));
    pb.IsEnabled(!locked);
    control = pb;
  } else {
    auto tb = it->second.text_box;
    DetachElement(tb);
    tb.PlaceholderText(Utf8ToWide(placeholder));
    tb.MaxLength(static_cast<int32_t>(max_len));
    tb.IsEnabled(!locked);
    control = tb;
  }

  MUXC::Grid::SetColumn(control, col_field);
  if (account) {
    auto input = control.as<MUXC::Control>();
    input.Height(id == "email" || has_image ? 40.0 : 41.0);
    input.FontSize(14.0);
    input.Foreground(Brush(kAccountInk));
    input.Background(Brush(kAccountField));
    input.BorderBrush(Brush(kAccountBorder));
    input.CornerRadius(UniformRadius(10.0));
    input.Padding(MUX::Thickness{12, 8, 10, 8});
    MUX::Automation::AutomationProperties::SetName(input,
                                                   Utf8ToWide(account->label));
  }
  grid.Children().Append(control);

  if (has_image) {
    std::string image_b64 = row.GetString("image");
    std::string image_text = row.GetString("imageText");
    std::string image_id = row.GetString("imageId");
    std::string image_tip = row.GetString("imageTip");
    bool image_enabled = !locked && row.GetBool("imageEnabled", true);

    MUXC::Button img_btn;
    img_btn.Width(100.0);
    img_btn.Height(34.0);
    img_btn.Margin(MUX::Thickness{8, 0, 0, 0});
    img_btn.Padding(MUX::Thickness{2, 2, 2, 2});
    img_btn.CornerRadius(UniformRadius(4.0));
    img_btn.Background(Brush(kColorCodeBg));
    img_btn.BorderBrush(Brush(kColorCodeBorder));
    img_btn.BorderThickness(MUX::Thickness{1, 1, 1, 1});
    img_btn.IsEnabled(image_enabled);
    SetTooltipIfNonEmpty(img_btn, image_tip);
    if (account) {
      img_btn.Width(96.0);
      img_btn.Height(40.0);
      img_btn.CornerRadius(UniformRadius(8.0));
      StyleFlatButton(img_btn, kAccountCaptcha, kAccountBorder,
                      kAccountSecondaryButton, kAccountSecondary,
                      kAccountInk, kAccountInk);
      img_btn.IsTabStop(false);
      MUX::Automation::AutomationProperties::SetName(img_btn,
                                                    Utf8ToWide(image_tip));
    }

    if (!image_b64.empty()) {
      MUXC::Image img;
      img.Width(94.0);
      img.Height(28.0);
      img.Stretch(MUXMedia::Stretch::Uniform);
      if (auto cached = LookupCaptchaCache(image_b64)) {
        img.Source(cached);
      } else {
        DecodeCaptchaAsync(image_b64, img);
      }
      img_btn.Content(img);
    } else {
      auto txt = MakeText(image_text, 12.0, kWeightNormal,
                          account ? kAccountSecondary : kColorAccent);
      txt.HorizontalAlignment(MUX::HorizontalAlignment::Center);
      txt.VerticalAlignment(MUX::VerticalAlignment::Center);
      img_btn.Content(txt);
    }

    img_btn.Click([target, image_id](
                      winrt::Windows::Foundation::IInspectable const&,
                      MUX::RoutedEventArgs const&) {
      try {
        auto& s = SlotFor(target);
        if (s.building || s.token.empty() || image_id.empty()) return;
        EmitSheetEvent(s.token, image_id, BuildSheetFieldsJson(s));
      } catch (...) {
      }
    });
    MUXC::Grid::SetColumn(img_btn, col_img);
    grid.Children().Append(img_btn);
  }

  return grid;
}

MUX::UIElement BuildSheetInfoRow(SheetTarget target,
                                 const MdJsonValue& row,
                                 bool locked) {
  MUXC::Grid grid;
  grid.Padding(MUX::Thickness{14, 10, 14, 10});
  grid.MinHeight(42.0);

  MUXC::ColumnDefinition c0;
  c0.Width(MUX::GridLength{92.0, MUX::GridUnitType::Pixel});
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
  lbl.Margin(MUX::Thickness{0, 0, 10, 0});
  MUXC::Grid::SetColumn(lbl, 0);
  grid.Children().Append(lbl);

  WUI::Color val_color = (row.GetString("color") == "online")
                             ? kColorOnlineChipText
                             : kColorTextPrimary;
  auto val =
      MakeText(row.GetString("value"), 13.0, kWeightNormal, val_color, true);
  val.IsTextSelectionEnabled(true);
  val.VerticalAlignment(MUX::VerticalAlignment::Center);
  MUXC::Grid::SetColumn(val, 1);
  grid.Children().Append(val);

  if (const MdJsonValue* btns = row.Find("buttons");
      btns && btns->IsArray() && !btns->array_val.empty()) {
    MUXC::StackPanel right;
    right.Orientation(MUXC::Orientation::Horizontal);
    right.Spacing(8.0);
    right.Margin(MUX::Thickness{10, 0, 0, 0});
    right.VerticalAlignment(MUX::VerticalAlignment::Center);
    AppendSheetButtons(target, right, btns, locked);
    MUXC::Grid::SetColumn(right, 2);
    grid.Children().Append(right);
  }
  return grid;
}

MUX::UIElement BuildSheetStepRow(SheetTarget target,
                                 const MdJsonValue& row,
                                 bool locked) {
  MUXC::Grid grid;
  grid.Padding(MUX::Thickness{2, 8, 2, 10});

  MUXC::ColumnDefinition c0;
  c0.Width(MUX::GridLength{34.0, MUX::GridUnitType::Pixel});
  MUXC::ColumnDefinition c1;
  c1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  grid.ColumnDefinitions().Append(c0);
  grid.ColumnDefinitions().Append(c1);

  MUXC::Border badge;
  badge.Width(22.0);
  badge.Height(22.0);
  badge.CornerRadius(UniformRadius(11.0));
  badge.Background(Brush(kColorAccent));
  badge.HorizontalAlignment(MUX::HorizontalAlignment::Left);
  badge.VerticalAlignment(MUX::VerticalAlignment::Top);
  badge.Margin(MUX::Thickness{0, 1, 0, 0});
  auto num = MakeText(std::to_string(row.GetInt("n", 0)), 12.0,
                      kWeightSemiBold, kColorWhite);
  num.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  num.VerticalAlignment(MUX::VerticalAlignment::Center);
  badge.Child(num);
  MUXC::Grid::SetColumn(badge, 0);
  grid.Children().Append(badge);

  MUXC::StackPanel col;
  col.Spacing(4.0);

  std::string title = row.GetString("title");
  if (!title.empty()) {
    col.Children().Append(
        MakeText(title, 13.5, kWeightSemiBold, kColorTextPrimary, true));
  }
  std::string desc = row.GetString("desc");
  if (!desc.empty()) {
    col.Children().Append(
        MakeText(desc, 12.5, kWeightNormal, kColorTextSecondary, true));
  }

  std::string code = row.GetString("code");
  if (!code.empty()) {
    MUXC::Border box;
    box.Margin(MUX::Thickness{0, 4, 0, 0});
    box.Background(Brush(kColorCodeBg));
    box.BorderBrush(Brush(kColorCodeBorder));
    box.BorderThickness(MUX::Thickness{1, 1, 1, 1});
    box.CornerRadius(UniformRadius(6.0));
    box.Padding(MUX::Thickness{12, 9, 8, 9});

    MUXC::Grid code_grid;
    MUXC::ColumnDefinition cc0;
    cc0.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
    MUXC::ColumnDefinition cc1;
    cc1.Width(MUX::GridLengthHelper::Auto());
    code_grid.ColumnDefinitions().Append(cc0);
    code_grid.ColumnDefinitions().Append(cc1);

    MUXC::TextBlock code_tb;
    code_tb.Text(Utf8ToWide(code));
    code_tb.FontFamily(UiFont());
    code_tb.FontSize(12.0);
    code_tb.Foreground(Brush(kColorTextPrimary));
    code_tb.TextWrapping(MUX::TextWrapping::Wrap);
    code_tb.IsTextSelectionEnabled(true);
    MUXC::Grid::SetColumn(code_tb, 0);
    code_grid.Children().Append(code_tb);

    std::string copy_id = row.GetString("copy");
    if (!copy_id.empty()) {
      MdJsonValue copy_spec;
      copy_spec.type = MdJsonValue::Type::kObject;
      MdJsonValue id_v;
      id_v.type = MdJsonValue::Type::kString;
      id_v.string_val = copy_id;
      MdJsonValue sym_v;
      sym_v.type = MdJsonValue::Type::kString;
      sym_v.string_val = "doc.on.doc";
      MdJsonValue lbl_v;
      lbl_v.type = MdJsonValue::Type::kString;
      lbl_v.string_val = row.GetString("copyLabel");
      copy_spec.object_val["id"] = std::move(id_v);
      copy_spec.object_val["symbol"] = std::move(sym_v);
      copy_spec.object_val["label"] = std::move(lbl_v);

      auto copy_btn = MakeSheetRowButton(target, copy_spec, locked);
      copy_btn.VerticalAlignment(MUX::VerticalAlignment::Top);
      copy_btn.Margin(MUX::Thickness{6, -3, 0, 0});
      MUXC::Grid::SetColumn(copy_btn, 1);
      code_grid.Children().Append(copy_btn);
    }

    box.Child(code_grid);
    col.Children().Append(box);
  }

  MUXC::Grid::SetColumn(col, 1);
  grid.Children().Append(col);
  return grid;
}

MUX::UIElement BuildSheetCaptureRow(SheetTarget target, const MdJsonValue& row) {
  auto& slot = SlotFor(target);
  MUXC::StackPanel col;
  col.Spacing(10.0);

  const MdJsonValue* caps = row.Find("caps");
  bool has_caps = caps && caps->IsArray() && !caps->array_val.empty();

  MUXC::Border box;
  box.Height(72.0);
  box.CornerRadius(UniformRadius(4.0));
  box.Background(Brush(kColorWhite));
  box.BorderBrush(
      Brush(has_caps ? kColorAccent : kColorCaptureBorderEmpty));
  box.BorderThickness(
      has_caps ? MUX::Thickness{1.5, 1.5, 1.5, 1.5}
               : MUX::Thickness{1.0, 1.0, 1.0, 1.0});
  box.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);

  if (!has_caps) {
    auto empty = MakeText(row.GetString("empty"), 14.0, kWeightNormal,
                          kColorTextMuted);
    empty.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    empty.VerticalAlignment(MUX::VerticalAlignment::Center);
    box.Child(empty);
  } else {
    MUXC::StackPanel row_caps;
    row_caps.Orientation(MUXC::Orientation::Horizontal);
    row_caps.Spacing(6.0);
    row_caps.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    row_caps.VerticalAlignment(MUX::VerticalAlignment::Center);
    for (const auto& cap : caps->array_val) {
      if (cap.IsString() && !cap.string_val.empty()) {
        row_caps.Children().Append(MakeKeycap(cap.string_val, /*large=*/true));
      }
    }
    box.Child(row_caps);
  }

  // Wrap capture box in a focusable ContentControl so PreviewKeyDown fires
  // immediately when the recorder dialog opens.
  MUXC::ContentControl focus_host;
  focus_host.IsTabStop(true);
  focus_host.HorizontalContentAlignment(MUX::HorizontalAlignment::Stretch);
  focus_host.Content(box);
  slot.capture_focus_host = focus_host;
  col.Children().Append(focus_host);

  MUXC::StackPanel status_row;
  status_row.Orientation(MUXC::Orientation::Horizontal);
  status_row.Spacing(6.0);
  status_row.VerticalAlignment(MUX::VerticalAlignment::Center);

  WUI::Color status_color = StatusColor(row.GetString("symbolColor"));
  std::string symbol = row.GetString("symbol");
  if (!symbol.empty()) {
    status_row.Children().Append(MakeIcon(symbol, 13.0, status_color));
  }
  auto status_tb =
      MakeText(row.GetString("status"), 12.0, kWeightNormal, status_color);
  status_tb.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  status_row.Children().Append(status_tb);
  col.Children().Append(status_row);

  return col;
}

MUX::UIElement BuildSheetStandardRow(SheetTarget target,
                                     const MdJsonValue& row,
                                     bool locked) {
  std::string kind = row.GetString("t");
  std::string id = row.GetString("id");
  std::string title = row.GetString("title");
  std::string desc = row.GetString("desc");
  std::string symbol = row.GetString("symbol");
  std::string symbol_color = row.GetString("symbolColor");
  std::string badge = row.GetString("badge");
  bool muted = row.GetBool("muted", false);
  bool enabled = !locked && row.GetBool("enabled", true);

  MUXC::Grid grid;
  grid.Padding(MUX::Thickness{14, 10, 14, 10});
  grid.MinHeight(44.0);

  MUXC::ColumnDefinition c_icon;
  c_icon.Width(MUX::GridLengthHelper::Auto());
  MUXC::ColumnDefinition c_text;
  c_text.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  MUXC::ColumnDefinition c_trail;
  c_trail.Width(MUX::GridLengthHelper::Auto());
  grid.ColumnDefinitions().Append(c_icon);
  grid.ColumnDefinitions().Append(c_text);
  grid.ColumnDefinitions().Append(c_trail);

  if (!symbol.empty()) {
    auto ic = MakeIcon(symbol, 15.0, StatusColor(symbol_color));
    ic.VerticalAlignment(MUX::VerticalAlignment::Top);
    ic.Margin(MUX::Thickness{0, 2, 10, 0});
    MUXC::Grid::SetColumn(ic, 0);
    grid.Children().Append(ic);
  }

  MUXC::StackPanel text_col;
  text_col.Spacing(3.0);
  text_col.VerticalAlignment(MUX::VerticalAlignment::Center);
  text_col.Margin(MUX::Thickness{0, 0, 12, 0});
  text_col.Children().Append(
      MakeText(title, 13.0, muted ? kWeightNormal : kWeightMedium,
               muted ? kColorTextMuted : kColorTextPrimary, true));
  if (!desc.empty()) {
    auto desc_tb =
        MakeText(desc, 11.5, kWeightNormal, kColorTextMuted, true);
    desc_tb.IsTextSelectionEnabled(true);
    text_col.Children().Append(desc_tb);
  }
  MUXC::Grid::SetColumn(text_col, 1);
  grid.Children().Append(text_col);

  MUXC::StackPanel trailing;
  trailing.Orientation(MUXC::Orientation::Horizontal);
  trailing.Spacing(8.0);
  trailing.VerticalAlignment(MUX::VerticalAlignment::Center);

  if (!badge.empty()) {
    trailing.Children().Append(MakeBadge(badge));
  }

  if (kind == "toggle") {
    AppendSheetButtons(target, trailing, row.Find("buttons"), locked);
    MUXC::ToggleSwitch sw;
    sw.OnContent(winrt::box_value(L""));
    sw.OffContent(winrt::box_value(L""));
    sw.MinWidth(0.0);
    sw.Padding(MUX::Thickness{0, 0, 0, 0});
    sw.VerticalAlignment(MUX::VerticalAlignment::Center);
    sw.IsOn(row.GetBool("value", false));
    sw.IsEnabled(enabled);
    StyleToggleSwitch(sw);
    sw.Toggled([target, id](winrt::Windows::Foundation::IInspectable const& s,
                            MUX::RoutedEventArgs const&) {
      try {
        auto& slot = SlotFor(target);
        if (slot.building || slot.token.empty() || id.empty()) return;
        if (auto toggle = s.try_as<MUXC::ToggleSwitch>()) {
          EmitSheetEvent(slot.token, id, toggle.IsOn() ? "true" : "false");
        }
      } catch (...) {
      }
    });
    trailing.Children().Append(sw);
  } else if (kind == "select") {
    MUXC::ComboBox cb;
    cb.MinWidth(150.0);
    cb.Height(32.0);
    cb.FontFamily(UiFont());
    cb.FontSize(13.0);
    cb.CornerRadius(UniformRadius(4.0));
    cb.IsEnabled(enabled);
    if (const MdJsonValue* opts = row.Find("options"); opts && opts->IsArray()) {
      for (const auto& opt : opts->array_val) {
        if (opt.IsString()) {
          cb.Items().Append(winrt::box_value(Utf8ToWide(opt.string_val)));
        }
      }
    }
    int64_t idx = row.GetInt("index", -1);
    if (idx >= 0 && static_cast<uint32_t>(idx) < cb.Items().Size()) {
      cb.SelectedIndex(static_cast<int32_t>(idx));
    }
    cb.SelectionChanged([target, id](
                            winrt::Windows::Foundation::IInspectable const& s,
                            MUXC::SelectionChangedEventArgs const&) {
      try {
        auto& slot = SlotFor(target);
        if (slot.building || slot.token.empty() || id.empty()) return;
        if (auto box = s.try_as<MUXC::ComboBox>()) {
          int32_t sel = box.SelectedIndex();
          if (sel >= 0) {
            EmitSheetEvent(slot.token, id, std::to_string(sel));
          }
        }
      } catch (...) {
      }
    });
    trailing.Children().Append(cb);
  } else if (kind == "keys") {
    const MdJsonValue* keys = row.Find("keys");
    if (!keys || !keys->IsArray() || keys->array_val.empty()) {
      std::string empty_text = row.GetString("empty");
      if (!empty_text.empty()) {
        auto empty = MakeText(empty_text, 12.0, kWeightNormal, kColorTextMuted);
        empty.VerticalAlignment(MUX::VerticalAlignment::Center);
        trailing.Children().Append(empty);
      }
    } else {
      MUXC::StackPanel caps;
      caps.Orientation(MUXC::Orientation::Horizontal);
      caps.Spacing(4.0);
      caps.VerticalAlignment(MUX::VerticalAlignment::Center);
      for (const auto& k : keys->array_val) {
        if (k.IsString() && !k.string_val.empty()) {
          caps.Children().Append(MakeKeycap(k.string_val, /*large=*/false));
        }
      }
      trailing.Children().Append(caps);
    }
    AppendSheetButtons(target, trailing, row.Find("buttons"), locked);
  } else {
    AppendSheetButtons(target, trailing, row.Find("buttons"), locked);
  }

  MUXC::Grid::SetColumn(trailing, 2);
  grid.Children().Append(trailing);
  return grid;
}

MUX::UIElement BuildSheetGroup(SheetTarget target, const MdJsonValue& group) {
  bool locked = group.GetBool("locked", false);
  bool plain = group.GetBool("plain", false);

  MUXC::StackPanel wrapper;
  wrapper.Spacing(6.0);

  std::string header = group.GetString("header");
  const MdJsonValue* action = group.Find("action");
  bool has_action = action && action->IsObject();
  if (!header.empty() || has_action) {
    MUXC::Grid hdr;
    MUXC::ColumnDefinition c0;
    c0.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
    MUXC::ColumnDefinition c1;
    c1.Width(MUX::GridLengthHelper::Auto());
    hdr.ColumnDefinitions().Append(c0);
    hdr.ColumnDefinitions().Append(c1);

    if (!header.empty()) {
      auto h = MakeText(header, 13.0, kWeightSemiBold, kColorTextPrimary, true);
      h.Margin(MUX::Thickness{2, 0, 8, 0});
      h.VerticalAlignment(MUX::VerticalAlignment::Center);
      MUXC::Grid::SetColumn(h, 0);
      hdr.Children().Append(h);
    }
    if (has_action) {
      std::string action_id = action->GetString("id");
      std::string action_lbl = action->GetString("label");
      MUXC::Button link;
      link.Padding(MUX::Thickness{6, 2, 6, 2});
      link.CornerRadius(UniformRadius(4.0));
      StyleFlatButton(link, kColorTransparent, kColorAccentSoft,
                      kColorAccentSoft, kColorAccent, kColorAccentHover,
                      kColorAccentPressed);
      link.Content(MakeText(action_lbl, 12.0, kWeightNormal, kColorAccent));
      link.Click([target, action_id](
                     winrt::Windows::Foundation::IInspectable const&,
                     MUX::RoutedEventArgs const&) {
        try {
          auto& slot = SlotFor(target);
          if (slot.building || slot.token.empty() || action_id.empty()) return;
          EmitSheetEvent(slot.token, action_id, BuildSheetFieldsJson(slot));
        } catch (...) {
        }
      });
      MUXC::Grid::SetColumn(link, 1);
      hdr.Children().Append(link);
    }
    wrapper.Children().Append(hdr);
  }

  MUXC::StackPanel rows_host;
  if (const MdJsonValue* rows = group.Find("rows"); rows && rows->IsArray()) {
    bool first = true;
    for (const auto& row : rows->array_val) {
      if (!row.IsObject()) {
        continue;
      }
      if (!first && !plain) {
        rows_host.Children().Append(MakeDivider(14.0));
      }
      first = false;
      std::string t = row.GetString("t");
      if (t == "field") {
        rows_host.Children().Append(BuildSheetFieldRow(target, row, locked));
      } else if (t == "info") {
        rows_host.Children().Append(BuildSheetInfoRow(target, row, locked));
      } else if (t == "step") {
        rows_host.Children().Append(BuildSheetStepRow(target, row, locked));
      } else if (t == "capture") {
        rows_host.Children().Append(BuildSheetCaptureRow(target, row));
      } else if (t == "code") {
        auto code = MakeText(row.GetString("code"), 30.0, kWeightSemiBold,
                             kColorTextPrimary);
        code.HorizontalAlignment(MUX::HorizontalAlignment::Center);
        code.IsTextSelectionEnabled(true);
        rows_host.Children().Append(code);
      } else {
        rows_host.Children().Append(BuildSheetStandardRow(target, row, locked));
      }
    }
  }

  if (plain) {
    wrapper.Children().Append(rows_host);
  } else {
    MUXC::Border card;
    card.Background(Brush(kColorCardBg));
    card.BorderBrush(Brush(kColorFieldBorder));
    card.BorderThickness(MUX::Thickness{1, 1, 1, 1});
    card.CornerRadius(UniformRadius(4.0));
    if (locked) {
      card.Opacity(0.55);
      card.IsHitTestVisible(false);
    }
    card.Child(rows_host);
    wrapper.Children().Append(card);
  }

  std::string footer = group.GetString("footer");
  if (!footer.empty()) {
    auto ft = MakeText(footer, 11.5, kWeightNormal, kColorTextMuted, true);
    ft.Margin(MUX::Thickness{4, 1, 4, 0});
    wrapper.Children().Append(ft);
  }

  return wrapper;
}

const MdJsonValue* FindSheetAction(const MdJsonValue& state,
                                  std::string_view id) {
  if (const auto* buttons = state.Find("buttons"); buttons && buttons->IsArray()) {
    for (const auto& button : buttons->array_val) {
      if (button.GetString("id") == id) return &button;
    }
  }
  return nullptr;
}

AccountSheetKind AccountSheetFor(const MdJsonValue& state) {
  // Windows receives the account forms as sheets with these action IDs.
  if (state.GetBool("replaceExisting", true)) return AccountSheetKind::None;
  const auto* cancel = FindSheetAction(state, "cancel");
  const auto* registration = FindSheetAction(state, "register");
  if (!cancel || !cancel->GetBool("cancel") || !registration) {
    return AccountSheetKind::None;
  }
  const auto* login = FindSheetAction(state, "login");
  if (registration->GetBool("primary") && login && login->GetBool("leading")) {
    return AccountSheetKind::Register;
  }
  if (registration->GetBool("leading") && (!login || login->GetBool("primary"))) {
    return AccountSheetKind::Login;
  }
  return AccountSheetKind::None;
}

struct AccountSheetCopy {
  const char* sign_up;
  const char* sign_in;
  const char* browser;
  const char* divider;
  const char* note;
  const char* email_hint;
  const char* captcha_hint;
};

const AccountSheetCopy& AccountCopyForTitle(std::string_view title) {
  // The localized title follows the app language, including its override.
  static constexpr AccountSheetCopy simplified{
      "还没有账号？", "已有账号？", "用浏览器登录", "或",
      "登录后，同账号的设备会自动出现在「我的设备」里，服务器设置也会同步。",
      "用于找回密码", "输入右侧字符"};
  static constexpr AccountSheetCopy traditional{
      "還沒有帳號？", "已有帳號？", "用瀏覽器登入", "或",
      "登入後，同帳號的裝置會自動出現在「我的裝置」裡，伺服器設定也會同步。",
      "用於找回密碼", "輸入右側字元"};
  static constexpr AccountSheetCopy english{
      "No account?", "Already have an account?", "Sign in with a browser", "or",
      "After signing in, devices on the same account appear in My Devices and "
      "server settings are synced.",
      "For password recovery", "Enter the characters shown"};
  if (title.rfind("登录 ", 0) == 0 || title.rfind("注册 ", 0) == 0) {
    return simplified;
  }
  if (title.rfind("登入 ", 0) == 0 || title.rfind("註冊 ", 0) == 0) {
    return traditional;
  }
  return english;
}

enum class AccountButtonStyle { Primary, Secondary, Link };

MUXC::Button MakeAccountButton(SheetTarget target,
                               std::string id,
                               std::string_view label,
                               bool enabled,
                               AccountButtonStyle style) {
  MUXC::Button button;
  button.MinWidth(0);
  button.MinHeight(0);
  button.FontFamily(UiFont());
  button.FontSize(13.0);
  button.FontWeight(kWeightSemiBold);
  button.Content(winrt::box_value(winrt::hstring(Utf8ToWide(label))));
  button.IsEnabled(enabled);
  if (style == AccountButtonStyle::Link) {
    button.CornerRadius(UniformRadius(5.0));
    button.Padding(MUX::Thickness{4, 1, 4, 1});
    StyleFlatButton(button, kColorTransparent, kAccountField, kAccountBorder,
                    kAccountAccent, kAccountAccentHover, kAccountAccentPressed);
  } else {
    button.MinHeight(34.0);
    button.Padding(MUX::Thickness{12, 4, 12, 4});
    button.CornerRadius(UniformRadius(17.0));
    button.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
    if (style == AccountButtonStyle::Primary) {
      StyleFlatButton(button, kAccountAccent, kAccountAccentHover,
                      kAccountAccentPressed, kColorWhite, kColorWhite, kColorWhite);
      button.Resources().Insert(winrt::box_value(L"ButtonBackgroundDisabled"),
                                Brush(kAccountCaptcha));
    } else {
      StyleFlatButton(button, kAccountSecondaryButton, kAccountBorder,
                      kAccountCaptcha, kAccountInk, kAccountInk, kAccountInk);
    }
  }
  button.Click([target, id = std::move(id)](
                   winrt::Windows::Foundation::IInspectable const&,
                   MUX::RoutedEventArgs const&) {
    auto& slot = SlotFor(target);
    if (slot.building || slot.token.empty() || id.empty()) return;
    EmitSheetEvent(slot.token, id, BuildSheetFieldsJson(slot));
  });
  return button;
}

MUXC::Button MakeAccountButton(SheetTarget target,
                               const MdJsonValue& spec,
                               AccountButtonStyle style) {
  return MakeAccountButton(target, spec.GetString("id"), spec.GetString("label"),
                           spec.GetBool("enabled", true), style);
}

MUXC::StackPanel BuildAccountField(SheetTarget target,
                                   const MdJsonValue& row,
                                   bool registration,
                                   bool locked,
                                   const AccountSheetCopy& copy) {
  const auto id = row.GetString("id");
  AccountFieldLabels labels{row.GetString("label"), row.GetString("placeholder")};
  if (registration) {
    labels.label = std::move(labels.placeholder);
    labels.placeholder.clear();
    if (id == "email") labels.placeholder = copy.email_hint;
    if (id == "captchaAnswer") labels.placeholder = copy.captcha_hint;
  } else if (id == "username" && !labels.placeholder.empty()) {
    labels.label = std::move(labels.placeholder);
    labels.placeholder.clear();
  }
  MUXC::StackPanel field;
  field.Spacing(4.0);
  field.Children().Append(
      MakeText(labels.label, 12.0, kWeightNormal, kAccountSecondary, true));
  field.Children().Append(BuildSheetFieldRow(target, row, locked, &labels));
  if (id == "captchaAnswer") {
    auto refresh = MakeAccountButton(target, row.GetString("imageId"),
        row.GetString("imageTip"), !locked && row.GetBool("imageEnabled", true),
        AccountButtonStyle::Link);
    refresh.FontSize(12.0);
    refresh.FontWeight(kWeightNormal);
    refresh.Padding(MUX::Thickness{0, 0, 0, 0});
    field.Children().Append(refresh);
  }
  return field;
}

MUXC::Grid BuildAccountDivider(std::string_view label) {
  MUXC::Grid grid;
  grid.ColumnSpacing(10.0);
  for (int i = 0; i < 3; ++i) {
    MUXC::ColumnDefinition column;
    column.Width(i == 1 ? MUX::GridLengthHelper::Auto()
                        : MUX::GridLength{1.0, MUX::GridUnitType::Star});
    grid.ColumnDefinitions().Append(column);
    if (i == 1) {
      auto text = MakeText(label, 12.0, kWeightNormal, kAccountMuted);
      MUXC::Grid::SetColumn(text, i);
      grid.Children().Append(text);
    } else {
      auto line = MakeDivider(0);
      line.Background(Brush(kAccountBorder));
      MUXC::Grid::SetColumn(line, i);
      grid.Children().Append(line);
    }
  }
  return grid;
}

void RebuildAccountSheet(SheetSlot& slot,
                         SheetTarget target,
                         const MdJsonValue& state,
                         MUX::XamlRoot const& root) {
  const bool registration = slot.account == AccountSheetKind::Register;
  const auto* verify = FindSheetAction(state, "verify");
  const auto* primary = verify ? verify
      : FindSheetAction(state, registration ? "register" : "login");
  const auto* cancel = FindSheetAction(state, verify ? "back" : "cancel");
  const auto* switch_form = verify ? nullptr
      : FindSheetAction(state, registration ? "login" : "register");
  const std::string title = state.GetString("title");
  const auto& copy = AccountCopyForTitle(title);
  slot.has_buttons = cancel || primary || switch_form;
  slot.primary_btn_id = primary ? primary->GetString("id") : "";
  slot.primary_btn_enabled = primary && primary->GetBool("enabled", true);
  slot.cancel_btn_id = cancel ? cancel->GetString("id") : "";
  slot.cancel_btn_enabled = cancel && cancel->GetBool("enabled", true);

  auto size = root.Size();
  if (size.Width <= 0 || size.Height <= 0) {
    RECT client{};
    const HWND owner = slot.window_modal.owner_hwnd;
    if (GetClientRect(owner, &client)) {
      const float scale = 96.0f / QueryDpi(owner);
      size.Width = client.right * scale;
      size.Height = client.bottom * scale;
    }
  }
  const double width = verify ? 380.0 : 400.0;
  slot.container.Width(std::clamp(size.Width - 72.0, 220.0, width - 48.0));
  slot.body_scroll.MaxHeight(std::max(120.0, size.Height - 112.0));
  slot.body_scroll.IsTabStop(false);
  slot.body_scroll.Visibility(MUX::Visibility::Visible);
  slot.message_text.Visibility(MUX::Visibility::Collapsed);
  slot.error_text.Visibility(MUX::Visibility::Collapsed);
  slot.buttons_row.Visibility(MUX::Visibility::Collapsed);

  MUXC::Grid heading;
  auto title_text = MakeText(title, 18.0, kWeightBold, kAccountInk, true);
  title_text.VerticalAlignment(MUX::VerticalAlignment::Center);
  title_text.Margin(MUX::Thickness{0, 0, verify ? 64.0 : 28.0, 0});
  heading.Children().Append(title_text);
  if (cancel) {
    auto close = MakeAccountButton(target, *cancel, AccountButtonStyle::Link);
    if (!verify) {
      const auto label = cancel->GetString("label");
      close.Width(24.0);
      close.Height(24.0);
      close.Padding(MUX::Thickness{0, 0, 0, 0});
      close.Content(MakeIcon("xmark", 12.0, kAccountMuted));
      SetTooltipIfNonEmpty(close, label);
      MUX::Automation::AutomationProperties::SetName(close, Utf8ToWide(label));
    }
    close.HorizontalAlignment(MUX::HorizontalAlignment::Right);
    close.VerticalAlignment(MUX::VerticalAlignment::Center);
    heading.Children().Append(close);
  }
  slot.title_row.Orientation(MUXC::Orientation::Vertical);
  slot.title_row.Margin(MUX::Thickness{0, 0, 0, registration ? 10.0 : 12.0});
  slot.title_row.Children().Clear();
  slot.title_row.Children().Append(heading);

  const auto children = slot.groups_host.Children();
  children.Clear();
  slot.groups_host.Spacing(registration ? 12.0 : 14.0);
  const auto message = state.GetString("message");
  if (!message.empty()) {
    children.Append(MakeText(message, 13.0, kWeightNormal, kAccountSecondary, true));
  }
  MUXC::StackPanel browsers;
  browsers.Spacing(8.0);
  if (const auto* groups = state.Find("groups"); groups && groups->IsArray()) {
    for (const auto& group : groups->array_val) {
      const auto* rows = group.Find("rows");
      if (!rows || !rows->IsArray()) continue;
      const bool locked = group.GetBool("locked", false);
      for (const auto& row : rows->array_val) {
        if (row.GetString("t") == "field") {
          children.Append(BuildAccountField(target, row, registration, locked, copy));
        } else if (const auto* actions = row.Find("buttons");
                   actions && actions->IsArray()) {
          for (const auto& action : actions->array_val) {
            const auto id = action.GetString("id");
            if (id == "web" || id.rfind("oidc:", 0) == 0) {
              const auto label = id == "web" ? action.GetString("label")
                  : std::string(copy.browser) + " · " + row.GetString("title");
              browsers.Children().Append(MakeAccountButton(
                  target, id, label, !locked && action.GetBool("enabled", true),
                  registration ? AccountButtonStyle::Link
                               : AccountButtonStyle::Secondary));
            }
          }
        }
      }
    }
  }
  for (const auto* id : {"retry", "copy"}) {
    if (const auto* action = FindSheetAction(state, id)) {
      children.Append(MakeAccountButton(target, *action, AccountButtonStyle::Link));
    }
  }
  const auto error = state.GetString("error");
  if (!error.empty()) {
    children.Append(MakeText(error, 13.0, kWeightNormal, kColorErrorText, true));
  }
  if (primary) {
    children.Append(MakeAccountButton(target, *primary, AccountButtonStyle::Primary));
  }
  if (switch_form) {
    MUXC::StackPanel link;
    link.Orientation(MUXC::Orientation::Horizontal);
    link.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    auto prompt = MakeText(registration ? copy.sign_in : copy.sign_up,
                           13.0, kWeightNormal, kAccountSecondary);
    prompt.VerticalAlignment(MUX::VerticalAlignment::Center);
    link.Children().Append(prompt);
    link.Children().Append(
        MakeAccountButton(target, *switch_form, AccountButtonStyle::Link));
    children.Append(link);
  }
  if (browsers.Children().Size() != 0) {
    if (!registration && primary) {
      children.Append(BuildAccountDivider(copy.divider));
    }
    if (registration) browsers.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    children.Append(browsers);
  }
  if (!registration && !verify) {
    children.Append(MakeText(copy.note, 12.0, kWeightNormal, kAccountMuted, true));
  }
}

double StatusSheetWidth(const MdJsonValue& state, const MUX::XamlRoot& root) {
  const double width = state.GetBool("wakeSetup") ? 480
                       : state.GetBool("vaultUnlock") ? 400 : 420;
  const double room = root.Size().Width;
  return room > 0 ? std::clamp(room - 32, 272.0, width) : width;
}

MUXC::Button MakeStatusSheetAction(SheetTarget target,
                                  const MdJsonValue& action,
                                  ControlledButtonKind kind, bool fields = false) {
  auto& slot = SlotFor(target);
  const auto id = action.GetString("id");
  const bool enabled = action.GetBool("enabled", true);
  slot.has_buttons = true;
  if (action.GetBool("cancel") && id != "cancel") {
    slot.cancel_btn_id = id;
    slot.cancel_btn_enabled = enabled;
  }
  if (fields) {
    slot.primary_btn_id = id;
    slot.primary_btn_enabled = enabled;
  }
  auto button = MakeControlledButton(action.GetString("label"), kind);
  button.IsEnabled(enabled);
  button.Click([target, id, fields, generation = slot.generation](auto const&, auto const&) {
    auto& live = SlotFor(target);
    if (live.generation != generation || live.building || live.token.empty()) return;
    if (fields) {
      EmitSheetEvent(live.token, id, BuildSheetFieldsJson(live));
    } else {
      EmitSheetEvent(live.token, id);
    }
  });
  return button;
}

void UpdateDownloadProgress(SheetSlot& slot, const MdJsonValue& update) {
  if (!slot.download_progress) return;
  const auto* progress = update.Find("progress");
  const bool determinate = progress && progress->IsNumber();
  slot.download_progress.IsIndeterminate(!determinate);
  slot.download_text.Text(Utf8ToWide(update.GetString("progressText")));
  if (determinate) {
    const double percent = std::clamp(progress->AsDouble(), 0.0, 1.0) * 100.0;
    slot.download_progress.Value(percent);
    slot.download_percent.Text(winrt::to_hstring(static_cast<int>(percent)) + L"%");
  } else {
    slot.download_percent.Text(L"");
  }
}

void RebuildUpdateStatusSheet(SheetSlot& slot, SheetTarget target,
                              const MdJsonValue& state, const MdJsonValue& update,
                              const MUX::XamlRoot& root) {
  auto structure = state;
  // Only progress and its caption can change between byte-count updates.
  structure.object_val.erase("message");
  auto& payload = structure.object_val.at("update").object_val;
  payload.erase("progress");
  if (auto text = payload.find("progressText"); text != payload.end()) {
    text->second.string_val.clear();
  }
  auto sig = MdJsonStringify(structure);
  if (sig == slot.last_state_sig) {
    UpdateDownloadProgress(slot, update);
    return;
  }
  slot.last_state_sig = std::move(sig);
  slot.has_buttons = false;
  slot.cancel_btn_id.clear();
  slot.download_progress = nullptr;
  slot.download_text = nullptr;
  slot.download_percent = nullptr;

  MUXC::StackPanel card;
  card.Width(StatusSheetWidth(state, root) - 48);
  card.Spacing(14);
  MUXC::Grid header;
  MUXC::ColumnDefinition icon_column;
  icon_column.Width(MUX::GridLengthHelper::Auto());
  header.ColumnDefinitions().Append(icon_column);
  header.ColumnDefinitions().Append(MUXC::ColumnDefinition());
  if (update.GetBool("spinner")) {
    MUXC::ProgressRing spinner;
    spinner.Width(44);
    spinner.Height(44);
    spinner.IsActive(true);
    spinner.Foreground(Brush(kStatusGreen));
    header.Children().Append(spinner);
  } else {
    header.Children().Append(MakeStatusIcon("arrow.down.circle"));
  }
  MUXC::StackPanel copy;
  copy.Margin({12, 0, 0, 0});
  copy.VerticalAlignment(MUX::VerticalAlignment::Center);
  copy.Children().Append(MakeControlledText(update.GetString("title"), 18,
      kWeightSemiBold, kControlledInk, true));
  const auto version = update.GetString("versionPath");
  if (!version.empty()) {
    auto versions = MakeControlledText(version, 13, kWeightNormal, kControlledMuted, true);
    versions.FontFamily(MUXMedia::FontFamily(L"Consolas"));
    copy.Children().Append(versions);
  }
  const auto* notes = update.Find("notes");
  const bool downloading = update.Find("progressText") != nullptr;
  if (version.empty() || (!downloading && !state.GetBool("busy"))) {
    copy.Children().Append(MakeControlledText(update.GetString("subtitle"), 13,
        kWeightNormal, kControlledMuted, true));
  }
  MUXC::Grid::SetColumn(copy, 1);
  header.Children().Append(copy);
  card.Children().Append(header);

  if (notes && notes->IsArray()) {
    MUXC::StackPanel lines;
    lines.Spacing(4);
    lines.Children().Append(MakeControlledText(update.GetString("notesTitle"), 12,
        kWeightSemiBold, kControlledMuted, true));
    for (const auto& line : notes->array_val) {
      const auto kind = line.GetString("k");
      if (kind == "gap") continue;
      const auto text = line.GetString("t");
      auto label = MakeControlledText(kind == "b" ? "· " + text : text, 13,
          kind == "h" ? kWeightSemiBold : kWeightNormal, kControlledInk, true);
      if (kind == "b") {
        label.Margin({8.0 * std::clamp(line.GetDouble("i"), 0.0, 4.0), 0, 0, 0});
      }
      lines.Children().Append(label);
    }
    const auto height = std::clamp(root.Size().Height - 254.0, 58.0, 194.0);
    card.Children().Append(MakeStatusBox(MakeStatusScroll(lines, height)));
  }

  if (downloading) {
    MUXC::StackPanel progress;
    progress.Spacing(5);
    MUXC::Grid labels;
    slot.download_text = MakeControlledText("", 12, kWeightNormal, kControlledMuted, true);
    slot.download_text.Margin({0, 0, 45, 0});
    slot.download_percent = MakeControlledText("", 12, kWeightNormal, kControlledMuted);
    slot.download_percent.HorizontalAlignment(MUX::HorizontalAlignment::Right);
    labels.Children().Append(slot.download_text);
    labels.Children().Append(slot.download_percent);
    progress.Children().Append(labels);
    slot.download_progress = MUXC::ProgressBar();
    slot.download_progress.Height(6);
    slot.download_progress.Foreground(Brush(kStatusGreen));
    slot.download_progress.Background(Brush(kControlledRule));
    progress.Children().Append(slot.download_progress);
    UpdateDownloadProgress(slot, update);
    card.Children().Append(progress);
  }
  if (const auto note = update.GetString("note"); !note.empty()) {
    const bool warning = update.GetString("noteTone") == "warn";
    MUXC::Grid row;
    auto label = MakeControlledText(note, 12, kWeightNormal,
        warning ? kStatusAmber : kControlledMuted, true);
    if (warning) {
      auto icon = MakeIcon("exclamationmark.triangle.fill", 12, kStatusAmber);
      icon.HorizontalAlignment(MUX::HorizontalAlignment::Left);
      icon.VerticalAlignment(MUX::VerticalAlignment::Center);
      row.Children().Append(icon);
      label.Margin({20, 0, 0, 0});
    }
    row.Children().Append(label);
    card.Children().Append(MakeStatusBox(row,
        warning ? kStatusAmberSoft : kStatusSurface, {10, 7, 10, 7}));
  }

  if (const auto* actions = state.Find("buttons"); actions && actions->IsArray()) {
    auto footer = MakeStatusActions();
    const MdJsonValue* cancel_download = nullptr;
    for (const auto& action : actions->array_val) {
      if (action.GetString("id") == "cancelDownload") {
        cancel_download = &action;
        continue;
      }
      footer.Children().Append(MakeStatusSheetAction(target, action,
          action.GetBool("primary") && !downloading ? ControlledButtonKind::Accent
                                                    : ControlledButtonKind::Neutral));
    }
    if (cancel_download) {
      footer.Children().Append(MakeStatusSheetAction(target, *cancel_download,
          ControlledButtonKind::DangerSoft));
    }
    if (slot.has_buttons) card.Children().Append(footer);
  }
  slot.dialog.Content(card);
}

MUX::UIElement BuildVaultUnlockSheet(SheetTarget target, const MdJsonValue& state,
                                     double width) {
  MUXC::StackPanel card;
  card.Width(width - 48);
  card.Spacing(14);
  card.PreviewKeyDown([target, generation = SlotFor(target).generation](
      auto const&, const MUXI::KeyRoutedEventArgs& args) {
    auto& slot = SlotFor(target);
    if (args.Key() == WSys::VirtualKey::Escape &&
        slot.generation == generation && !slot.token.empty()) {
      args.Handled(true);
      EmitSheetEvent(slot.token, "cancel");
    }
  });
  card.Children().Append(MakeStatusIcon("shield"));
  MUXC::StackPanel copy;
  copy.Spacing(6);
  copy.Children().Append(MakeControlledText(state.GetString("title"), 18,
      kWeightSemiBold, kControlledInk, true));
  copy.Children().Append(MakeControlledText(state.GetString("message"), 13,
      kWeightNormal, kControlledMuted, true));
  card.Children().Append(copy);

  if (auto groups = state.Find("groups"); groups && groups->IsArray()) {
    for (const auto& group : groups->array_val) {
      const auto* rows = group.Find("rows");
      if (!rows || !rows->IsArray()) continue;
      for (const auto& row : rows->array_val) {
        if (row.GetString("id") != "passphrase" || !row.GetBool("secure")) continue;
        auto hint = row.GetString("placeholder");
        const AccountFieldLabels labels{hint, hint};
        card.Children().Append(BuildSheetFieldRow(target, row, false, &labels));
        StyleStatusPassword(SlotFor(target).fields.at("passphrase").pass_box);
      }
    }
  }

  if (const auto* actions = state.Find("buttons"); actions && actions->IsArray()) {
    auto footer = MakeStatusActions();
    MUXC::Grid links;
    for (const auto& action : actions->array_val) {
      const auto id = action.GetString("id");
      const auto ink = id == "join" ? kStatusGreen : kControlledMuted;
      auto button = MakeStatusSheetAction(target, action,
          id == "unlock" ? ControlledButtonKind::Accent : ControlledButtonKind::Neutral,
          id == "unlock");
      if (id == "join" || id == "forgot") {
        button.HorizontalAlignment(id == "join" ? MUX::HorizontalAlignment::Left
                                                 : MUX::HorizontalAlignment::Right);
        button.MinWidth(0);
        button.MinHeight(26);
        button.Padding({0, 0, 0, 0});
        button.FontWeight(kWeightNormal);
        StyleFlatButton(button, kColorTransparent, kStatusSurface, kControlledRule,
                        ink, ink, ink);
        links.Children().Append(button);
      } else {
        footer.Children().Append(button);
      }
    }
    if (links.Children().Size() != 0) card.Children().Append(links);
    card.Children().Append(footer);
  }
  return card;
}

MUX::UIElement BuildWakeStatusSheet(SheetTarget target, const MdJsonValue& state,
                                    double width, double room) {
  MUXC::StackPanel card;
  card.Width(width - 48);
  card.Spacing(14);
  MUXC::StackPanel heading;
  heading.Spacing(6);
  MUXC::Grid title_row;
  auto title = MakeControlledText(state.GetString("title"), 18,
      kWeightSemiBold, kControlledInk, true);
  if (state.GetBool("busy")) {
    title.Margin({0, 0, 24, 0});
    MUXC::ProgressRing busy;
    busy.Width(16);
    busy.Height(16);
    busy.IsActive(true);
    busy.Foreground(Brush(kStatusGreen));
    busy.HorizontalAlignment(MUX::HorizontalAlignment::Right);
    title_row.Children().Append(busy);
  }
  title_row.Children().Append(title);
  heading.Children().Append(title_row);
  heading.Children().Append(MakeControlledText(state.GetString("description"), 13,
      kWeightNormal, kControlledMuted, true));
  card.Children().Append(heading);

  MUXC::StackPanel body;
  body.Spacing(14);
  if (auto message = state.GetString("message"); !message.empty()) {
    body.Children().Append(MakeControlledText(message, 13, kWeightNormal, kControlledMuted, true));
  }
  if (auto groups = state.Find("groups"); groups && groups->IsArray()) {
    for (const auto& group : groups->array_val) {
      auto section = BuildWakeStatusGroup(group);
      if (group.GetBool("manual")) {
        body.Children().Append(MakeStatusBox(section, kStatusSurface, {12, 10, 12, 10}));
      } else {
        body.Children().Append(section);
      }
    }
  }
  card.Children().Append(MakeStatusScroll(body, std::clamp(room - 180, 90.0, 390.0)));

  auto footer = MakeStatusActions();
  if (auto actions = state.Find("buttons"); actions && actions->IsArray()) {
    for (const auto& action : actions->array_val) {
      footer.Children().Append(MakeStatusSheetAction(target, action,
          action.GetBool("primary") ? ControlledButtonKind::Accent : ControlledButtonKind::Neutral));
    }
  }
  card.Children().Append(footer);
  return card;
}

void RebuildSheetContent(SheetSlot& slot,
                         SheetTarget target,
                         const MdJsonValue& state,
                         MUX::XamlRoot const& xaml_root) {
  if (!slot.container) {
    return;
  }

  if (const auto* update = state.Find("update"); update && update->IsObject()) {
    SheetBuildingScope scope(slot);
    RebuildUpdateStatusSheet(slot, target, state, *update, xaml_root);
    return;
  }

  std::string sig = MdJsonStringify(state);
  if (sig == slot.last_state_sig) {
    return;
  }
  slot.last_state_sig = std::move(sig);

  SheetBuildingScope scope(slot);
  if (state.GetBool("vaultUnlock")) {
    slot.field_order.clear();
    slot.dialog.Content(BuildVaultUnlockSheet(target, state, StatusSheetWidth(state, xaml_root)));
    return;
  }
  if (state.GetBool("wakeSetup")) {
    slot.dialog.Content(BuildWakeStatusSheet(target, state, StatusSheetWidth(state, xaml_root),
                                            xaml_root.Size().Height));
    return;
  }
  if (target == SheetTarget::Main &&
      state.GetString("kind") == "controlled-setup") {
    const auto size = xaml_root.Size();
    const double width = size.Width > 0
        ? std::clamp(size.Width - 32.0, 280.0, 480.0) : 480.0;
    const double rows_height = size.Height > 0
        ? std::clamp(size.Height - 186.0, 94.0, 380.0) : 380.0;
    slot.has_buttons = true;
    slot.cancel_btn_id = "later";
    slot.cancel_btn_enabled = true;
    slot.dialog.Content(BuildControlledSetupDialog(
        state, width, rows_height, [generation = slot.generation](std::string_view id) {
          auto& current = SlotFor(SheetTarget::Main);
          if (current.generation == generation && !current.building &&
              !current.token.empty()) {
            EmitSheetEvent(current.token, id, BuildSheetFieldsJson(current));
          }
        }));
    return;
  }
  slot.capture = state.GetBool("capture", false);
  slot.capture_focus_host = nullptr;

  // Save currently focused field + text selection before detaching controls.
  std::string focused_field_id;
  int32_t sel_start = 0;
  int32_t sel_len = 0;
  bool focused_is_text = false;
  for (auto& kv : slot.fields) {
    try {
      const bool record_focus =
          slot.account == AccountSheetKind::None || focused_field_id.empty();
      if (kv.second.secure && kv.second.pass_box) {
        if (record_focus &&
            kv.second.pass_box.FocusState() != MUX::FocusState::Unfocused) {
          focused_field_id = kv.first;
        }
        DetachElement(kv.second.pass_box);
      } else if (!kv.second.secure && kv.second.text_box) {
        if (record_focus &&
            kv.second.text_box.FocusState() != MUX::FocusState::Unfocused) {
          focused_field_id = kv.first;
          sel_start = kv.second.text_box.SelectionStart();
          sel_len = kv.second.text_box.SelectionLength();
          focused_is_text = true;
        }
        DetachElement(kv.second.text_box);
      }
    } catch (...) {
    }
  }
  slot.field_order.clear();

  if (slot.account != AccountSheetKind::None) {
    const bool was_verifying = slot.primary_btn_id == "verify";
    RebuildAccountSheet(slot, target, state, xaml_root);
    for (auto it = slot.fields.begin(); it != slot.fields.end();) {
      if (std::find(slot.field_order.begin(), slot.field_order.end(), it->first) ==
          slot.field_order.end()) {
        it = slot.fields.erase(it);
      } else {
        ++it;
      }
    }
    if (was_verifying != (slot.primary_btn_id == "verify") &&
        !slot.field_order.empty()) {
      focused_field_id = slot.field_order.front();
      focused_is_text = false;
    }
    if (auto it = slot.fields.find(focused_field_id); it != slot.fields.end()) {
      // The rebuilt scroll viewport must be measured before restoring focus.
      slot.container.UpdateLayout();
      if (auto input = it->second.pass_box; input && input.IsEnabled()) {
        input.Focus(MUX::FocusState::Programmatic);
      } else if (auto text = it->second.text_box; text && text.IsEnabled()) {
        text.Focus(MUX::FocusState::Programmatic);
        if (focused_is_text) {
          const auto size = static_cast<int32_t>(text.Text().size());
          const auto start = std::clamp(sel_start, 0, size);
          text.Select(start, std::clamp(sel_len, 0, size - start));
        }
      }
    }
    return;
  }

  // Compute safe inner width and max body height from current XamlRoot size.
  double root_w = 720.0;
  double root_h = 560.0;
  if (xaml_root) {
    auto sz = xaml_root.Size();
    if (sz.Width > 0) root_w = sz.Width;
    if (sz.Height > 0) root_h = sz.Height;
  }
  double req_width = state.GetDouble("width", 420.0);
  double max_inner_w = std::max(260.0, root_w - 88.0);
  double inner_w = std::clamp(req_width - 48.0, 260.0, max_inner_w);
  slot.container.Width(inner_w);

  double req_max_h = state.GetDouble("maxHeight", 460.0);
  double avail_h = std::max(140.0, root_h - 210.0);
  slot.body_scroll.MaxHeight(std::min(req_max_h, avail_h));

  // 1. Title + optional busy spinner.
  slot.title_row.Children().Clear();
  std::string title = state.GetString("title");
  bool busy = state.GetBool("busy", false);
  if (!title.empty()) {
    auto title_tb =
        MakeText(title, 16.0, kWeightSemiBold, kColorTextPrimary, true);
    title_tb.VerticalAlignment(MUX::VerticalAlignment::Center);
    slot.title_row.Children().Append(title_tb);
    if (busy) {
      MUXC::ProgressRing ring;
      ring.Width(16.0);
      ring.Height(16.0);
      ring.IsActive(true);
      ring.Foreground(Brush(kColorAccent));
      ring.VerticalAlignment(MUX::VerticalAlignment::Center);
      slot.title_row.Children().Append(ring);
    }
    slot.title_row.Visibility(MUX::Visibility::Visible);
  } else {
    slot.title_row.Visibility(MUX::Visibility::Collapsed);
  }

  // 2. Message.
  std::string message = state.GetString("message");
  if (!message.empty()) {
    slot.message_text.Text(Utf8ToWide(message));
    slot.message_text.Visibility(MUX::Visibility::Visible);
  } else {
    slot.message_text.Text(L"");
    slot.message_text.Visibility(MUX::Visibility::Collapsed);
  }

  // 3. Groups.
  slot.groups_host.Children().Clear();
  bool has_groups = false;
  if (const auto* progress = state.Find("downloadProgress");
      progress && (progress->IsNull() || progress->IsNumber())) {
    MUXC::ProgressBar bar;
    bar.Maximum(1.0);
    bar.IsIndeterminate(progress->IsNull());
    bar.Value(std::clamp(progress->AsDouble(), 0.0, 1.0));
    slot.groups_host.Children().Append(bar);
    has_groups = true;
  }
  if (const MdJsonValue* groups = state.Find("groups");
      groups && groups->IsArray() && !groups->array_val.empty()) {
    for (const auto& group : groups->array_val) {
      if (!group.IsObject()) continue;
      slot.groups_host.Children().Append(BuildSheetGroup(target, group));
      has_groups = true;
    }
  }
  slot.body_scroll.Visibility(has_groups ? MUX::Visibility::Visible
                                         : MUX::Visibility::Collapsed);

  // 4. Error line.
  std::string error = state.GetString("error");
  if (!error.empty()) {
    slot.error_text.Text(Utf8ToWide(error));
    slot.error_text.Visibility(MUX::Visibility::Visible);
  } else {
    slot.error_text.Text(L"");
    slot.error_text.Visibility(MUX::Visibility::Collapsed);
  }

  // 5. Footer buttons (leading left, normal/primary right; UU Windows 68x32 R4).
  slot.buttons_row.Children().Clear();
  slot.has_buttons = false;
  slot.cancel_btn_id.clear();
  slot.cancel_btn_enabled = false;
  slot.primary_btn_id.clear();
  slot.primary_btn_enabled = false;

  if (const MdJsonValue* buttons = state.Find("buttons");
      buttons && buttons->IsArray() && !buttons->array_val.empty()) {
    MUXC::StackPanel left_panel;
    left_panel.Orientation(MUXC::Orientation::Horizontal);
    left_panel.Spacing(8.0);
    left_panel.HorizontalAlignment(MUX::HorizontalAlignment::Left);
    MUXC::Grid::SetColumn(left_panel, 0);

    MUXC::StackPanel right_panel;
    right_panel.Orientation(MUXC::Orientation::Horizontal);
    right_panel.Spacing(8.0);
    right_panel.HorizontalAlignment(MUX::HorizontalAlignment::Right);
    MUXC::Grid::SetColumn(right_panel, 1);

    for (const auto& spec : buttons->array_val) {
      if (!spec.IsObject()) continue;
      slot.has_buttons = true;
      std::string bid = spec.GetString("id");
      std::string blabel = spec.GetString("label");
      bool primary = spec.GetBool("primary", false);
      bool cancel = spec.GetBool("cancel", false);
      bool leading = spec.GetBool("leading", false);
      bool enabled = spec.GetBool("enabled", true);

      if (cancel && slot.cancel_btn_id.empty()) {
        slot.cancel_btn_id = bid;
        slot.cancel_btn_enabled = enabled;
      }
      if (primary && slot.primary_btn_id.empty()) {
        slot.primary_btn_id = bid;
        slot.primary_btn_enabled = enabled;
      }

      MUXC::Button btn;
      btn.MinWidth(leading ? 0.0 : 68.0);
      btn.Height(32.0);
      btn.Padding(MUX::Thickness{14, 0, 14, 0});
      btn.CornerRadius(UniformRadius(4.0));
      btn.IsEnabled(enabled);
      btn.Content(MakeText(blabel, 13.0, kWeightNormal,
                           primary ? kColorWhite : kColorTextPrimary));
      if (primary) {
        StylePrimaryButton(btn);
      } else {
        StyleSecondaryButton(btn);
      }

      btn.Click([target, bid](winrt::Windows::Foundation::IInspectable const&,
                              MUX::RoutedEventArgs const&) {
        try {
          auto& s = SlotFor(target);
          if (s.building || s.token.empty() || bid.empty()) return;
          EmitSheetEvent(s.token, bid, BuildSheetFieldsJson(s));
        } catch (...) {
        }
      });

      if (leading) {
        left_panel.Children().Append(btn);
      } else {
        right_panel.Children().Append(btn);
      }
    }

    slot.buttons_row.Children().Append(left_panel);
    slot.buttons_row.Children().Append(right_panel);
    slot.buttons_row.Visibility(MUX::Visibility::Visible);
  } else {
    slot.buttons_row.Visibility(MUX::Visibility::Collapsed);
  }

  // Restore focus & selection if a field was focused before rebuild.
  if (!focused_field_id.empty()) {
    auto it = slot.fields.find(focused_field_id);
    if (it != slot.fields.end()) {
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
            int32_t c_start = std::clamp(sel_start, 0, text_len);
            int32_t c_len = std::clamp(sel_len, 0, text_len - c_start);
            it->second.text_box.Select(c_start, c_len);
          }
        }
      } catch (...) {
      }
    }
  }
}

void ClearSheetControls(SheetSlot& slot) {
  SheetBuildingScope scope(slot);
  slot.closing_revoker.revoke();
  slot.opened_revoker.revoke();
  slot.key_down_revoker.revoke();
  slot.key_up_revoker.revoke();

  for (auto& kv : slot.fields) {
    if (kv.second.text_box) {
      DetachElement(kv.second.text_box);
      kv.second.text_box = nullptr;
    }
    if (kv.second.pass_box) {
      DetachElement(kv.second.pass_box);
      kv.second.pass_box = nullptr;
    }
  }
  slot.fields.clear();
  slot.field_order.clear();
  slot.capture_focus_host = nullptr;
  slot.download_progress = nullptr;
  slot.download_text = nullptr;
  slot.download_percent = nullptr;
  slot.container = nullptr;
  slot.title_row = nullptr;
  slot.message_text = nullptr;
  slot.body_scroll = nullptr;
  slot.groups_host = nullptr;
  slot.error_text = nullptr;
  slot.buttons_row = nullptr;
  slot.dialog = nullptr;
  slot.window_modal.Close();
  slot.last_state_sig.clear();
  slot.account = AccountSheetKind::None;
  slot.capture = false;
  slot.has_buttons = false;
  slot.cancel_btn_id.clear();
  slot.cancel_btn_enabled = false;
  slot.primary_btn_id.clear();
  slot.primary_btn_enabled = false;
}

bool CreateAndShowSheetDialog(SheetTarget target,
                              MUX::XamlRoot xaml_root,
                              const MdJsonValue& state) {
  auto& slot = SlotFor(target);
  ClearSheetControls(slot);

  std::string token = state.GetString("sheet");
  uint64_t gen = ++slot.generation;

  try {
    if (target == SheetTarget::Main) {
      xaml_root = slot.window_modal.Open();
    }
    MUXC::ContentDialog dialog;
    dialog.XamlRoot(xaml_root);
    dialog.RequestedTheme(MUX::ElementTheme::Light);
    dialog.Background(Brush(kColorWhite));
    dialog.BorderBrush(Brush(kColorShellBorder));
    dialog.BorderThickness(MUX::Thickness{1, 1, 1, 1});
    dialog.CornerRadius(UniformRadius(7.0));
    dialog.PrimaryButtonText(L"");
    dialog.SecondaryButtonText(L"");
    dialog.CloseButtonText(L"");
    auto res = dialog.Resources();
    res.Insert(winrt::box_value(L"ContentDialogMaxWidth"),
               winrt::box_value(640.0));
    res.Insert(winrt::box_value(L"ContentDialogMinWidth"),
               winrt::box_value(280.0));
    if (target == SheetTarget::Main) slot.account = AccountSheetFor(state);
    if (state.Find("update") || state.GetBool("vaultUnlock") || state.GetBool("wakeSetup")) {
      StyleControlledDialog(dialog, StatusSheetWidth(state, xaml_root));
    } else if (target == SheetTarget::Main &&
        state.GetString("kind") == "controlled-setup") {
      const auto root_w = xaml_root.Size().Width;
      StyleControlledDialog(dialog,
          root_w > 0 ? std::clamp(root_w - 32.0, 280.0, 480.0) : 480.0);
    } else if (slot.account != AccountSheetKind::None) {
      dialog.CornerRadius(UniformRadius(18.0));
      dialog.BorderThickness(MUX::Thickness{0, 0, 0, 0});
      res.Insert(winrt::box_value(L"ContentDialogMinWidth"), winrt::box_value(268.0));
      res.Insert(winrt::box_value(L"ContentDialogMaxWidth"), winrt::box_value(400.0));
      res.Insert(winrt::box_value(L"ContentDialogSmokeFill"),
                 Brush(WUI::Color{82, 0x1C, 0x23, 0x20}));
      res.Insert(winrt::box_value(L"ContentDialogTopOverlay"), Brush(kColorTransparent));
      res.Insert(winrt::box_value(L"ContentDialogSeparatorThickness"),
                 winrt::box_value(MUX::Thickness{0, 0, 0, 0}));
      res.Insert(winrt::box_value(L"TextControlBackgroundFocused"), Brush(kAccountField));
      res.Insert(winrt::box_value(L"TextControlBackgroundPointerOver"), Brush(kAccountField));
      res.Insert(winrt::box_value(L"TextControlBorderBrushFocused"), Brush(kAccountAccent));
      res.Insert(winrt::box_value(L"TextControlBorderBrushPointerOver"), Brush(kAccountBorder));
      res.Insert(winrt::box_value(L"TextControlButtonForeground"), Brush(kAccountMuted));
    }

    MUXC::Grid container;
    for (int i = 0; i < 5; ++i) {
      MUXC::RowDefinition rd;
      rd.Height(i == 2 ? MUX::GridLength{1.0, MUX::GridUnitType::Star}
                       : MUX::GridLengthHelper::Auto());
      container.RowDefinitions().Append(rd);
    }

    MUXC::StackPanel title_row;
    title_row.Orientation(MUXC::Orientation::Horizontal);
    title_row.Spacing(8.0);
    title_row.Margin(MUX::Thickness{0, 0, 0, 10});
    MUXC::Grid::SetRow(title_row, 0);
    if (slot.account == AccountSheetKind::None) {
      container.Children().Append(title_row);
    }

    MUXC::TextBlock message_text;
    message_text.FontFamily(UiFont());
    message_text.FontSize(12.5);
    message_text.Foreground(Brush(kColorTextSecondary));
    message_text.TextWrapping(MUX::TextWrapping::Wrap);
    message_text.Margin(MUX::Thickness{0, 0, 0, 12});
    MUXC::Grid::SetRow(message_text, 1);
    container.Children().Append(message_text);

    MUXC::ScrollViewer body_scroll;
    body_scroll.VerticalScrollBarVisibility(MUXC::ScrollBarVisibility::Auto);
    body_scroll.HorizontalScrollBarVisibility(
        MUXC::ScrollBarVisibility::Disabled);
    MUXC::StackPanel groups_host;
    groups_host.Spacing(10.0);
    body_scroll.Content(groups_host);
    MUXC::Grid::SetRow(body_scroll, 2);
    container.Children().Append(body_scroll);

    MUXC::TextBlock error_text;
    error_text.FontFamily(UiFont());
    error_text.FontSize(12.0);
    error_text.Foreground(Brush(kColorDanger));
    error_text.TextWrapping(MUX::TextWrapping::Wrap);
    error_text.Margin(MUX::Thickness{2, 8, 2, 0});
    MUXC::Grid::SetRow(error_text, 3);
    container.Children().Append(error_text);

    MUXC::Grid buttons_row;
    buttons_row.Margin(MUX::Thickness{0, 18, 0, 0});
    MUXC::ColumnDefinition bc0;
    bc0.Width(MUX::GridLengthHelper::Auto());
    MUXC::ColumnDefinition bc1;
    bc1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
    buttons_row.ColumnDefinitions().Append(bc0);
    buttons_row.ColumnDefinitions().Append(bc1);
    MUXC::Grid::SetRow(buttons_row, 4);
    container.Children().Append(buttons_row);
    if (slot.account != AccountSheetKind::None) {
      // The dialog's initial tab stop should be in the form before the close button.
      container.Children().Append(title_row);
    }

    dialog.Content(container);

    slot.dialog = dialog;
    slot.container = container;
    slot.title_row = title_row;
    slot.message_text = message_text;
    slot.body_scroll = body_scroll;
    slot.groups_host = groups_host;
    slot.error_text = error_text;
    slot.buttons_row = buttons_row;
    slot.token = token;
    slot.programmatic_close = false;
    slot.notify_on_close = true;

    RebuildSheetContent(slot, target, state, xaml_root);

    slot.key_down_revoker = dialog.PreviewKeyDown(
        winrt::auto_revoke,
        [target](winrt::Windows::Foundation::IInspectable const&,
                 MUXI::KeyRoutedEventArgs const& args) {
          try {
            HandleSheetCaptureKey(target, args, /*is_down=*/true);
          } catch (...) {
          }
        });
    slot.key_up_revoker = dialog.PreviewKeyUp(
        winrt::auto_revoke,
        [target](winrt::Windows::Foundation::IInspectable const&,
                 MUXI::KeyRoutedEventArgs const& args) {
          try {
            HandleSheetCaptureKey(target, args, /*is_down=*/false);
          } catch (...) {
          }
        });

    slot.opened_revoker = dialog.Opened(
        winrt::auto_revoke,
        [target, gen](MUXC::ContentDialog const&,
                      MUXC::ContentDialogOpenedEventArgs const&) {
          try {
            auto& s = SlotFor(target);
            if (s.generation != gen) return;
            if (s.capture && s.capture_focus_host) {
              s.capture_focus_host.Focus(MUX::FocusState::Programmatic);
              return;
            }
            for (const auto& fid : s.field_order) {
              auto it = s.fields.find(fid);
              if (it == s.fields.end()) continue;
              if (it->second.secure && it->second.pass_box &&
                  it->second.pass_box.IsEnabled()) {
                it->second.pass_box.Focus(MUX::FocusState::Programmatic);
                return;
              }
              if (!it->second.secure && it->second.text_box &&
                  it->second.text_box.IsEnabled()) {
                it->second.text_box.Focus(MUX::FocusState::Programmatic);
                return;
              }
            }
          } catch (...) {
          }
        });

    slot.closing_revoker = dialog.Closing(
        winrt::auto_revoke,
        [target, gen](MUXC::ContentDialog const&,
                      MUXC::ContentDialogClosingEventArgs const& args) {
          try {
            auto& s = SlotFor(target);
            if (s.generation != gen || s.programmatic_close) {
              return;
            }
            // User pressed Esc: route to the designated cancel button if any.
            if (!s.cancel_btn_id.empty()) {
              args.Cancel(true);
              if (s.cancel_btn_enabled && !s.token.empty()) {
                EmitSheetEvent(s.token, s.cancel_btn_id,
                               BuildSheetFieldsJson(s));
              }
              return;
            }
            // Buttonless progress sheets (e.g. logging out / installing) cannot
            // be dismissed with Esc.
            if (!s.has_buttons) {
              args.Cancel(true);
              return;
            }
          } catch (...) {
          }
        });

    auto alive = GetLifetime();
    auto dq = GetDispatcherQueue();
    auto op = dialog.ShowAsync();
    slot.dialog_showing = true;
    if (target == SheetTarget::Main) {
      NotifyMainModalStateChanged();
    }

    op.Completed([target, gen, alive, dq,
                  restore_proxy_focus = target == SheetTarget::Settings &&
                      state.GetBool("restoreSettingsProxyFocus"),
                  report_failure = !state.GetBool("replaceExisting", true)](
                     winrt::Windows::Foundation::IAsyncOperation<
                         MUXC::ContentDialogResult> const&,
                     winrt::Windows::Foundation::AsyncStatus status) {
      if (!alive || !alive->load() || !dq) {
        return;
      }
      const bool failed = report_failure &&
                          status == winrt::Windows::Foundation::AsyncStatus::Error;
      dq.TryEnqueue([target, gen, alive, failed, restore_proxy_focus]() {
        if (!alive->load()) {
          return;
        }
        auto& s = SlotFor(target);
        if (s.generation != gen) {
          return;
        }
        std::string closed_token = s.token;
        bool should_notify = s.notify_on_close && !closed_token.empty();
        s.dialog_showing = false;
        s.programmatic_close = false;
        s.notify_on_close = false;
        s.token.clear();
        ClearSheetControls(s);

        if (restore_proxy_focus && !failed && !s.has_pending) {
          FocusSettingsProxyButton();
        }
        if (should_notify) {
          EmitSheetEvent(closed_token, failed ? "_failed" : "_closed");
        }
        if (target == SheetTarget::Main) {
          NotifyMainModalStateChanged();
        }

        if (s.has_pending) {
          MdJsonValue next = std::move(s.pending_state);
          s.has_pending = false;
          s.pending_state.Clear();
          MUX::XamlRoot next_root = (target == SheetTarget::Settings)
                                        ? GetSettingsXamlRoot()
                                        : GetMainPageXamlRoot();
          if (!next_root ||
              (target == SheetTarget::Main &&
               IsAlertContentDialogShowingOnMain()) ||
              !CreateAndShowSheetDialog(target, next_root, next)) {
            std::string failed_token = next.GetString("sheet");
            if (!failed_token.empty()) {
              const bool replace_existing =
                  next.GetBool("replaceExisting", true);
              EmitSheetEvent(failed_token,
                             replace_existing ? "_closed" : "_failed");
            }
          }
        }
      });
    });

    return true;
  } catch (const winrt::hresult_error& e) {
    LogHresult("CreateAndShowSheetDialog failed", e.code());
  } catch (...) {
    LogDebug("CreateAndShowSheetDialog failed with unknown exception.");
  }

  slot.dialog_showing = false;
  slot.token.clear();
  ClearSheetControls(slot);
  if (target == SheetTarget::Main) {
    NotifyMainModalStateChanged();
  }
  return false;
}

// ---------------------------------------------------------------------------
// 2. Native Alerts (Per-HWND lanes: ContentDialog on main + Owned WinUI Window
//    for session windows and alerts stacked above a main-window Form Sheet)
// ---------------------------------------------------------------------------

struct AlertRequest {
  HWND owner_hwnd = nullptr;
  int64_t request_id = 0;
  std::string alert_id;
  std::string title;
  std::string message;
  std::string style;
  MdJsonValue lan_verification;
  SessionCard session_card = SessionCard::None;
  std::string session_id;
  MdJsonValue session_card_details;
  std::vector<std::string> buttons;
  int cancel_index = -1;
  int destructive_index = -1;
  bool has_checkbox = false;
  std::string checkbox_label;
  bool checkbox_checked = false;
  bool has_input = false;
  bool input_secure = false;
  std::string input_placeholder;
  std::string input_value;
  bool has_countdown = false;
  int countdown_index = -1;
  int countdown_seconds = 0;
  bool countdown_auto = false;
  std::string countdown_suffix = " ({0}s)";

  bool IsRemotePassword() const {
    return style == "remote-password" && has_input && input_secure &&
           buttons.size() == 2 && cancel_index == 1;
  }

  bool IsRemoteConnecting() const { return style == "remote-connecting"; }

  bool UsesSessionOverlay() const {
    return IsRemoteConnecting() || session_card != SessionCard::None;
  }

  bool IsLanVerification() const {
    return style == "lan-unverified" && lan_verification.IsObject() &&
           buttons.size() == 2 && cancel_index == 0 && !has_countdown &&
           !has_input && !has_checkbox;
  }

  std::string CountdownSuffix(int seconds) const {
    auto suffix = countdown_suffix;
    const auto pos = suffix.find("{0}");
    if (pos != std::string::npos) suffix.replace(pos, 3, std::to_string(seconds));
    return suffix;
  }
};

struct ActiveAlert {
  AlertRequest req;
  HWND owner_hwnd = nullptr;
  bool answered = false;
  bool dismissed = false;
  bool programmatic_close = false;
  bool using_stacked_window = false;
  bool host_disabled = false;
  int chosen_button = -1;
  int countdown_remaining = 0;
  uint64_t generation = 0;

  MainWindowModalHost window_modal;
  MUXC::ContentDialog dialog{nullptr};
  HWND stacked_hwnd = nullptr;
  HWND stacked_island_hwnd = nullptr;
  MUXH::DesktopWindowXamlSource stacked_source{nullptr};
  MUXH::DesktopWindowXamlSource::TakeFocusRequested_revoker stacked_focus_revoker;
  MUX::FrameworkElement::Loaded_revoker stacked_loaded_revoker;

  MUXC::TextBox input_tb{nullptr};
  MUXC::PasswordBox input_pb{nullptr};
  MUXC::CheckBox check_box{nullptr};
  MUXCP::ToggleButton iso_choice{nullptr};
  MUXC::Button primary_btn{nullptr};
  MUXC::TextBlock countdown_label{nullptr};
  MUD::DispatcherQueueTimer countdown_timer{nullptr};
  MUD::DispatcherQueueTimer::Tick_revoker countdown_revoker;

  MUXC::ContentDialog::Closing_revoker closing_revoker;
  MUXC::ContentDialog::Opened_revoker opened_revoker;
};

struct AlertLane {
  HWND owner_hwnd = nullptr;
  bool closing = false;
  std::unique_ptr<ActiveAlert> current;
  std::deque<AlertRequest> waiting;
};

std::unordered_map<HWND, std::unique_ptr<AlertLane>> g_alert_lanes;
bool g_stacked_alert_class_registered = false;
uint64_t g_next_alert_gen = 0;

AlertLane* FindAlertLane(HWND owner_hwnd) {
  auto it = g_alert_lanes.find(owner_hwnd);
  return it == g_alert_lanes.end() ? nullptr : it->second.get();
}

AlertLane& GetOrCreateAlertLane(HWND owner_hwnd) {
  auto& ptr = g_alert_lanes[owner_hwnd];
  if (!ptr) {
    ptr = std::make_unique<AlertLane>();
    ptr->owner_hwnd = owner_hwnd;
  }
  return *ptr;
}

AlertLane* FindLaneByAlertGen(uint64_t gen) {
  for (auto& kv : g_alert_lanes) {
    if (kv.second && kv.second->current &&
        kv.second->current->generation == gen) {
      return kv.second.get();
    }
  }
  return nullptr;
}

AlertLane* FindLaneByStackedHwnd(HWND stacked_hwnd) {
  for (auto& kv : g_alert_lanes) {
    if (kv.second && kv.second->current &&
        kv.second->current->using_stacked_window &&
        kv.second->current->stacked_hwnd == stacked_hwnd) {
      return kv.second.get();
    }
  }
  return nullptr;
}

void PruneEmptyLane(HWND owner_hwnd) {
  auto it = g_alert_lanes.find(owner_hwnd);
  if (it != g_alert_lanes.end() && it->second && !it->second->current &&
      it->second->waiting.empty()) {
    g_alert_lanes.erase(it);
  }
}

bool IsAlertContentDialogShowingOnMain() {
  AlertLane* lane = FindAlertLane(GetHostHwnd());
  return lane && lane->current && !lane->current->using_stacked_window;
}

void PresentNextWaitingAlert(HWND owner_hwnd);

void StopAlertCountdown(ActiveAlert& alert) {
  alert.countdown_revoker.revoke();
  if (alert.countdown_timer) {
    try {
      alert.countdown_timer.Stop();
    } catch (...) {
    }
    alert.countdown_timer = nullptr;
  }
}

void ReadAlertValues(const ActiveAlert& alert,
                     std::string* out_text,
                     bool* out_checked) {
  out_text->clear();
  *out_checked = false;
  try {
    if (alert.req.has_input) {
      if (alert.req.input_secure && alert.input_pb) {
        *out_text = WideToUtf8(alert.input_pb.Password());
      } else if (!alert.req.input_secure && alert.input_tb) {
        *out_text = WideToUtf8(alert.input_tb.Text());
      }
    }
    if (alert.req.has_checkbox && alert.check_box) {
      auto ref = alert.check_box.IsChecked();
      *out_checked = ref && ref.Value();
    }
    if (alert.iso_choice) {
      auto ref = alert.iso_choice.IsChecked();
      *out_text = ref && ref.Value() ? "ISO" : "Not ISO";
    }
  } catch (...) {
  }
}

void FinishActiveAlert(ActiveAlert* alert, bool ok) {
  if (!alert) {
    return;
  }
  StopAlertCountdown(*alert);
  if (!alert->answered) {
    alert->answered = true;
    if (!ok) {
      EmitAlertResult(alert->owner_hwnd, alert->req.request_id, false);
    } else {
      std::string text;
      bool checked = false;
      int btn = alert->dismissed ? -1 : alert->chosen_button;
      if (btn < 0 || btn >= static_cast<int>(alert->req.buttons.size())) {
        btn = -1;
      }
      if (btn == 0 ||
          (!alert->req.IsRemotePassword() &&
           alert->req.session_card == SessionCard::None)) {
        ReadAlertValues(*alert, &text, &checked);
      }
      EmitAlertResult(alert->owner_hwnd, alert->req.request_id, true, btn, text,
                      checked);
    }
  }
}

void FocusAlertInitialControl(ActiveAlert& cur) {
  try {
    if (cur.using_stacked_window && cur.stacked_island_hwnd &&
        IsWindow(cur.stacked_island_hwnd)) {
      auto gen = cur.generation;
      SetFocus(cur.stacked_island_hwnd);
      if (!FindLaneByAlertGen(gen)) {
        return;
      }
    }
    if (cur.req.has_input) {
      if (cur.req.input_secure && cur.input_pb) {
        auto input = cur.input_pb;
        input.Focus(MUX::FocusState::Programmatic);
        input.SelectAll();
      } else if (!cur.req.input_secure && cur.input_tb) {
        auto input = cur.input_tb;
        input.Focus(MUX::FocusState::Programmatic);
        input.SelectAll();
      }
    } else if (cur.primary_btn) {
      cur.primary_btn.Focus(MUX::FocusState::Programmatic);
    } else if (cur.using_stacked_window && cur.stacked_source) {
      MUXH::XamlSourceFocusNavigationRequest req(
          MUXH::XamlSourceFocusNavigationReason::First);
      cur.stacked_source.NavigateFocus(req);
    }
  } catch (...) {
  }
}

void CloseActiveAlertVisual(ActiveAlert& alert, bool restore_foreground = true) {
  alert.programmatic_close = true;
  StopAlertCountdown(alert);
  if (alert.req.UsesSessionOverlay()) {
    alert.window_modal.Close();
  } else if (alert.using_stacked_window) {
    alert.stacked_loaded_revoker.revoke();
    alert.stacked_focus_revoker.revoke();
    if (alert.stacked_source) {
      try {
        alert.stacked_source.Content(nullptr);
        alert.stacked_source.Close();
      } catch (...) {
      }
      alert.stacked_source = nullptr;
    }
    HWND hwnd = alert.stacked_hwnd;
    alert.stacked_hwnd = nullptr;
    alert.stacked_island_hwnd = nullptr;
    if (alert.host_disabled) {
      alert.host_disabled = false;
      HWND owner = alert.owner_hwnd;
      if (owner && IsWindow(owner) && !IsWindowSessionSheetOpen(owner)) {
        EnableWindow(owner, TRUE);
        if (restore_foreground && IsWindowVisible(owner) && !IsIconic(owner)) {
          SetForegroundWindow(owner);
        }
      }
    }
    if (hwnd && IsWindow(hwnd)) {
      DestroyWindow(hwnd);
    }
  } else if (alert.dialog) {
    try {
      alert.dialog.Hide();
    } catch (...) {
    }
  }
}

void ScheduleNextAlert(HWND owner_hwnd) {
  auto alive = GetLifetime();
  auto dq = GetDispatcherQueue();
  if (!alive || !alive->load() || !owner_hwnd) return;
  try {
    if (dq && dq.TryEnqueue([alive, owner_hwnd]() {
          if (alive->load()) PresentNextWaitingAlert(owner_hwnd);
        })) {
      return;
    }
  } catch (const winrt::hresult_error& e) {
    LogHresult("Queue next alert failed", e.code());
  }
  if (IsRemoteChromePanelsEnabled(owner_hwnd)) {
    PresentNextWaitingAlert(owner_hwnd);
    if (!IsWindowModalAlertOpen(owner_hwnd)) {
      OnRemoteChromeModalChanged(owner_hwnd, /*modal_open=*/false);
    }
  }
}

void TriggerAlertButton(uint64_t gen, int button_index) {
  AlertLane* lane = FindLaneByAlertGen(gen);
  if (!lane || !lane->current) {
    return;
  }
  HWND owner = lane->owner_hwnd;
  auto& active = *lane->current;
  if (active.req.IsRemotePassword() && active.programmatic_close) {
    return;
  }
  if (active.req.session_card != SessionCard::None) {
    if (!IsRemoteSessionSelected(owner, active.req.session_id)) {
      button_index = -1;
    } else if (button_index == 0 && active.input_pb &&
               active.input_pb.Password().empty()) {
      return;
    }
  }
  active.chosen_button = button_index;
  if (active.using_stacked_window || active.req.UsesSessionOverlay()) {
    auto finished = std::move(lane->current);
    FinishActiveAlert(finished.get(), /*ok=*/true);
    CloseActiveAlertVisual(*finished, /*restore_foreground=*/true);
    if (owner == GetHostHwnd()) {
      NotifyMainModalStateChanged();
    } else if (auto* next = FindAlertLane(owner);
               next && !next->current && next->waiting.empty() &&
               !IsWindowSessionSheetOpen(owner)) {
      OnRemoteChromeModalChanged(owner, /*modal_open=*/false);
    }
    PruneEmptyLane(owner);
    ScheduleNextAlert(owner);
  } else {
    active.programmatic_close = true;
    try {
      if (active.dialog) {
        active.dialog.Hide();
      }
    } catch (...) {
    }
  }
}

void StartAlertCountdown(ActiveAlert& active) {
  if (!active.req.has_countdown || !active.countdown_label ||
      active.req.countdown_seconds <= 0) {
    return;
  }
  auto dq = GetDispatcherQueue();
  auto alive = GetLifetime();
  if (!dq || !alive) {
    return;
  }
  active.countdown_remaining = active.req.countdown_seconds;
  uint64_t gen = active.generation;

  try {
    auto timer = dq.CreateTimer();
    timer.Interval(std::chrono::seconds(1));
    timer.IsRepeating(true);
    active.countdown_revoker = timer.Tick(
        winrt::auto_revoke,
        [gen, alive](MUD::DispatcherQueueTimer const&,
                     winrt::Windows::Foundation::IInspectable const&) {
          if (!alive->load()) {
            return;
          }
          AlertLane* lane = FindLaneByAlertGen(gen);
          if (!lane || !lane->current) {
            return;
          }
          auto& cur = *lane->current;
          if (cur.dismissed || cur.answered) {
            StopAlertCountdown(cur);
            return;
          }
          cur.countdown_remaining -= 1;
          const std::string& base =
              cur.req.buttons[static_cast<size_t>(cur.req.countdown_index)];
          if (cur.countdown_remaining > 0) {
            std::string label = base + cur.req.CountdownSuffix(cur.countdown_remaining);
            try {
              if (cur.countdown_label) {
                cur.countdown_label.Text(Utf8ToWide(label));
              }
            } catch (...) {
            }
            return;
          }
          StopAlertCountdown(cur);
          try {
            if (cur.countdown_label) {
              cur.countdown_label.Text(Utf8ToWide(base));
            }
          } catch (...) {
          }
          if (cur.req.countdown_auto) {
            TriggerAlertButton(gen, cur.req.countdown_index);
          }
        });
    active.countdown_timer = timer;
    timer.Start();
  } catch (...) {
  }
}

bool HasRemotePassword(winrt::hstring const& value) {
  // Match Dart String.trim() for enabling the default action.
  constexpr std::wstring_view whitespace =
      L"\t\n\v\f\r \u0085\u00A0\u1680\u2000\u2001\u2002\u2003\u2004\u2005"
      L"\u2006\u2007\u2008\u2009\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF";
  return std::wstring_view(value).find_first_not_of(whitespace) !=
         std::wstring_view::npos;
}

MUXC::StackPanel BuildRemotePasswordContent(ActiveAlert& active,
                                           double inner_width,
                                           const SessionPalette& palette) {
  constexpr SessionPaint ink{{255, 0x1C, 0x23, 0x20}, session_night::text};
  constexpr SessionPaint muted{{255, 0x5C, 0x66, 0x60}, session_night::secondary};
  constexpr SessionPaint border{{255, 0xDA, 0xDD, 0xD7}, session_night::outline};
  constexpr SessionPaint green{{255, 0x16, 0x82, 0x5D}, session_night::accent};
  constexpr SessionPaint surface{{255, 0xF3, 0xF4, 0xF1}, session_night::page};
  const auto& req = active.req;
  const uint64_t gen = active.generation;

  MUXC::StackPanel body;
  body.Width(inner_width);
  body.Spacing(14.0);
  auto title = MakeText(req.title, 20.0, kWeightBold, ink.light, true);
  title.Foreground(palette(ink));
  title.LineHeight(24.0);
  body.Children().Append(title);
  auto message = MakeText(req.message, 14.0, kWeightNormal, muted.light, true);
  message.Foreground(palette(muted));
  message.LineHeight(19.0);
  body.Children().Append(message);

  MUXC::PasswordBox password;
  password.Height(50.0);
  password.CornerRadius(UniformRadius(10.0));
  password.Padding(MUX::Thickness{15, 0, 15, 0});
  password.VerticalContentAlignment(MUX::VerticalAlignment::Center);
  password.Background(palette({kColorWhite, session_night::card}));
  password.Foreground(palette(ink));
  password.BorderBrush(palette(border));
  password.BorderThickness(MUX::Thickness{1, 1, 1, 1});
  password.FontFamily(UiFont());
  password.FontSize(20.0);
  password.PasswordRevealMode(MUXC::PasswordRevealMode::Peek);
  password.PlaceholderText(Utf8ToWide(req.input_placeholder));
  MUX::Automation::AutomationProperties::SetName(
      password, password.PlaceholderText());
  active.input_pb = password;
  body.Children().Append(password);

  MUXC::Grid footer;
  footer.ColumnSpacing(10.0);
  MUXC::ColumnDefinition check_column;
  MUXC::ColumnDefinition button_column;
  button_column.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
  footer.ColumnDefinitions().Append(check_column);
  footer.ColumnDefinitions().Append(button_column);
  if (req.has_checkbox) {
    MUXC::CheckBox remember;
    remember.MinWidth(0.0);
    remember.VerticalAlignment(MUX::VerticalAlignment::Center);
    auto label = MakeText(req.checkbox_label, 14.0, kWeightNormal, ink.light, true);
    label.Foreground(palette(ink));
    remember.Content(label);
    remember.IsChecked(req.checkbox_checked);
    active.check_box = remember;
    footer.Children().Append(remember);
  }

  MUXC::StackPanel actions;
  actions.Orientation(MUXC::Orientation::Horizontal);
  actions.VerticalAlignment(MUX::VerticalAlignment::Center);
  actions.Spacing(10.0);
  for (int i : {1, 0}) {
    const bool primary = i == 0;
    MUXC::Button button;
    button.Height(40.0);
    button.MinWidth(0.0);
    const double padding = primary ? 22.0 : 18.0;
    button.Padding(MUX::Thickness{padding, 0, padding, 0});
    button.CornerRadius(UniformRadius(20.0));
    button.FontFamily(UiFont());
    button.FontSize(14.0);
    button.FontWeight(primary ? kWeightBold : kWeightNormal);
    button.Content(winrt::box_value(Utf8ToWide(req.buttons[i])));
    if (primary) {
      StyleSessionButton(button, palette, green,
                         {{255, 0x12, 0x72, 0x51}, {255, 0x29, 0x91, 0x6A}},
                         {{255, 0x0E, 0x5F, 0x43}, {255, 0x24, 0x81, 0x5E}},
                         kColorWhite, kColorWhite, kColorWhite);
      button.Resources().Insert(winrt::box_value(L"ButtonBackgroundDisabled"),
                                palette(surface));
      button.Resources().Insert(winrt::box_value(L"ButtonForegroundDisabled"),
                                palette(muted));
      button.IsEnabled(false);
      active.primary_btn = button;
    } else {
      StyleSessionButton(button, palette, surface,
                         {{255, 0xE6, 0xE8, 0xE3}, session_night::raised},
                         border, ink, ink, ink);
    }
    button.Click([gen, i](winrt::Windows::Foundation::IInspectable const&,
                          MUX::RoutedEventArgs const&) {
      TriggerAlertButton(gen, i);
    });
    actions.Children().Append(button);
  }
  MUXC::Grid::SetColumn(actions, 1);
  footer.Children().Append(actions);
  body.Children().Append(footer);

  const auto primary = active.primary_btn;
  password.PasswordChanged(
      [primary](winrt::Windows::Foundation::IInspectable const& sender,
                MUX::RoutedEventArgs const&) {
        primary.IsEnabled(
            HasRemotePassword(sender.as<MUXC::PasswordBox>().Password()));
      });
  password.KeyDown(
      [gen, primary](winrt::Windows::Foundation::IInspectable const&,
                     MUXI::KeyRoutedEventArgs const& args) {
        if (args.Key() == WSys::VirtualKey::Enter) {
          args.Handled(true);
          if (primary.IsEnabled()) TriggerAlertButton(gen, 0);
        }
      });
  body.PreviewKeyDown([gen](winrt::Windows::Foundation::IInspectable const&,
                           MUXI::KeyRoutedEventArgs const& args) {
    if (args.Key() == WSys::VirtualKey::Escape) {
      args.Handled(true);
      TriggerAlertButton(gen, 1);
    }
  });
  return body;
}

MUXC::StackPanel BuildLanVerificationContent(ActiveAlert& active,
                                            double width, double room) {
  const auto& request = active.req;
  const auto& check = request.lan_verification;
  const auto fingerprint = check.GetString("fingerprint");
  auto set_line_height = [&](const MUXC::TextBlock& text, double height) {
    if (!fingerprint.empty()) {
      text.LineHeight(height);
      text.LineStackingStrategy(MUX::LineStackingStrategy::BlockLineHeight);
    }
  };
  MUXC::StackPanel card;
  card.Width(width - 48);
  card.Spacing(14);
  card.PreviewKeyDown([gen = active.generation](auto const&,
          const MUXI::KeyRoutedEventArgs& args) {
    if (args.Key() == WSys::VirtualKey::Escape) {
      args.Handled(true);
      TriggerAlertButton(gen, 0);
    }
  });
  card.Children().Append(MakeStatusIcon("exclamationmark.triangle.fill", 44, true));

  MUXC::StackPanel body;
  if (!fingerprint.empty()) body.UseLayoutRounding(false);
  body.Spacing(14);
  MUXC::StackPanel heading;
  heading.Spacing(6);
  auto title = MakeControlledText(request.title, 18, kWeightSemiBold,
      kControlledInk, true);
  set_line_height(title, 22);
  heading.Children().Append(title);
  auto intro = MakeControlledText(check.GetString("intro"), 13, kWeightNormal,
      kControlledMuted, true);
  set_line_height(intro, 20);
  heading.Children().Append(intro);
  body.Children().Append(heading);

  if (!fingerprint.empty()) {
    MUXC::StackPanel info;
    info.Spacing(6);
    auto label = MakeControlledText(check.GetString("fingerprintLabel"), 12,
        kWeightNormal, kControlledMuted, true);
    set_line_height(label, 14);
    info.Children().Append(label);
    auto code = MakeControlledText(fingerprint, 14, kWeightNormal, kControlledInk, true);
    code.FontFamily(MUXMedia::FontFamily(L"Consolas"));
    code.MaxWidth(176);
    code.HorizontalAlignment(MUX::HorizontalAlignment::Left);
    code.IsTextSelectionEnabled(true);
    set_line_height(code, 22);
    info.Children().Append(code);
    body.Children().Append(MakeStatusBox(info, kStatusSurface, {14, 14, 14, 14}));
  }
  auto guidance = MakeControlledText(check.GetString("guidance"), 12,
      kWeightNormal, kControlledMuted, true);
  set_line_height(guidance, 18);
  body.Children().Append(guidance);
  card.Children().Append(MakeStatusScroll(body, std::clamp(room - 182, 92.0, 340.0)));

  auto footer = MakeStatusActions();
  for (int index : {1, 0}) {
    auto button = MakeControlledButton(request.buttons[index],
        index == 0 ? ControlledButtonKind::Accent : ControlledButtonKind::Neutral);
    button.TabIndex(index);
    button.Click([gen = active.generation, index](auto const&, auto const&) {
      TriggerAlertButton(gen, index);
    });
    if (index == 0) active.primary_btn = button;
    footer.Children().Append(button);
  }
  card.Children().Append(footer);
  return card;
}

MUXC::StackPanel BuildAlertContent(ActiveAlert& active, double inner_width) {
  const auto& req = active.req;
  uint64_t gen = active.generation;

  MUXC::StackPanel root;
  root.Width(inner_width);
  root.Spacing(12.0);

  // Header: optional warning/critical icon + bold title.
  if (!req.title.empty()) {
    MUXC::StackPanel hdr;
    hdr.Orientation(MUXC::Orientation::Horizontal);
    hdr.Spacing(10.0);
    hdr.VerticalAlignment(MUX::VerticalAlignment::Center);

    if (req.style == "warning" || req.style == "critical") {
      bool critical = (req.style == "critical");
      MUXC::Border icon_box;
      icon_box.Width(28.0);
      icon_box.Height(28.0);
      icon_box.CornerRadius(UniformRadius(6.0));
      icon_box.Background(Brush(critical ? kColorDangerSoft : kColorWarnBg));
      icon_box.VerticalAlignment(MUX::VerticalAlignment::Center);
      auto ic = MakeIcon(
          critical ? "exclamationmark.circle.fill"
                   : "exclamationmark.triangle.fill",
          15.0, critical ? kColorDanger : kColorWarnAccent);
      ic.HorizontalAlignment(MUX::HorizontalAlignment::Center);
      icon_box.Child(ic);
      hdr.Children().Append(icon_box);
    }

    auto title_tb =
        MakeText(req.title, 16.0, kWeightSemiBold, kColorTextPrimary, true);
    title_tb.VerticalAlignment(MUX::VerticalAlignment::Center);
    hdr.Children().Append(title_tb);
    root.Children().Append(hdr);
  }

  // Message text (scrollable if very long).
  if (!req.message.empty()) {
    MUXC::ScrollViewer msg_scroll;
    msg_scroll.MaxHeight(260.0);
    msg_scroll.VerticalScrollBarVisibility(MUXC::ScrollBarVisibility::Auto);
    msg_scroll.HorizontalScrollBarVisibility(
        MUXC::ScrollBarVisibility::Disabled);
    auto msg_tb =
        MakeText(req.message, 13.0, kWeightNormal, kColorTextSecondary, true);
    msg_tb.IsTextSelectionEnabled(true);
    msg_scroll.Content(msg_tb);
    root.Children().Append(msg_scroll);
  }

  // Optional text or password input.
  if (req.has_input) {
    if (req.input_secure) {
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
      pb.PlaceholderText(Utf8ToWide(req.input_placeholder));
      pb.Password(Utf8ToWide(req.input_value));
      pb.KeyDown([gen](winrt::Windows::Foundation::IInspectable const&,
                       MUXI::KeyRoutedEventArgs const& args) {
        if (args.Key() == WSys::VirtualKey::Enter) {
          args.Handled(true);
          TriggerAlertButton(gen, 0);
        }
      });
      active.input_pb = pb;
      root.Children().Append(pb);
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
      tb.PlaceholderText(Utf8ToWide(req.input_placeholder));
      tb.Text(Utf8ToWide(req.input_value));
      tb.KeyDown([gen](winrt::Windows::Foundation::IInspectable const&,
                       MUXI::KeyRoutedEventArgs const& args) {
        if (args.Key() == WSys::VirtualKey::Enter) {
          args.Handled(true);
          TriggerAlertButton(gen, 0);
        }
      });
      active.input_tb = tb;
      root.Children().Append(tb);
    }
  }

  // Optional suppression checkbox.
  if (req.has_checkbox) {
    MUXC::CheckBox cb;
    cb.Content(
        MakeText(req.checkbox_label, 13.0, kWeightNormal, kColorTextPrimary, true));
    cb.IsChecked(req.checkbox_checked);
    active.check_box = cb;
    root.Children().Append(cb);
  }

  // Action buttons: index 0 is the primary/default button on the far right,
  // matching AppKit order reversed to Windows/UU right-aligned primary layout.
  MUXC::StackPanel btn_bar;
  btn_bar.Orientation(MUXC::Orientation::Horizontal);
  btn_bar.HorizontalAlignment(MUX::HorizontalAlignment::Right);
  btn_bar.Spacing(8.0);
  btn_bar.Margin(MUX::Thickness{0, 6, 0, 0});

  for (int i = static_cast<int>(req.buttons.size()) - 1; i >= 0; --i) {
    bool is_primary = (i == 0);
    bool is_destructive = (i == req.destructive_index);

    std::string label = req.buttons[static_cast<size_t>(i)];
    bool is_countdown_btn =
        req.has_countdown && req.countdown_index == i && req.countdown_seconds > 0;
    if (is_countdown_btn) {
      label += req.CountdownSuffix(req.countdown_seconds);
    }

    MUXC::Button btn;
    btn.MinWidth(68.0);
    btn.Height(32.0);
    btn.Padding(MUX::Thickness{14, 0, 14, 0});
    btn.CornerRadius(UniformRadius(4.0));

    auto txt = MakeText(
        label, 13.0, kWeightNormal,
        (is_primary || is_destructive) ? kColorWhite : kColorTextPrimary);
    if (is_countdown_btn) {
      active.countdown_label = txt;
    }
    btn.Content(txt);

    if (is_destructive) {
      StyleDangerButton(btn);
    } else if (is_primary) {
      StylePrimaryButton(btn);
    } else {
      StyleSecondaryButton(btn);
    }

    btn.Click([gen, i](winrt::Windows::Foundation::IInspectable const&,
                       MUX::RoutedEventArgs const&) {
      TriggerAlertButton(gen, i);
    });
    if (is_primary) {
      active.primary_btn = btn;
    }
    btn_bar.Children().Append(btn);
  }
  root.Children().Append(btn_bar);

  return root;
}

LRESULT CALLBACK StackedAlertWndProc(HWND hwnd,
                                     UINT msg,
                                     WPARAM wparam,
                                     LPARAM lparam) {
  switch (msg) {
    case WM_SIZE:
      if (wparam != SIZE_MINIMIZED) {
        if (AlertLane* lane = FindLaneByStackedHwnd(hwnd);
            lane && lane->current && lane->current->stacked_source) {
          RECT rc{};
          if (GetClientRect(hwnd, &rc)) {
            try {
              if (auto b = lane->current->stacked_source.SiteBridge()) {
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
      if (AlertLane* lane = FindLaneByStackedHwnd(hwnd);
          lane && lane->current && lane->current->stacked_source) {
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
            if (auto b = lane->current->stacked_source.SiteBridge()) {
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
        if (AlertLane* lane = FindLaneByStackedHwnd(hwnd);
            lane && lane->current) {
          HWND focused = GetFocus();
          if (!IsHwndOrChildLocal(lane->current->stacked_island_hwnd, focused)) {
            FocusAlertInitialControl(*lane->current);
          }
          return 0;
        }
      }
      break;

    case WM_CLOSE:
      if (AlertLane* lane = FindLaneByStackedHwnd(hwnd);
          lane && lane->current) {
        auto& cur = *lane->current;
        if (cur.req.cancel_index >= 0) {
          TriggerAlertButton(cur.generation, cur.req.cancel_index);
        } else if (cur.req.buttons.size() == 1) {
          TriggerAlertButton(cur.generation, 0);
        } else {
          HWND owner = lane->owner_hwnd;
          auto finished = std::move(lane->current);
          finished->dismissed = true;
          FinishActiveAlert(finished.get(), /*ok=*/true);
          CloseActiveAlertVisual(*finished, /*restore_foreground=*/true);
          if (owner == GetHostHwnd()) {
            NotifyMainModalStateChanged();
          } else if (auto* next = FindAlertLane(owner);
                     next && !next->current && next->waiting.empty() &&
                     !IsWindowSessionSheetOpen(owner)) {
            OnRemoteChromeModalChanged(owner, /*modal_open=*/false);
          }
          PruneEmptyLane(owner);
          ScheduleNextAlert(owner);
        }
        return 0;
      }
      break;

    case WM_DESTROY:
      if (AlertLane* lane = FindLaneByStackedHwnd(hwnd);
          lane && lane->current) {
        lane->current->stacked_hwnd = nullptr;
        lane->current->stacked_island_hwnd = nullptr;
      }
      break;

    default:
      break;
  }
  return DefWindowProcW(hwnd, msg, wparam, lparam);
}

bool EnsureAlertWindowClass() {
  if (g_stacked_alert_class_registered) {
    return true;
  }
  HMODULE mod = GetDllModule();
  if (!mod) {
    return false;
  }
  WNDCLASSEXW wc{};
  wc.cbSize = sizeof(wc);
  wc.style = CS_HREDRAW | CS_VREDRAW;
  wc.lpfnWndProc = StackedAlertWndProc;
  wc.hInstance = mod;
  wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
  wc.hbrBackground = reinterpret_cast<HBRUSH>(COLOR_WINDOW + 1);
  wc.lpszClassName = kAlertWindowClass;
  if (!RegisterClassExW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
    return false;
  }
  g_stacked_alert_class_registered = true;
  return true;
}

bool PresentOwnedAlertWindow(HWND owner, std::unique_ptr<ActiveAlert> active) {
  if (!EnsureAlertWindowClass() || !owner || !IsWindow(owner)) {
    return false;
  }

  active->owner_hwnd = owner;
  active->using_stacked_window = true;
  uint64_t gen = active->generation;

  int logical_w = (active->req.buttons.size() >= 3) ? 440 : 400;
  if (active->req.message.size() > 140 && logical_w < 420) {
    logical_w = 420;
  }
  double inner_w = static_cast<double>(logical_w - 44);
  int logical_h = 114;
  if (!active->req.title.empty()) {
    logical_h += 32;
  }
  if (!active->req.message.empty()) {
    logical_h += EstimateMessageHeightDip(active->req.message, inner_w) + 12;
  }
  if (active->req.has_input) {
    logical_h += 48;
  }
  if (active->req.has_checkbox) {
    logical_h += 36;
  }
  logical_h = std::clamp(logical_h, 152, 520);

  DWORD style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_CLIPCHILDREN;
  DWORD ex_style = WS_EX_DLGMODALFRAME;
  UINT dpi = QueryDpi(owner);
  RECT win_rc{};
  ComputeCenteredAlertRect(owner, logical_w, logical_h, style, ex_style, dpi,
                           &win_rc);

  std::wstring caption = Utf8ToWide(active->req.title);
  HWND hwnd = CreateWindowExW(ex_style, kAlertWindowClass, caption.c_str(),
                              style, win_rc.left, win_rc.top,
                              win_rc.right - win_rc.left,
                              win_rc.bottom - win_rc.top, owner, nullptr,
                              GetDllModule(), nullptr);
  if (!hwnd) {
    return false;
  }

  UINT actual_dpi = QueryDpi(hwnd);
  if (actual_dpi != dpi) {
    dpi = actual_dpi;
    ComputeCenteredAlertRect(owner, logical_w, logical_h, style, ex_style, dpi,
                             &win_rc);
    SetWindowPos(hwnd, nullptr, win_rc.left, win_rc.top,
                 win_rc.right - win_rc.left, win_rc.bottom - win_rc.top,
                 SWP_NOZORDER | SWP_NOACTIVATE);
  }

  TryLightTitleBar(hwnd);
  CopyOwnerIcons(hwnd, owner);

  active->stacked_hwnd = hwnd;
  try {
    winrt::Microsoft::UI::WindowId win_id =
        winrt::Microsoft::UI::GetWindowIdFromWindow(hwnd);
    active->stacked_source = MUXH::DesktopWindowXamlSource();
    auto source = active->stacked_source;
    source.Initialize(win_id);

    MUXC::Grid wrapper;
    wrapper.RequestedTheme(MUX::ElementTheme::Light);
    wrapper.Background(Brush(kColorWhite));
    wrapper.Padding(MUX::Thickness{22, 18, 22, 18});

    auto body = BuildAlertContent(*active, inner_w);
    wrapper.Children().Append(body);

    wrapper.PreviewKeyDown([gen](winrt::Windows::Foundation::IInspectable const&,
                                 MUXI::KeyRoutedEventArgs const& args) {
      AlertLane* lane = FindLaneByAlertGen(gen);
      if (!lane || !lane->current) {
        return;
      }
      if (args.Key() == WSys::VirtualKey::Escape) {
        args.Handled(true);
        auto& cur = *lane->current;
        if (cur.req.cancel_index >= 0) {
          TriggerAlertButton(gen, cur.req.cancel_index);
        } else if (cur.req.buttons.size() == 1) {
          TriggerAlertButton(gen, 0);
        }
      }
    });

    wrapper.KeyDown([gen](winrt::Windows::Foundation::IInspectable const&,
                          MUXI::KeyRoutedEventArgs const& args) {
      if (args.Handled() || args.Key() != WSys::VirtualKey::Enter) {
        return;
      }
      AlertLane* lane = FindLaneByAlertGen(gen);
      if (!lane || !lane->current || lane->current->req.buttons.empty()) {
        return;
      }
      args.Handled(true);
      TriggerAlertButton(gen, 0);
    });

    active->stacked_loaded_revoker = wrapper.Loaded(
        winrt::auto_revoke,
        [gen](winrt::Windows::Foundation::IInspectable const&,
              MUX::RoutedEventArgs const&) {
          AlertLane* lane = FindLaneByAlertGen(gen);
          if (!lane || !lane->current) {
            return;
          }
          FocusAlertInitialControl(*lane->current);
        });

    active->stacked_focus_revoker = source.TakeFocusRequested(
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

    source.Content(wrapper);
    auto bridge = source.SiteBridge();
    HWND island_hwnd =
        bridge ? winrt::Microsoft::UI::GetWindowFromWindowId(bridge.WindowId())
               : nullptr;
    if (!IsWindow(island_hwnd) || !IsWindow(owner)) {
      CloseActiveAlertVisual(*active, /*restore_foreground=*/false);
      return false;
    }

    // Refine height using XAML Measure when available so long messages or
    // wrapped buttons are never clipped.
    try {
      wrapper.Measure(winrt::Windows::Foundation::Size{
          static_cast<float>(logical_w), 560.0f});
      auto desired = wrapper.DesiredSize();
      if (desired.Height > 60.0f && desired.Height < 1000.0f) {
        int measured_h =
            std::clamp(static_cast<int>(std::ceil(desired.Height)) + 8, 140, 540);
        if (measured_h != logical_h) {
          logical_h = measured_h;
          ComputeCenteredAlertRect(owner, logical_w, logical_h, style, ex_style,
                                   dpi, &win_rc);
          SetWindowPos(hwnd, nullptr, win_rc.left, win_rc.top,
                       win_rc.right - win_rc.left, win_rc.bottom - win_rc.top,
                       SWP_NOZORDER | SWP_NOACTIVATE);
        }
      }
    } catch (...) {
    }

    RECT crc{};
    GetClientRect(hwnd, &crc);
    bridge.MoveAndResize(winrt::Windows::Graphics::RectInt32{
        0, 0, std::max(0, static_cast<int>(crc.right - crc.left)),
        std::max(0, static_cast<int>(crc.bottom - crc.top))});
    bridge.Show();

    active->stacked_island_hwnd = island_hwnd;
    if (owner != GetHostHwnd()) {
      DismissSessionFormSheet(owner, /*restore_focus=*/false,
                              /*remote_only=*/false);
      if (!IsWindow(owner) || !IsWindow(hwnd) || IsWindowModalAlertOpen(owner)) {
        CloseActiveAlertVisual(*active, /*restore_foreground=*/false);
        return false;
      }
    }
    auto& lane = GetOrCreateAlertLane(owner);
    lane.current = std::move(active);
    lane.current->host_disabled = true;
    EnableWindow(owner, FALSE);
    if (owner == GetHostHwnd()) {
      NotifyMainModalStateChanged();
    } else {
      OnRemoteChromeModalChanged(owner, /*modal_open=*/true);
    }
    ShowWindow(hwnd, SW_SHOW);
    SetForegroundWindow(hwnd);

    if (auto* current = FindLaneByAlertGen(gen)) {
      FocusAlertInitialControl(*current->current);
    }
    if (auto* current = FindLaneByAlertGen(gen)) {
      StartAlertCountdown(*current->current);
    }
    return true;
  } catch (const winrt::hresult_error& e) {
    LogHresult("PresentOwnedAlertWindow failed", e.code());
  } catch (...) {
  }

  if (auto* current = FindLaneByAlertGen(gen)) {
    active = std::move(current->current);
  }
  if (active) {
    CloseActiveAlertVisual(*active);
    if (owner != GetHostHwnd()) {
      OnRemoteChromeModalChanged(owner, /*modal_open=*/false);
    }
  }
  PruneEmptyLane(owner);
  return false;
}

bool PresentRemoteConnecting(HWND owner, std::unique_ptr<ActiveAlert> active) {
  const auto& req = active->req;
  if (!IsSessionWindowRegistered(owner) || req.buttons.size() != 1 ||
      req.cancel_index != 0) {
    return false;
  }

  constexpr SessionPaint surface{{255, 0xF3, 0xF4, 0xF1}, session_night::page};
  constexpr SessionPaint border{{255, 0xDA, 0xDD, 0xD7}, session_night::outline};
  constexpr WUI::Color blue{255, 0x2B, 0x5F, 0x8A};
  constexpr SessionPaint ink{{255, 0x1C, 0x23, 0x20}, session_night::text};
  constexpr SessionPaint muted{{255, 0x5C, 0x66, 0x60}, session_night::secondary};
  constexpr SessionPaint button_bg{{255, 0xE6, 0xE8, 0xE3}, session_night::raised};
  const uint64_t gen = active->generation;

  try {
    MUXC::Border page;
    SessionPalette palette;
    palette.Bind(page);
    page.Background(palette(surface));
    page.BorderBrush(palette(border));
    page.BorderThickness(MUX::Thickness{1, 1, 1, 1});
    page.CornerRadius(UniformRadius(12.0));

    MUXC::StackPanel body;
    body.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    body.VerticalAlignment(MUX::VerticalAlignment::Center);
    body.Margin(MUX::Thickness{16, 0, 16, 0});
    body.Spacing(18.0);
    page.Child(body);

    MUXC::Border tile;
    tile.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    tile.Width(160.0);
    tile.Height(100.0);
    tile.CornerRadius(UniformRadius(12.0));
    tile.Background(Brush(blue));
    tile.Shadow(MUXMedia::ThemeShadow{});
    tile.Translation({0.0f, 0.0f, 16.0f});
    body.Children().Append(tile);

    auto title = MakeText(req.title, 20.0, kWeightBold, ink.light, true);
    title.Foreground(palette(ink));
    title.TextAlignment(MUX::TextAlignment::Center);
    title.LineHeight(24.0);
    body.Children().Append(title);
    auto status = MakeText(req.message, 14.0, kWeightNormal, muted.light, true);
    status.Foreground(palette(muted));
    status.TextAlignment(MUX::TextAlignment::Center);
    status.LineHeight(17.0);
    body.Children().Append(status);

    MUXC::Button cancel;
    cancel.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    cancel.Height(36.0);
    cancel.MinWidth(64.0);
    cancel.Padding(MUX::Thickness{18, 0, 18, 0});
    cancel.CornerRadius(UniformRadius(18.0));
    cancel.FontFamily(UiFont());
    cancel.FontSize(14.0);
    cancel.Content(winrt::box_value(Utf8ToWide(req.buttons[0])));
    StyleSessionButton(cancel, palette, button_bg, border,
                       {{255, 0xD0, 0xD4, 0xCD}, session_night::border}, ink, ink, ink);
    cancel.Click([gen](auto const&, auto const&) { TriggerAlertButton(gen, 0); });
    cancel.Loaded([owner, gen](auto const&, auto const&) {
      if (auto* lane = FindLaneByAlertGen(gen);
          lane && IsHwndOrChildLocal(owner, GetForegroundWindow())) {
        try {
          lane->current->window_modal.source.NavigateFocus(
              MUXH::XamlSourceFocusNavigationRequest(
                  MUXH::XamlSourceFocusNavigationReason::First));
        } catch (const winrt::hresult_error& e) {
          LogHresult("Focus remote connecting card failed", e.code());
        }
      }
    });
    page.PreviewKeyDown([gen](auto const&, MUXI::KeyRoutedEventArgs const& args) {
      if (args.Key() == WSys::VirtualKey::Escape) {
        args.Handled(true);
        TriggerAlertButton(gen, 0);
      }
    });
    body.Children().Append(cancel);

    active->window_modal.Open(owner);
    auto root = active->window_modal.source.Content().as<MUXC::Grid>();
    root.Children().Append(page);
    GetOrCreateAlertLane(owner).current = std::move(active);
    OnRemoteChromeModalChanged(owner, /*modal_open=*/true);
    return true;
  } catch (const winrt::hresult_error& e) {
    LogHresult("Present remote connecting card failed", e.code());
  } catch (...) {
    LogDebug("Present remote connecting card failed with unknown exception.");
  }
  if (auto* lane = FindLaneByAlertGen(gen)) {
    auto failed = std::move(lane->current);
    CloseActiveAlertVisual(*failed);
  }
  return false;
}

MUXC::Border BuildSessionCard(ActiveAlert& active) {
  const auto& req = active.req;
  const auto kind = req.session_card;
  const auto gen = active.generation;
  const bool paused = kind == SessionCard::Paused;
  const bool disconnected = kind == SessionCard::Disconnected;
  const bool locked = kind == SessionCard::LockScreen;
  const bool layout = kind == SessionCard::Keyboard;
  const bool exit = kind == SessionCard::Exit;

  MUXC::Border card;
  card.Width(paused ? 360 : layout ? 460 : 400);
  card.Height(paused ? 224 : disconnected ? 202 : locked ? 357 : layout ? 311 : 144);
  card.Background(Brush(kColorWhite));
  card.CornerRadius(UniformRadius(18));
  card.Padding({24, 0, 24, 0});

  MUXC::Grid body;
  card.Child(body);
  if (!layout && !exit) {
    auto icon = MakeStatusIcon("lock");
    if (paused || disconnected) {
      auto glyph = icon.Child().as<MUXC::FontIcon>();
      glyph.Glyph(paused ? L"\uE769" : L"\uE8A7");  // Pause, Remove Link.
      if (disconnected) {
        icon.Background(Brush(kStatusRedSoft));
        glyph.Foreground(Brush(kStatusRed));
      }
    }
    if (paused) icon.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    PlaceSessionCardElement(body, icon, 24);
  }

  const double title_top = layout || exit ? 24 : paused ? 80 : 82;
  auto title = MakeControlledText(req.title, 18, kWeightBold, kControlledInk);
  title.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  SetTooltipIfNonEmpty(title, req.title);
  auto message = MakeControlledText(req.message, 13, kWeightNormal,
                                    kControlledMuted, true);
  message.MaxLines(layout || locked || paused ? 2 : 1);
  message.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  SetTooltipIfNonEmpty(message, req.message);
  if (paused) {
    title.TextAlignment(MUX::TextAlignment::Center);
    message.TextAlignment(MUX::TextAlignment::Center);
    message.MaxWidth(300);
  }
  PlaceSessionCardElement(body, title, title_top);
  PlaceSessionCardElement(body, message, title_top + (paused ? 34 : 28));

  if (locked) {
    MUXC::PasswordBox password;
    StyleStatusPassword(password);
    password.PasswordRevealMode(MUXC::PasswordRevealMode::Hidden);
    password.PlaceholderText(Utf8ToWide(req.input_placeholder));
    MUX::Automation::AutomationProperties::SetName(password, password.PlaceholderText());
    active.input_pb = password;
    PlaceSessionCardElement(body, password, 164);
    auto privacy = MakeControlledText(req.session_card_details.GetString("privacy"),
                                      12, kWeightNormal, kControlledMuted, true);
    PlaceSessionCardElement(body, privacy, 249);
    if (const auto error = req.session_card_details.GetString("error"); !error.empty()) {
      auto hint = MakeControlledText(error, 12, kWeightNormal, kStatusRed, true);
      PlaceSessionCardElement(body, hint, 219);
    }
  } else if (layout) {
    PlaceSessionCardElement(body, BuildSessionKeyboardChoices(
        req.session_card_details, &active.iso_choice), 106);
  }

  const double actions_top = card.Height() - 58;
  auto actions = MakeStatusActions();
  if (paused) actions.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  if (exit) {
    MUXC::CheckBox check;
    check.MinWidth(0);
    check.MinHeight(34);
    check.Padding({});
    check.Content(MakeControlledText(req.checkbox_label, 13, kWeightNormal,
                                     kControlledMuted));
    check.IsChecked(req.checkbox_checked);
    check.HorizontalAlignment(MUX::HorizontalAlignment::Left);
    active.check_box = check;
    PlaceSessionCardElement(body, check, actions_top);
  }
  for (int i = static_cast<int>(req.buttons.size()) - 1; i >= 0; --i) {
    const auto style = i != 0 ? ControlledButtonKind::Neutral
                            : exit ? ControlledButtonKind::Danger
                                   : ControlledButtonKind::Accent;
    auto button = MakeControlledButton(req.buttons[i], style);
    if (i == (exit || disconnected ? 1 : 0)) active.primary_btn = button;
    if (locked && i == 0) {
      button.IsEnabled(false);
      active.input_pb.PasswordChanged([button](auto const& sender, auto const&) {
        const bool enabled = !sender.template as<MUXC::PasswordBox>().Password().empty();
        if (button.IsEnabled() == enabled) return;
        button.IsEnabled(enabled);
        if (enabled) StyleControlledButton(button, ControlledButtonKind::Accent);
      });
    }
    button.Click([gen, i](auto const&, auto const&) { TriggerAlertButton(gen, i); });
    actions.Children().Append(button);
  }
  PlaceSessionCardElement(body, actions, actions_top);
  body.TabFocusNavigation(MUXI::KeyboardNavigationMode::Cycle);
  body.PreviewKeyDown([gen, kind](auto const&, const MUXI::KeyRoutedEventArgs& args) {
    if (args.Key() == WSys::VirtualKey::Escape) {
      args.Handled(true);
      if (kind == SessionCard::Keyboard) {
        TriggerAlertButton(gen, -1);
      } else if (kind != SessionCard::Paused) {
        TriggerAlertButton(gen, 1);
      }
    } else if (kind == SessionCard::LockScreen && args.Key() == WSys::VirtualKey::Enter) {
      auto* lane = FindLaneByAlertGen(gen);
      if (lane && lane->current->input_pb.FocusState() != MUX::FocusState::Unfocused) {
        args.Handled(true);
        TriggerAlertButton(gen, 0);
      }
    }
  });
  return card;
}

bool PresentSessionCard(HWND owner, std::unique_ptr<ActiveAlert> active) {
  if (!IsRemoteSessionSelected(owner, active->req.session_id)) return false;
  const auto gen = active->generation;
  try {
    auto card = BuildSessionCard(*active);
    MUXC::Viewbox fit;
    fit.StretchDirection(MUXC::StretchDirection::DownOnly);
    fit.Margin({12, 12, 12, 12});
    fit.Child(card);

    active->window_modal.Open(owner);
    auto root = active->window_modal.source.Content().as<MUXC::Grid>();
    root.RequestedTheme(MUX::ElementTheme::Light);
    root.Background(Brush(SessionCardScrim(active->req.session_card)));
    root.Children().Append(fit);
    GetOrCreateAlertLane(owner).current = std::move(active);
    OnRemoteChromeModalChanged(owner, /*modal_open=*/true);
    if (auto* lane = FindLaneByAlertGen(gen);
        lane && IsHwndOrChildLocal(owner, GetForegroundWindow())) {
      lane->current->window_modal.source.NavigateFocus(MUXH::XamlSourceFocusNavigationRequest(
          MUXH::XamlSourceFocusNavigationReason::First));
      if (auto* focused = FindLaneByAlertGen(gen)) {
        FocusAlertInitialControl(*focused->current);
      }
    }
    return true;
  } catch (const winrt::hresult_error& e) {
    LogHresult("Present session card failed", e.code());
  }
  if (auto* lane = FindLaneByAlertGen(gen)) {
    auto failed = std::move(lane->current);
    CloseActiveAlertVisual(*failed);
    OnRemoteChromeModalChanged(owner, /*modal_open=*/false);
  }
  return false;
}

bool PresentAlert(HWND owner_hwnd, AlertRequest req) {
  auto active = std::make_unique<ActiveAlert>();
  active->req = std::move(req);
  active->owner_hwnd = owner_hwnd;
  active->generation = ++g_next_alert_gen;

  bool is_main = (owner_hwnd != nullptr && owner_hwnd == GetHostHwnd());
  if (active->req.IsRemoteConnecting()) {
    return !is_main && PresentRemoteConnecting(owner_hwnd, std::move(active));
  }
  if (active->req.session_card != SessionCard::None) {
    return !is_main && PresentSessionCard(owner_hwnd, std::move(active));
  }
  const bool remote_password = !is_main && active->req.IsRemotePassword();
  const bool lan_verification = !is_main && active->req.IsLanVerification();
  const bool device_restart = is_main && active->req.style == "device-restart" &&
      active->req.buttons.size() == 2 && active->req.cancel_index == 1 &&
      active->req.destructive_index == 0 && !active->req.has_countdown &&
      !active->req.has_input && !active->req.has_checkbox;
  if (!is_main && !remote_password && !lan_verification) {
    return PresentOwnedAlertWindow(owner_hwnd, std::move(active));
  }

  if (is_main && !GetMainPageXamlRoot()) {
    return false;
  }

  // Keep a stacked alert (e.g. Device Info -> Rename) in its owned window.
  if (is_main && g_sheets[static_cast<int>(SheetTarget::Main)].dialog_showing) {
    return PresentOwnedAlertWindow(owner_hwnd, std::move(active));
  }
  if (remote_password) {
    DismissSessionFormSheet(owner_hwnd, /*restore_focus=*/false,
                            /*remote_only=*/false);
    if (!IsWindow(owner_hwnd) || IsWindowModalAlertOpen(owner_hwnd)) {
      return false;
    }
  }

  uint64_t gen = active->generation;
  try {
    auto xaml_root = active->window_modal.Open(owner_hwnd);
    MUXC::ContentDialog dialog;
    dialog.XamlRoot(xaml_root);
    dialog.RequestedTheme(MUX::ElementTheme::Light);
    dialog.Background(Brush(kColorWhite));
    dialog.BorderBrush(Brush(kColorShellBorder));
    dialog.BorderThickness(MUX::Thickness{1, 1, 1, 1});
    dialog.CornerRadius(UniformRadius(7.0));
    dialog.PrimaryButtonText(L"");
    dialog.SecondaryButtonText(L"");
    dialog.CloseButtonText(L"");
    auto res = dialog.Resources();
    const double root_w = xaml_root.Size().Width;
    MUXC::Button restart_cancel{nullptr};
    if (device_restart) {
      const double width =
          root_w > 0 ? std::clamp(root_w - 32.0, 280.0, 400.0) : 400.0;
      StyleControlledDialog(dialog, width);
      const auto& request = active->req;
      auto content = BuildRestartDialog(
          request.title, request.message, request.buttons[1], request.buttons[0], width,
          [gen](int button) {
            auto* lane = FindLaneByAlertGen(gen);
            if (lane && lane->current && !lane->current->programmatic_close) {
              TriggerAlertButton(gen, button);
            }
          });
      restart_cancel = content.cancel;
      dialog.Content(content.body);
    } else if (lan_verification) {
      const double width = root_w > 0 ? std::clamp(root_w - 32, 272.0, 420.0) : 420.0;
      StyleControlledDialog(dialog, width);
      dialog.Content(BuildLanVerificationContent(*active, width, xaml_root.Size().Height));
    } else if (remote_password) {
      const double width =
          root_w > 0.0 ? std::clamp(root_w - 32.0, 300.0, 380.0) : 380.0;
      SessionPalette palette;
      palette.Bind(dialog);
      dialog.Background(palette({kColorWhite, session_night::card}));
      dialog.BorderThickness(MUX::Thickness{0, 0, 0, 0});
      dialog.CornerRadius(UniformRadius(20.0));
      res.Insert(winrt::box_value(L"ContentDialogMinWidth"),
                 winrt::box_value(width));
      res.Insert(winrt::box_value(L"ContentDialogMaxWidth"),
                 winrt::box_value(width));
      res.Insert(winrt::box_value(L"ContentDialogSmokeFill"),
                 palette({{0x59, 0x1C, 0x23, 0x20}, {0x59, 0, 0, 0}}));
      res.Insert(winrt::box_value(L"ContentDialogTopOverlay"),
                 Brush(kColorTransparent));
      res.Insert(winrt::box_value(L"ContentDialogSeparatorThickness"),
                 winrt::box_value(MUX::Thickness{}));
      dialog.Content(BuildRemotePasswordContent(*active, width - 48.0, palette));
    } else {
      res.Insert(winrt::box_value(L"ContentDialogMaxWidth"),
                 winrt::box_value(540.0));
      res.Insert(winrt::box_value(L"ContentDialogMinWidth"),
                 winrt::box_value(300.0));
      double desired_w = (active->req.buttons.size() >= 3) ? 420.0 : 380.0;
      double inner_w =
          std::clamp(desired_w - 48.0, 260.0, std::max(260.0, root_w - 88.0));
      dialog.Content(BuildAlertContent(*active, inner_w));
    }

    active->opened_revoker = dialog.Opened(
        winrt::auto_revoke,
        [gen, restart_cancel](MUXC::ContentDialog const&,
                              MUXC::ContentDialogOpenedEventArgs const&) {
          AlertLane* lane = FindLaneByAlertGen(gen);
          if (!lane || !lane->current) {
            return;
          }
          if (restart_cancel && restart_cancel.Focus(MUX::FocusState::Programmatic)) {
            return;
          }
          FocusAlertInitialControl(*lane->current);
        });

    active->closing_revoker = dialog.Closing(
        winrt::auto_revoke,
        [gen](MUXC::ContentDialog const&,
              MUXC::ContentDialogClosingEventArgs const& args) {
          try {
            AlertLane* lane = FindLaneByAlertGen(gen);
            if (!lane || !lane->current) {
              return;
            }
            auto& cur = *lane->current;
            if (cur.programmatic_close || cur.dismissed) {
              return;
            }
            // User pressed Esc.
            if (cur.req.cancel_index >= 0) {
              cur.chosen_button = cur.req.cancel_index;
              return;
            }
            if (cur.req.buttons.size() == 1) {
              cur.chosen_button = 0;
              return;
            }
            // No cancel button and multiple choices: keep alert open.
            args.Cancel(true);
          } catch (...) {
          }
        });

    active->dialog = dialog;
    auto alive = GetLifetime();
    auto dq = GetDispatcherQueue();
    auto op = dialog.ShowAsync();

    AlertLane& lane = GetOrCreateAlertLane(owner_hwnd);
    lane.current = std::move(active);
    if (is_main) {
      NotifyMainModalStateChanged();
    } else {
      OnRemoteChromeModalChanged(owner_hwnd, /*modal_open=*/true);
    }
    StartAlertCountdown(*lane.current);

    op.Completed([gen, owner_hwnd, is_main, alive, dq](
                     winrt::Windows::Foundation::IAsyncOperation<
                         MUXC::ContentDialogResult> const&,
                     winrt::Windows::Foundation::AsyncStatus status) {
      if (!alive || !alive->load() || !dq) {
        return;
      }
      dq.TryEnqueue([gen, owner_hwnd, is_main, alive, status]() {
        if (!alive->load()) {
          return;
        }
        AlertLane* lane = FindLaneByAlertGen(gen);
        if (!lane || !lane->current) {
          return;
        }
        auto finished = std::move(lane->current);
        bool ok = (status == winrt::Windows::Foundation::AsyncStatus::Completed) ||
                  finished->dismissed || finished->chosen_button >= 0;
        FinishActiveAlert(finished.get(), ok);
        finished->closing_revoker.revoke();
        finished->opened_revoker.revoke();
        finished->dialog = nullptr;
        finished.reset();
        if (is_main) NotifyMainModalStateChanged();
        PresentNextWaitingAlert(owner_hwnd);
        if (!is_main && !IsWindowModalAlertOpen(owner_hwnd) &&
            !IsWindowSessionSheetOpen(owner_hwnd)) {
          OnRemoteChromeModalChanged(owner_hwnd, /*modal_open=*/false);
        }
        PruneEmptyLane(owner_hwnd);
      });
    });
    return true;
  } catch (const winrt::hresult_error& e) {
    LogHresult("PresentAlert failed", e.code());
  } catch (...) {
    LogDebug("PresentAlert failed with unknown exception.");
  }
  return false;
}

void PresentNextWaitingAlert(HWND owner_hwnd) {
  while (auto* lane = FindAlertLane(owner_hwnd)) {
    if (lane->current || lane->waiting.empty()) {
      break;
    }
    AlertRequest next = std::move(lane->waiting.front());
    lane->waiting.pop_front();
    if (lane->closing) {
      EmitAlertResult(owner_hwnd, next.request_id, true, -1);
      continue;
    }
    int64_t req_id = next.request_id;
    if (PresentAlert(owner_hwnd, std::move(next))) {
      return;
    }
    // Presentation failed (e.g. XamlRoot or owner went away): let Dart fall back.
    EmitAlertResult(owner_hwnd, req_id, false);
  }
  PruneEmptyLane(owner_hwnd);
}

// ---------------------------------------------------------------------------
// 3. Popup Menu (MenuFlyout with async menuResult; transient owned host window
//    for session windows that do not host a permanent XAML Island)
// ---------------------------------------------------------------------------

struct ActiveMenu {
  HWND owner_hwnd = nullptr;
  int64_t request_id = 0;
  bool replied = false;
  bool using_host_window = false;
  bool shown = false;
  uint64_t generation = 0;

  HWND host_hwnd = nullptr;
  MUXH::DesktopWindowXamlSource host_source{nullptr};
  MUX::FrameworkElement::Loaded_revoker host_loaded_revoker;

  MUXC::MenuFlyout flyout{nullptr};
  MUXC::MenuFlyout::Closed_revoker closed_revoker;
  MUD::DispatcherQueueTimer grace_timer{nullptr};
  MUD::DispatcherQueueTimer::Tick_revoker grace_revoker;
};

std::shared_ptr<ActiveMenu> g_active_menu;
bool g_menu_host_class_registered = false;
uint64_t g_menu_gen = 0;

void DestroyMenuHostVisual(const std::shared_ptr<ActiveMenu>& menu) {
  if (!menu) {
    return;
  }
  menu->host_loaded_revoker.revoke();
  if (menu->host_source) {
    try {
      menu->host_source.Content(nullptr);
      menu->host_source.Close();
    } catch (...) {
    }
    menu->host_source = nullptr;
  }
  HWND hwnd = menu->host_hwnd;
  menu->host_hwnd = nullptr;
  if (hwnd && GetWindowLongPtrW(hwnd, GWLP_USERDATA) ==
                  reinterpret_cast<LONG_PTR>(menu.get())) {
    DestroyWindow(hwnd);
  }
}

void ResolveActiveMenu(const std::shared_ptr<ActiveMenu>& menu,
                       bool ok,
                       const int64_t* chosen_id,
                       bool immediate_destroy = false) {
  if (!menu || menu->replied) {
    return;
  }
  menu->replied = true;
  menu->grace_revoker.revoke();
  if (menu->grace_timer) {
    try {
      menu->grace_timer.Stop();
    } catch (...) {
    }
    menu->grace_timer = nullptr;
  }
  menu->closed_revoker.revoke();
  menu->host_loaded_revoker.revoke();
  EmitMenuResult(menu->owner_hwnd, menu->request_id, ok, chosen_id);
  if (g_active_menu == menu) {
    g_active_menu.reset();
  }
  if (menu->using_host_window) {
    if (menu->owner_hwnd && IsWindow(menu->owner_hwnd) &&
        IsWindowVisible(menu->owner_hwnd) && !IsIconic(menu->owner_hwnd) &&
        GetForegroundWindow() == menu->host_hwnd) {
      SetForegroundWindow(menu->owner_hwnd);
    }
    if (menu->host_hwnd && IsWindow(menu->host_hwnd)) {
      ShowWindow(menu->host_hwnd, SW_HIDE);
    }
    if (immediate_destroy) {
      DestroyMenuHostVisual(menu);
    } else {
      auto alive = GetLifetime();
      auto dq = GetDispatcherQueue();
      if (!alive || !alive->load() || !dq || !dq.TryEnqueue([menu, alive]() {
            if (alive->load()) {
              DestroyMenuHostVisual(menu);
            }
          })) {
        DestroyMenuHostVisual(menu);
      }
    }
  }
}

LRESULT CALLBACK MenuHostWndProc(HWND hwnd,
                                 UINT msg,
                                 WPARAM wparam,
                                 LPARAM lparam) {
  switch (msg) {
    case WM_NCCREATE: {
      auto* cs = reinterpret_cast<CREATESTRUCTW*>(lparam);
      SetWindowLongPtrW(hwnd, GWLP_USERDATA,
                        reinterpret_cast<LONG_PTR>(cs->lpCreateParams));
      return TRUE;
    }
    case WM_ERASEBKGND:
      return 1;
    case WM_NCDESTROY:
      if (g_active_menu && g_active_menu->host_hwnd == hwnd) {
        g_active_menu->host_hwnd = nullptr;
      }
      SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
      break;
    default:
      break;
  }
  return DefWindowProcW(hwnd, msg, wparam, lparam);
}

bool EnsureMenuHostWindowClass() {
  if (g_menu_host_class_registered) {
    return true;
  }
  HMODULE mod = GetDllModule();
  if (!mod) {
    return false;
  }
  WNDCLASSEXW wc{};
  wc.cbSize = sizeof(wc);
  wc.lpfnWndProc = MenuHostWndProc;
  wc.hInstance = mod;
  wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
  wc.hbrBackground = nullptr;
  wc.lpszClassName = kMenuHostWindowClass;
  if (!RegisterClassExW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
    return false;
  }
  g_menu_host_class_registered = true;
  return true;
}

bool ShowSessionPopUpMenu(HWND owner_hwnd,
                          int64_t request_id,
                          const MdJsonValue& items,
                          double screen_x,
                          double screen_y,
                          bool align_right) {
  if (!owner_hwnd || !IsWindow(owner_hwnd) || !EnsureMenuHostWindowClass()) {
    return false;
  }

  POINT anchor_pt{static_cast<LONG>(std::lround(screen_x)),
                  static_cast<LONG>(std::lround(screen_y))};
  RECT mon = GetMonitorBoundsForWindow(owner_hwnd, /*full_monitor=*/true);
  if (HMONITOR pt_mon = MonitorFromPoint(anchor_pt, MONITOR_DEFAULTTONEAREST)) {
    MONITORINFO mi{};
    mi.cbSize = sizeof(mi);
    if (GetMonitorInfoW(pt_mon, &mi)) {
      mon = mi.rcMonitor;
    }
  }
  int host_x = std::clamp(static_cast<int>(anchor_pt.x),
                          static_cast<int>(mon.left),
                          std::max(static_cast<int>(mon.left),
                                   static_cast<int>(mon.right) - 1));
  int host_y = std::clamp(static_cast<int>(anchor_pt.y),
                          static_cast<int>(mon.top),
                          std::max(static_cast<int>(mon.top),
                                   static_cast<int>(mon.bottom) - 1));

  auto session = std::make_shared<ActiveMenu>();
  session->owner_hwnd = owner_hwnd;
  session->request_id = request_id;
  session->using_host_window = true;
  session->generation = ++g_menu_gen;

  HWND host_hwnd = CreateWindowExW(
      WS_EX_TOOLWINDOW, kMenuHostWindowClass, L"", WS_POPUP | WS_CLIPCHILDREN,
      host_x, host_y, 1, 1, owner_hwnd, nullptr, GetDllModule(), session.get());
  if (!host_hwnd) {
    return false;
  }
  session->host_hwnd = host_hwnd;

  try {
    winrt::Microsoft::UI::WindowId win_id =
        winrt::Microsoft::UI::GetWindowIdFromWindow(host_hwnd);
    MUXH::DesktopWindowXamlSource source;
    source.Initialize(win_id);

    MUXC::Grid anchor_grid;
    anchor_grid.RequestedTheme(MUX::ElementTheme::Light);
    anchor_grid.Width(1.0);
    anchor_grid.Height(1.0);
    anchor_grid.Background(Brush(kColorTransparent));

    source.Content(anchor_grid);
    auto bridge = source.SiteBridge();
    if (!bridge) {
      source.Close();
      DestroyWindow(host_hwnd);
      return false;
    }
    bridge.MoveAndResize(winrt::Windows::Graphics::RectInt32{0, 0, 1, 1});
    bridge.Show();

    MUXC::MenuFlyout flyout;
    auto placement = align_right
                         ? MUXCP::FlyoutPlacementMode::BottomEdgeAlignedRight
                         : MUXCP::FlyoutPlacementMode::BottomEdgeAlignedLeft;
    flyout.Placement(placement);
    flyout.ShouldConstrainToRootBounds(false);

    std::weak_ptr<ActiveMenu> weak_session = session;
    PopulateMenuItems(flyout.Items(), items,
                      [weak_session](int64_t chosen_id) {
                        if (auto s = weak_session.lock()) {
                          ResolveActiveMenu(s, /*ok=*/true, &chosen_id);
                        }
                      });

    auto alive = GetLifetime();
    auto dq = GetDispatcherQueue();
    session->closed_revoker = flyout.Closed(
        winrt::auto_revoke,
        [weak_session, alive, dq](
            winrt::Windows::Foundation::IInspectable const&,
            winrt::Windows::Foundation::IInspectable const&) {
          auto s = weak_session.lock();
          if (!s || s->replied) {
            return;
          }
          if (!alive || !alive->load() || !dq) {
            ResolveActiveMenu(s, /*ok=*/true, nullptr);
            return;
          }
          try {
            auto timer = dq.CreateTimer();
            timer.Interval(std::chrono::milliseconds(40));
            timer.IsRepeating(false);
            s->grace_revoker = timer.Tick(
                winrt::auto_revoke,
                [weak_session, alive](
                    MUD::DispatcherQueueTimer const&,
                    winrt::Windows::Foundation::IInspectable const&) {
                  if (!alive->load()) return;
                  if (auto locked = weak_session.lock()) {
                    ResolveActiveMenu(locked, /*ok=*/true, nullptr);
                  }
                });
            s->grace_timer = timer;
            timer.Start();
          } catch (...) {
            ResolveActiveMenu(s, /*ok=*/true, nullptr);
          }
        });

    session->host_source = std::move(source);
    session->flyout = flyout;
    g_active_menu = session;

    ShowWindow(host_hwnd, SW_SHOW);
    SetForegroundWindow(host_hwnd);

    auto present_flyout = [weak_session, anchor_grid, placement]() {
      auto s = weak_session.lock();
      if (!s || s->replied || s->shown || g_active_menu != s) {
        return;
      }
      s->shown = true;
      s->host_loaded_revoker.revoke();
      s->grace_revoker.revoke();
      if (s->grace_timer) {
        try {
          s->grace_timer.Stop();
        } catch (...) {
        }
        s->grace_timer = nullptr;
      }
      try {
        MUXCP::FlyoutShowOptions opts;
        opts.Placement(placement);
        opts.Position(winrt::Windows::Foundation::Point{0.0f, 0.0f});
        s->flyout.ShowAt(anchor_grid, opts);
      } catch (const winrt::hresult_error& e) {
        LogHresult("ShowSessionPopUpMenu ShowAt failed", e.code());
        ResolveActiveMenu(s, /*ok=*/false, nullptr);
      } catch (...) {
        ResolveActiveMenu(s, /*ok=*/false, nullptr);
      }
    };

    if (anchor_grid.IsLoaded()) {
      present_flyout();
      return !session->replied || g_active_menu == session;
    }

    session->host_loaded_revoker = anchor_grid.Loaded(
        winrt::auto_revoke,
        [present_flyout](winrt::Windows::Foundation::IInspectable const&,
                         MUX::RoutedEventArgs const&) { present_flyout(); });
    if (dq && alive) {
      try {
        auto fallback_timer = dq.CreateTimer();
        fallback_timer.Interval(std::chrono::milliseconds(60));
        fallback_timer.IsRepeating(false);
        session->grace_revoker = fallback_timer.Tick(
            winrt::auto_revoke,
            [present_flyout, alive](
                MUD::DispatcherQueueTimer const&,
                winrt::Windows::Foundation::IInspectable const&) {
              if (!alive->load()) {
                return;
              }
              present_flyout();
            });
        session->grace_timer = fallback_timer;
        fallback_timer.Start();
      } catch (...) {
        if (!dq.TryEnqueue([alive, present_flyout]() {
              if (alive->load()) {
                present_flyout();
              }
            })) {
          ResolveActiveMenu(session, /*ok=*/false, nullptr,
                            /*immediate_destroy=*/true);
          return false;
        }
      }
    }
    return true;
  } catch (const winrt::hresult_error& e) {
    LogHresult("ShowSessionPopUpMenu failed", e.code());
  } catch (...) {
    LogDebug("ShowSessionPopUpMenu failed with unknown exception.");
  }

  if (g_active_menu == session) {
    g_active_menu.reset();
  }
  DestroyMenuHostVisual(session);
  return false;
}

// ---------------------------------------------------------------------------
// 4. Toast HUD (Main/Settings WinUI Popup + Session click-through layered HUD)
// ---------------------------------------------------------------------------

struct ToastState {
  bool on_settings = false;
  uint64_t generation = 0;
  MUXCP::Popup popup{nullptr};
  MUD::DispatcherQueueTimer timer{nullptr};
  MUD::DispatcherQueueTimer::Tick_revoker timer_revoker;
};

ToastState g_toast;

struct SessionToast {
  HWND owner_hwnd = nullptr;
  HWND hwnd = nullptr;
  HFONT font = nullptr;
  std::wstring text;
  int pad_x = 16;
  int pad_y = 10;
  int radius = 6;
  uint64_t generation = 0;
  MUD::DispatcherQueueTimer timer{nullptr};
  MUD::DispatcherQueueTimer::Tick_revoker timer_revoker;
};

std::unordered_map<HWND, std::unique_ptr<SessionToast>> g_session_toasts;
bool g_toast_class_registered = false;
uint64_t g_next_session_toast_gen = 0;

void DestroySessionToastEntry(SessionToast* toast) {
  if (!toast) {
    return;
  }
  toast->timer_revoker.revoke();
  if (toast->timer) {
    try {
      toast->timer.Stop();
    } catch (...) {
    }
    toast->timer = nullptr;
  }
  HWND hwnd = toast->hwnd;
  toast->hwnd = nullptr;
  if (hwnd && IsWindow(hwnd)) {
    SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
    DestroyWindow(hwnd);
  }
  if (toast->font) {
    DeleteObject(toast->font);
    toast->font = nullptr;
  }
}

void HideSessionToast(HWND owner_hwnd) {
  auto it = g_session_toasts.find(owner_hwnd);
  if (it == g_session_toasts.end()) {
    return;
  }
  auto toast = std::move(it->second);
  g_session_toasts.erase(it);
  DestroySessionToastEntry(toast.get());
}

void HideAllSessionToasts() {
  auto all = std::move(g_session_toasts);
  g_session_toasts.clear();
  for (auto& kv : all) {
    DestroySessionToastEntry(kv.second.get());
  }
}

LRESULT CALLBACK SessionToastWndProc(HWND hwnd,
                                     UINT msg,
                                     WPARAM wparam,
                                     LPARAM lparam) {
  switch (msg) {
    case WM_NCCREATE: {
      auto* cs = reinterpret_cast<CREATESTRUCTW*>(lparam);
      SetWindowLongPtrW(hwnd, GWLP_USERDATA,
                        reinterpret_cast<LONG_PTR>(cs->lpCreateParams));
      return TRUE;
    }
    case WM_NCHITTEST:
      return HTTRANSPARENT;
    case WM_MOUSEACTIVATE:
      return MA_NOACTIVATE;
    case WM_ERASEBKGND:
      return 1;
    case WM_PAINT: {
      PAINTSTRUCT ps{};
      HDC hdc = BeginPaint(hwnd, &ps);
      auto* toast = reinterpret_cast<SessionToast*>(
          GetWindowLongPtrW(hwnd, GWLP_USERDATA));
      if (hdc && toast) {
        RECT rc{};
        GetClientRect(hwnd, &rc);
        HBRUSH bg_brush = CreateSolidBrush(RGB(0x22, 0x25, 0x2A));
        HPEN border_pen = CreatePen(PS_SOLID, 1, RGB(0x3B, 0x3E, 0x44));
        HGDIOBJ old_brush = SelectObject(hdc, bg_brush);
        HGDIOBJ old_pen = SelectObject(hdc, border_pen);
        FillRect(hdc, &rc, bg_brush);
        RoundRect(hdc, rc.left, rc.top, rc.right, rc.bottom,
                  toast->radius * 2, toast->radius * 2);
        SelectObject(hdc, old_pen);
        SelectObject(hdc, old_brush);
        DeleteObject(border_pen);
        DeleteObject(bg_brush);

        RECT text_rc = rc;
        InflateRect(&text_rc, -toast->pad_x, -toast->pad_y);
        SetBkMode(hdc, TRANSPARENT);
        SetTextColor(hdc, RGB(0xFF, 0xFF, 0xFF));
        HGDIOBJ old_font =
            toast->font ? SelectObject(hdc, toast->font) : nullptr;
        RECT measure_rc = text_rc;
        int measured_h = DrawTextW(
            hdc, toast->text.c_str(), static_cast<int>(toast->text.size()),
            &measure_rc, DT_CALCRECT | DT_WORDBREAK | DT_CENTER | DT_NOPREFIX);
        int avail_h = static_cast<int>(text_rc.bottom - text_rc.top);
        if (measured_h > 0 && measured_h < avail_h) {
          text_rc.top += (avail_h - measured_h) / 2;
        }
        DrawTextW(hdc, toast->text.c_str(),
                  static_cast<int>(toast->text.size()), &text_rc,
                  DT_WORDBREAK | DT_CENTER | DT_NOPREFIX);
        if (old_font) {
          SelectObject(hdc, old_font);
        }
      }
      EndPaint(hwnd, &ps);
      return 0;
    }
    case WM_DESTROY: {
      auto* toast = reinterpret_cast<SessionToast*>(
          GetWindowLongPtrW(hwnd, GWLP_USERDATA));
      if (toast && toast->hwnd == hwnd) {
        toast->hwnd = nullptr;
      }
      SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
      return 0;
    }
    default:
      break;
  }
  return DefWindowProcW(hwnd, msg, wparam, lparam);
}

bool EnsureToastWindowClass() {
  if (g_toast_class_registered) {
    return true;
  }
  HMODULE mod = GetDllModule();
  if (!mod) {
    return false;
  }
  WNDCLASSEXW wc{};
  wc.cbSize = sizeof(wc);
  wc.style = CS_HREDRAW | CS_VREDRAW;
  wc.lpfnWndProc = SessionToastWndProc;
  wc.hInstance = mod;
  wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
  wc.hbrBackground = nullptr;
  wc.lpszClassName = kToastWindowClass;
  if (!RegisterClassExW(&wc) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
    return false;
  }
  g_toast_class_registered = true;
  return true;
}

bool ShowSessionToast(HWND owner_hwnd, std::string_view text, double seconds) {
  if (!owner_hwnd || !IsWindow(owner_hwnd) || !IsWindowVisible(owner_hwnd) ||
      IsIconic(owner_hwnd)) {
    return false;
  }
  if (!EnsureToastWindowClass()) {
    return false;
  }
  auto alive = GetLifetime();
  auto dq = GetDispatcherQueue();
  if (!alive || !dq) {
    return false;
  }

  RECT owner_rc{};
  if (!GetWindowRect(owner_hwnd, &owner_rc) || owner_rc.right <= owner_rc.left ||
      owner_rc.bottom <= owner_rc.top) {
    return false;
  }

  HideSessionToast(owner_hwnd);

  UINT dpi = QueryDpi(owner_hwnd);
  int pad_x = MulDiv(16, static_cast<int>(dpi), 96);
  int pad_y = MulDiv(10, static_cast<int>(dpi), 96);
  int radius = MulDiv(6, static_cast<int>(dpi), 96);
  int font_h = -MulDiv(13, static_cast<int>(dpi), 96);

  HFONT font = CreateFontW(font_h, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
                           DEFAULT_CHARSET, OUT_DEFAULT_PRECIS,
                           CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY,
                           DEFAULT_PITCH | FF_SWISS, GdiUiFontName());
  if (!font) {
    return false;
  }

  std::wstring wide_text = Utf8ToWide(text);
  int owner_w = static_cast<int>(owner_rc.right - owner_rc.left);
  int owner_h = static_cast<int>(owner_rc.bottom - owner_rc.top);
  int max_box_w = std::min(
      MulDiv(360, static_cast<int>(dpi), 96),
      std::max(MulDiv(120, static_cast<int>(dpi), 96),
               owner_w - MulDiv(32, static_cast<int>(dpi), 96)));
  int max_text_w = std::max(40, max_box_w - pad_x * 2);

  RECT calc_rc{0, 0, max_text_w, 0};
  HDC screen_dc = GetDC(nullptr);
  if (screen_dc) {
    HGDIOBJ old_font = SelectObject(screen_dc, font);
    DrawTextW(screen_dc, wide_text.c_str(),
              static_cast<int>(wide_text.size()), &calc_rc,
              DT_CALCRECT | DT_WORDBREAK | DT_CENTER | DT_NOPREFIX);
    SelectObject(screen_dc, old_font);
    ReleaseDC(nullptr, screen_dc);
  } else {
    calc_rc.right = max_text_w;
    calc_rc.bottom = MulDiv(20, static_cast<int>(dpi), 96);
  }

  int min_w = MulDiv(64, static_cast<int>(dpi), 96);
  int min_h = MulDiv(36, static_cast<int>(dpi), 96);
  int max_h = MulDiv(220, static_cast<int>(dpi), 96);
  int win_w = std::clamp(static_cast<int>(calc_rc.right - calc_rc.left) + pad_x * 2,
                         min_w, max_box_w);
  int win_h = std::clamp(static_cast<int>(calc_rc.bottom - calc_rc.top) + pad_y * 2,
                         min_h, max_h);

  RECT mon = GetMonitorBoundsForWindow(owner_hwnd, /*full_monitor=*/true);
  int x = owner_rc.left + (owner_w - win_w) / 2;
  int y = owner_rc.top + static_cast<int>(owner_h * 0.88) - win_h / 2;
  int min_x = static_cast<int>(mon.left) + MulDiv(12, static_cast<int>(dpi), 96);
  int min_y = static_cast<int>(mon.top) + MulDiv(12, static_cast<int>(dpi), 96);
  int max_x = std::max(min_x, static_cast<int>(mon.right) - win_w -
                                  MulDiv(12, static_cast<int>(dpi), 96));
  int max_y = std::max(min_y, static_cast<int>(mon.bottom) - win_h -
                                  MulDiv(16, static_cast<int>(dpi), 96));
  x = std::clamp(x, min_x, max_x);
  y = std::clamp(y, min_y, max_y);

  auto toast = std::make_unique<SessionToast>();
  toast->owner_hwnd = owner_hwnd;
  toast->font = font;
  toast->text = std::move(wide_text);
  toast->pad_x = pad_x;
  toast->pad_y = pad_y;
  toast->radius = radius;
  toast->generation = ++g_next_session_toast_gen;

  DWORD ex_style = WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_NOACTIVATE |
                   WS_EX_TOOLWINDOW;
  HWND hwnd = CreateWindowExW(ex_style, kToastWindowClass, L"", WS_POPUP, x, y,
                              win_w, win_h, owner_hwnd, nullptr, GetDllModule(),
                              toast.get());
  if (!hwnd) {
    DestroySessionToastEntry(toast.get());
    return false;
  }
  toast->hwnd = hwnd;

  SetLayeredWindowAttributes(hwnd, 0, 230, LWA_ALPHA);
  HRGN rgn = CreateRoundRectRgn(0, 0, win_w + 1, win_h + 1, radius * 2,
                                radius * 2);
  if (rgn && !SetWindowRgn(hwnd, rgn, TRUE)) {
    DeleteObject(rgn);
  }
  ShowWindow(hwnd, SW_SHOWNOACTIVATE);
  UpdateWindow(hwnd);

  uint64_t gen = toast->generation;
  try {
    auto timer = dq.CreateTimer();
    timer.Interval(std::chrono::milliseconds(
        static_cast<int64_t>(seconds * 1000.0)));
    timer.IsRepeating(false);
    toast->timer_revoker = timer.Tick(
        winrt::auto_revoke,
        [owner_hwnd, gen, alive](MUD::DispatcherQueueTimer const&,
                                 winrt::Windows::Foundation::IInspectable const&) {
          if (!alive->load()) {
            return;
          }
          auto it = g_session_toasts.find(owner_hwnd);
          if (it != g_session_toasts.end() && it->second &&
              it->second->generation == gen) {
            HideSessionToast(owner_hwnd);
          }
        });
    toast->timer = timer;
    timer.Start();
  } catch (...) {
    DestroySessionToastEntry(toast.get());
    return false;
  }

  g_session_toasts[owner_hwnd] = std::move(toast);
  return true;
}

void HideActiveToast() {
  g_toast.generation++;
  g_toast.timer_revoker.revoke();
  if (g_toast.timer) {
    try {
      g_toast.timer.Stop();
    } catch (...) {
    }
    g_toast.timer = nullptr;
  }
  if (g_toast.popup) {
    try {
      g_toast.popup.IsOpen(false);
      g_toast.popup.Child(nullptr);
    } catch (...) {
    }
    g_toast.popup = nullptr;
  }
  g_toast.on_settings = false;
}

}  // namespace

// ---------------------------------------------------------------------------
// Public internal API called from md_winui.cpp / md_settings.cpp
// ---------------------------------------------------------------------------

bool ShowFormSheet(const MdJsonValue& state) {
  if (!state.IsObject()) {
    return false;
  }
  bool for_settings = (state.GetString("parent") == "settings");
  SheetTarget target = for_settings ? SheetTarget::Settings : SheetTarget::Main;
  MUX::XamlRoot xaml_root{nullptr};

  if (for_settings) {
    if (!IsSettingsWindowOpen()) {
      return false;
    }
    HWND sh = GetSettingsHwnd();
    if (!sh || !IsWindowVisible(sh)) {
      return false;
    }
    if (IsIconic(sh)) {
      ShowWindow(sh, SW_RESTORE);
    }
    SetForegroundWindow(sh);
    xaml_root = GetSettingsXamlRoot();
  } else {
    if (IsAlertContentDialogShowingOnMain()) {
      return false;
    }
    xaml_root = GetMainPageXamlRoot();
  }

  if (!xaml_root) {
    return false;
  }

  auto& slot = SlotFor(target);
  if (slot.dialog_showing) {
    if (!state.GetBool("replaceExisting", true) &&
        (!slot.token.empty() || slot.has_pending)) {
      return false;
    }
    // A previous sheet is still showing or finishing Hide() on this window:
    // notify _closed if still active, hide it, and queue the replacement.
    if (!slot.token.empty()) {
      std::string old_token = slot.token;
      slot.token.clear();
      slot.programmatic_close = true;
      slot.notify_on_close = false;
      slot.capture = false;
      EmitSheetEvent(old_token, "_closed");
      if (slot.dialog) {
        try {
          slot.dialog.Hide();
        } catch (...) {
        }
      }
    }
    slot.has_pending = true;
    slot.pending_state = state;
    return true;
  }

  return CreateAndShowSheetDialog(target, xaml_root, state);
}

void UpdateFormSheet(const MdJsonValue& state) {
  if (!state.IsObject()) {
    return;
  }
  std::string token = state.GetString("sheet");
  if (token.empty()) {
    return;
  }
  for (int i = 0; i < 2; ++i) {
    auto target = static_cast<SheetTarget>(i);
    auto& slot = g_sheets[i];
    if (slot.has_pending && slot.pending_state.GetString("sheet") == token) {
      slot.pending_state = state;
      return;
    }
    if (slot.token == token && slot.dialog) {
      MUX::XamlRoot root = (target == SheetTarget::Settings)
                               ? GetSettingsXamlRoot()
                               : GetMainPageXamlRoot();
      if (target == SheetTarget::Main) root = slot.dialog.XamlRoot();
      RebuildSheetContent(slot, target, state, root);
      return;
    }
  }
}

bool CloseFormSheet(const MdJsonValue& args) {
  std::string token = args.IsObject() ? args.GetString("sheet") : std::string{};
  for (int i = 0; i < 2; ++i) {
    auto& slot = g_sheets[i];
    if (slot.has_pending &&
        (token.empty() || slot.pending_state.GetString("sheet") == token)) {
      slot.has_pending = false;
      slot.pending_state.Clear();
    }
    if (!slot.token.empty() && (token.empty() || slot.token == token)) {
      slot.token.clear();
      slot.programmatic_close = true;
      slot.notify_on_close = false;
      slot.capture = false;
      if (slot.dialog) {
        try {
          slot.dialog.Hide();
        } catch (...) {
        }
      }
    }
  }
  // Matches Swift MdFormSheet ("sheetClose" always returns true).
  return true;
}

bool ShowNativeAlert(HWND owner_hwnd, const MdJsonValue& args) {
  if (!owner_hwnd || !IsWindow(owner_hwnd) || !args.IsObject()) {
    return false;
  }
  bool is_main = (owner_hwnd == GetHostHwnd());
  if (is_main && !GetMainPageXamlRoot()) {
    return false;
  }
  AlertLane& lane = GetOrCreateAlertLane(owner_hwnd);
  if (lane.closing) {
    return false;
  }

  AlertRequest req;
  req.owner_hwnd = owner_hwnd;
  req.request_id = args.GetInt("requestId", 0);
  if (req.request_id <= 0) {
    return false;
  }
  req.alert_id = args.GetString("id");
  req.title = args.GetString("title");
  req.message = args.GetString("message");
  req.style = args.GetString("style", "info");
  req.session_card = SessionCardFromStyle(req.style);
  if (const auto* check = args.Find("lanVerification"); check && check->IsObject()) {
    req.lan_verification = *check;
  }

  if (const MdJsonValue* btns = args.Find("buttons");
      btns && btns->IsArray()) {
    for (const auto& b : btns->array_val) {
      if (b.IsString()) {
        req.buttons.push_back(b.string_val);
      }
    }
  }
  if (req.buttons.empty()) {
    req.buttons.push_back("OK");
  }

  if (const MdJsonValue* c = args.Find("cancel"); c && c->IsNumber()) {
    int idx = static_cast<int>(c->AsInt(-1));
    if (idx >= 0 && idx < static_cast<int>(req.buttons.size())) {
      req.cancel_index = idx;
    }
  }
  if (const MdJsonValue* d = args.Find("destructive"); d && d->IsNumber()) {
    int idx = static_cast<int>(d->AsInt(-1));
    if (idx >= 0 && idx < static_cast<int>(req.buttons.size())) {
      req.destructive_index = idx;
    }
  }

  if (const MdJsonValue* cb = args.Find("checkbox"); cb && cb->IsString()) {
    req.has_checkbox = true;
    req.checkbox_label = cb->string_val;
    req.checkbox_checked = args.GetBool("checked", false);
  }

  if (const MdJsonValue* inp = args.Find("input"); inp && inp->IsObject()) {
    req.has_input = true;
    req.input_secure = inp->GetBool("secure", false);
    req.input_placeholder = inp->GetString("placeholder");
    req.input_value = inp->GetString("value");
  }

  if (const MdJsonValue* cd = args.Find("countdown"); cd && cd->IsObject()) {
    int idx = static_cast<int>(cd->GetInt("index", -1));
    int secs = static_cast<int>(cd->GetInt("seconds", 0));
    if (idx >= 0 && idx < static_cast<int>(req.buttons.size()) && secs > 0) {
      req.has_countdown = true;
      req.countdown_index = idx;
      req.countdown_seconds = secs;
      req.countdown_auto = cd->GetBool("auto", false);
      req.countdown_suffix = cd->GetString("suffix", req.countdown_suffix);
    }
  }

  if (req.session_card != SessionCard::None) {
    const auto* details = args.Find("sessionCard");
    if (details && details->IsObject()) req.session_card_details = *details;
    req.session_id = req.session_card_details.GetString("sessionID");
    const auto kind = req.session_card;
    const bool single = kind == SessionCard::Paused || kind == SessionCard::Keyboard;
    if (req.alert_id.empty() || !IsRemoteSessionSelected(owner_hwnd, req.session_id) ||
        req.buttons.size() != (single ? 1u : 2u) ||
        (kind == SessionCard::LockScreen && !(req.has_input && req.input_secure)) ||
        (kind == SessionCard::Exit && !req.has_checkbox) ||
        (kind == SessionCard::Keyboard &&
         (!details || !details->Find("ansi") || !details->Find("iso"))) ||
        // A pause card has no dismiss button and must not hold up an alert lane.
        (kind == SessionCard::Paused && (lane.current || !lane.waiting.empty()))) {
      PruneEmptyLane(owner_hwnd);
      return false;
    }
  }
  if (req.session_card != SessionCard::Paused) {
    if (lane.current && lane.current->req.session_card == SessionCard::Paused) {
      auto paused = std::move(lane.current);
      paused->dismissed = true;
      FinishActiveAlert(paused.get(), /*ok=*/true);
      CloseActiveAlertVisual(*paused, /*restore_foreground=*/false);
    }
  }

  if (!lane.current) {
    bool shown = PresentAlert(owner_hwnd, std::move(req));
    if (!shown) {
      PruneEmptyLane(owner_hwnd);
    }
    return shown;
  }
  lane.waiting.push_back(std::move(req));
  return true;
}

void DismissNativeAlerts(HWND owner_hwnd, const MdJsonValue& args) {
  AlertLane* lane = FindAlertLane(owner_hwnd);
  if (!lane) {
    return;
  }

  bool filter = false;
  std::vector<std::string> ids;
  if (args.IsObject()) {
    if (const MdJsonValue* arr = args.Find("ids"); arr && arr->IsArray()) {
      filter = true;
      for (const auto& v : arr->array_val) {
        if (v.IsString()) {
          ids.push_back(v.string_val);
        }
      }
    }
  }

  auto matches = [&](const std::string& alert_id) -> bool {
    if (!filter) return true;
    for (const auto& id : ids) {
      if (id == alert_id) return true;
    }
    return false;
  };

  // Drop matching queued alerts in this window's lane only.
  for (auto it = lane->waiting.begin(); it != lane->waiting.end();) {
    if (matches(it->alert_id)) {
      EmitAlertResult(owner_hwnd, it->request_id, true, -1);
      it = lane->waiting.erase(it);
    } else {
      ++it;
    }
  }

  // Dismiss current alert if it matches.
  if (lane->current && matches(lane->current->req.alert_id) &&
      !lane->current->dismissed) {
    auto& cur = *lane->current;
    cur.dismissed = true;
    if (cur.using_stacked_window || cur.req.UsesSessionOverlay()) {
      auto finished = std::move(lane->current);
      bool restore = !lane->closing;
      FinishActiveAlert(finished.get(), /*ok=*/true);
      CloseActiveAlertVisual(*finished, /*restore_foreground=*/restore);
      if (owner_hwnd == GetHostHwnd()) {
        NotifyMainModalStateChanged();
      } else if (auto* next = FindAlertLane(owner_hwnd);
                 restore && next && !next->current && next->waiting.empty() &&
                 !IsWindowSessionSheetOpen(owner_hwnd)) {
        OnRemoteChromeModalChanged(owner_hwnd, /*modal_open=*/false);
      }
      if (restore) {
        ScheduleNextAlert(owner_hwnd);
      }
    } else {
      CloseActiveAlertVisual(cur, /*restore_foreground=*/!lane->closing);
    }
  }
  PruneEmptyLane(owner_hwnd);
}

void DismissInactiveSessionCards(HWND owner_hwnd, std::string_view selected) {
  const auto* lane = FindAlertLane(owner_hwnd);
  if (!lane) return;
  MdJsonValue ids;
  ids.type = MdJsonValue::Type::kArray;
  auto collect = [&](const AlertRequest& request) {
    if (request.session_card == SessionCard::None ||
        request.session_id == selected) {
      return;
    }
    MdJsonValue id;
    id.type = MdJsonValue::Type::kString;
    id.string_val = request.alert_id;
    ids.array_val.push_back(std::move(id));
  };
  for (const auto& waiting : lane->waiting) collect(waiting);
  if (lane->current) collect(lane->current->req);
  if (ids.array_val.empty()) return;
  MdJsonValue args;
  args.type = MdJsonValue::Type::kObject;
  args.object_val.emplace("ids", std::move(ids));
  DismissNativeAlerts(owner_hwnd, args);
}

bool ShowNativePopUpMenu(HWND owner_hwnd, const MdJsonValue& args) {
  if (!owner_hwnd || !IsWindow(owner_hwnd) || !args.IsObject()) {
    return false;
  }
  int64_t request_id = args.GetInt("requestId", 0);
  if (request_id <= 0) {
    return false;
  }
  const MdJsonValue* items = args.Find("items");
  const MdJsonValue* anchor = args.Find("anchor");
  if (!items || !items->IsArray() || items->array_val.empty() || !anchor ||
      !anchor->IsArray() || anchor->array_val.size() < 4) {
    return false;
  }

  // Close any previous popup menu cleanly first.
  if (g_active_menu) {
    auto old = g_active_menu;
    try {
      if (old->flyout) old->flyout.Hide();
    } catch (...) {
    }
    ResolveActiveMenu(old, /*ok=*/true, nullptr, /*immediate_destroy=*/true);
  }

  double dpi = args.GetDouble("dpi", static_cast<double>(QueryDpi(owner_hwnd)));
  if (dpi < 96.0) dpi = 96.0;
  double scale = dpi / 96.0;

  double view_origin_x = 0.0;
  double view_origin_y = 0.0;
  if (const MdJsonValue* origin = args.Find("viewOrigin");
      origin && origin->IsArray() && origin->array_val.size() >= 2) {
    view_origin_x = origin->array_val[0].AsDouble(0.0);
    view_origin_y = origin->array_val[1].AsDouble(0.0);
  } else {
    POINT owner_origin{0, 0};
    ClientToScreen(owner_hwnd, &owner_origin);
    view_origin_x = static_cast<double>(owner_origin.x);
    view_origin_y = static_cast<double>(owner_origin.y);
  }

  double left = anchor->array_val[0].AsDouble(0.0);
  double right = anchor->array_val[2].AsDouble(0.0);
  double bottom = anchor->array_val[3].AsDouble(0.0);
  double gap = args.GetDouble("gap", 3.0);
  bool align_right = (args.GetString("align") == "right");

  double screen_x = view_origin_x + (align_right ? right : left) * scale;
  double screen_y = view_origin_y + (bottom + gap) * scale;

  bool is_main = (owner_hwnd == GetHostHwnd());
  if (!is_main) {
    return ShowSessionPopUpMenu(owner_hwnd, request_id, *items, screen_x,
                                screen_y, align_right);
  }

  MUX::FrameworkElement target_el{nullptr};
  HWND target_hwnd = nullptr;
  if (!GetVisibleMenuAnchor(&target_el, &target_hwnd) || !target_el ||
      !target_hwnd) {
    return false;
  }

  POINT target_origin{0, 0};
  ClientToScreen(target_hwnd, &target_origin);
  float rel_x = static_cast<float>((screen_x - target_origin.x) / scale);
  float rel_y = static_cast<float>((screen_y - target_origin.y) / scale);

  auto session = std::make_shared<ActiveMenu>();
  session->owner_hwnd = owner_hwnd;
  session->request_id = request_id;
  session->generation = ++g_menu_gen;

  try {
    MUXC::MenuFlyout flyout;
    auto placement = align_right
                         ? MUXCP::FlyoutPlacementMode::BottomEdgeAlignedRight
                         : MUXCP::FlyoutPlacementMode::BottomEdgeAlignedLeft;
    flyout.Placement(placement);
    flyout.ShouldConstrainToRootBounds(false);

    std::weak_ptr<ActiveMenu> weak_session = session;
    PopulateMenuItems(flyout.Items(), *items,
                      [weak_session](int64_t chosen_id) {
                        if (auto s = weak_session.lock()) {
                          ResolveActiveMenu(s, /*ok=*/true, &chosen_id);
                        }
                      });

    auto alive = GetLifetime();
    auto dq = GetDispatcherQueue();
    session->closed_revoker = flyout.Closed(
        winrt::auto_revoke,
        [weak_session, alive, dq](
            winrt::Windows::Foundation::IInspectable const&,
            winrt::Windows::Foundation::IInspectable const&) {
          auto s = weak_session.lock();
          if (!s || s->replied) {
            return;
          }
          if (!alive || !alive->load() || !dq) {
            ResolveActiveMenu(s, /*ok=*/true, nullptr);
            return;
          }
          // WinUI MenuFlyout::Closed can fire slightly before
          // MenuFlyoutItem::Click; defer null dismissal briefly so Click wins.
          try {
            auto timer = dq.CreateTimer();
            timer.Interval(std::chrono::milliseconds(40));
            timer.IsRepeating(false);
            s->grace_revoker = timer.Tick(
                winrt::auto_revoke,
                [weak_session, alive](
                    MUD::DispatcherQueueTimer const&,
                    winrt::Windows::Foundation::IInspectable const&) {
                  if (!alive->load()) return;
                  if (auto locked = weak_session.lock()) {
                    ResolveActiveMenu(locked, /*ok=*/true, nullptr);
                  }
                });
            s->grace_timer = timer;
            timer.Start();
          } catch (...) {
            ResolveActiveMenu(s, /*ok=*/true, nullptr);
          }
        });

    session->flyout = flyout;
    g_active_menu = session;

    MUXCP::FlyoutShowOptions opts;
    opts.Placement(placement);
    opts.Position(winrt::Windows::Foundation::Point{rel_x, rel_y});
    flyout.ShowAt(target_el, opts);
    return true;
  } catch (const winrt::hresult_error& e) {
    LogHresult("ShowNativePopUpMenu failed", e.code());
  } catch (...) {
    LogDebug("ShowNativePopUpMenu failed with unknown exception.");
  }

  if (g_active_menu == session) {
    g_active_menu.reset();
  }
  return false;
}

bool ShowNativeToast(HWND owner_hwnd, const MdJsonValue& args) {
  if (!owner_hwnd || !IsWindow(owner_hwnd) || !args.IsObject()) {
    return false;
  }
  std::string text = args.GetString("text");
  if (text.empty()) {
    return true;
  }
  double seconds = std::clamp(args.GetDouble("seconds", 3.0), 1.0, 15.0);

  if (owner_hwnd != GetHostHwnd()) {
    return ShowSessionToast(owner_hwnd, text, seconds);
  }

  // Show on Settings window when Settings is the active foreground window,
  // otherwise on the main window native PageHost island.
  MUX::XamlRoot xaml_root{nullptr};
  bool on_settings = false;
  HWND fg = GetForegroundWindow();
  HWND settings_hwnd = GetSettingsHwnd();
  if (IsSettingsWindowOpen() && settings_hwnd && fg == settings_hwnd) {
    xaml_root = GetSettingsXamlRoot();
    on_settings = (xaml_root != nullptr);
  }
  if (!xaml_root) {
    xaml_root = GetMainPageXamlRoot();
    on_settings = false;
  }
  if (!xaml_root && IsSettingsWindowOpen()) {
    xaml_root = GetSettingsXamlRoot();
    on_settings = (xaml_root != nullptr);
  }
  if (!xaml_root) {
    return false;
  }

  auto root_size = xaml_root.Size();
  if (root_size.Width <= 0.0f || root_size.Height <= 0.0f) {
    return false;
  }

  HideActiveToast();

  auto alive = GetLifetime();
  auto dq = GetDispatcherQueue();
  if (!alive || !dq) {
    return false;
  }

  try {
    MUXC::Border pill;
    pill.Background(Brush(kColorToastBg));
    pill.BorderBrush(Brush(kColorToastBorder));
    pill.BorderThickness(MUX::Thickness{1, 1, 1, 1});
    pill.CornerRadius(UniformRadius(6.0));
    pill.Padding(MUX::Thickness{16, 10, 16, 10});
    pill.MaxWidth(std::min(360.0, std::max(120.0, root_size.Width - 32.0)));
    pill.IsHitTestVisible(false);

    auto label = MakeText(text, 13.0, kWeightNormal, kColorWhite, true);
    label.TextAlignment(MUX::TextAlignment::Center);
    label.IsHitTestVisible(false);
    pill.Child(label);

    pill.Measure(winrt::Windows::Foundation::Size{
        static_cast<float>(pill.MaxWidth()), 200.0f});
    auto desired = pill.DesiredSize();
    double w = std::max(64.0, static_cast<double>(desired.Width));
    double h = std::max(36.0, static_cast<double>(desired.Height));
    double left = std::max(16.0, (static_cast<double>(root_size.Width) - w) / 2.0);
    double max_top =
        std::max(16.0, static_cast<double>(root_size.Height) - h - 20.0);
    double top = std::clamp(static_cast<double>(root_size.Height) * 0.88 - h / 2.0,
                            16.0, max_top);

    MUXCP::Popup popup;
    popup.XamlRoot(xaml_root);
    popup.IsLightDismissEnabled(false);
    popup.ShouldConstrainToRootBounds(true);
    popup.IsHitTestVisible(false);
    popup.HorizontalOffset(left);
    popup.VerticalOffset(top);
    popup.Child(pill);
    popup.IsOpen(true);

    uint64_t gen = ++g_toast.generation;
    g_toast.popup = popup;
    g_toast.on_settings = on_settings;

    auto timer = dq.CreateTimer();
    timer.Interval(std::chrono::milliseconds(
        static_cast<int64_t>(seconds * 1000.0)));
    timer.IsRepeating(false);
    g_toast.timer_revoker = timer.Tick(
        winrt::auto_revoke,
        [gen, alive](MUD::DispatcherQueueTimer const&,
                     winrt::Windows::Foundation::IInspectable const&) {
          if (!alive->load() || g_toast.generation != gen) {
            return;
          }
          HideActiveToast();
        });
    g_toast.timer = timer;
    timer.Start();
    return true;
  } catch (const winrt::hresult_error& e) {
    LogHresult("ShowNativeToast failed", e.code());
  } catch (...) {
  }

  HideActiveToast();
  return false;
}

bool IsMainModalDialogOpen() {
  AlertLane* main_lane = FindAlertLane(GetHostHwnd());
  return g_sheets[static_cast<int>(SheetTarget::Main)].dialog_showing ||
         (main_lane && main_lane->current != nullptr);
}

MUXH::DesktopWindowXamlSource GetMainWindowModalSource() {
  if (auto source = SlotFor(SheetTarget::Main).window_modal.source) {
    return source;
  }
  const auto* lane = FindAlertLane(GetHostHwnd());
  return lane && lane->current ? lane->current->window_modal.source : nullptr;
}

bool IsWindowModalAlertOpen(HWND owner_hwnd) {
  AlertLane* lane = FindAlertLane(owner_hwnd);
  return lane && lane->current != nullptr;
}

bool IsAnyDialogWindowOpen() {
  for (const auto& kv : g_alert_lanes) {
    if (!kv.second || !kv.second->current) continue;
    const auto& active = *kv.second->current;
    if ((active.using_stacked_window && active.stacked_hwnd != nullptr) ||
        ((active.req.IsRemotePassword() || active.req.UsesSessionOverlay()) &&
         active.window_modal.source)) {
      return true;
    }
  }
  if (g_active_menu && g_active_menu->using_host_window &&
      g_active_menu->host_hwnd != nullptr) {
    return true;
  }
  return false;
}

void CleanupWindowDialogs(HWND owner_hwnd) {
  if (!owner_hwnd) {
    return;
  }
  HideSessionToast(owner_hwnd);

  if (g_active_menu && g_active_menu->owner_hwnd == owner_hwnd) {
    auto old = g_active_menu;
    try {
      if (old->flyout) old->flyout.Hide();
    } catch (...) {
    }
    ResolveActiveMenu(old, /*ok=*/true, nullptr, /*immediate_destroy=*/true);
  }

  auto it = g_alert_lanes.find(owner_hwnd);
  if (it != g_alert_lanes.end() && it->second) {
    auto lane = std::move(it->second);
    g_alert_lanes.erase(it);
    lane->closing = true;
    while (!lane->waiting.empty()) {
      auto req = std::move(lane->waiting.front());
      lane->waiting.pop_front();
      EmitAlertResult(owner_hwnd, req.request_id, true, -1);
    }
    if (lane->current) {
      auto cur = std::move(lane->current);
      cur->dismissed = true;
      FinishActiveAlert(cur.get(), /*ok=*/true);
      CloseActiveAlertVisual(*cur, /*restore_foreground=*/false);
      cur.reset();
    }
  }
}

void OnSettingsWindowClosing() {
  if (g_toast.on_settings) {
    HideActiveToast();
  }
  auto& slot = SlotFor(SheetTarget::Settings);
  if (slot.has_pending) {
    std::string pending_token = slot.pending_state.GetString("sheet");
    slot.has_pending = false;
    slot.pending_state.Clear();
    if (!pending_token.empty()) {
      EmitSheetEvent(pending_token, "_closed");
    }
  }
  if (!slot.token.empty() || slot.dialog_showing) {
    slot.generation++;
    std::string old_token = slot.token;
    slot.token.clear();
    slot.programmatic_close = true;
    slot.notify_on_close = false;
    slot.dialog_showing = false;
    if (slot.dialog) {
      try {
        slot.dialog.Hide();
      } catch (...) {
      }
    }
    ClearSheetControls(slot);
    if (!old_token.empty()) {
      EmitSheetEvent(old_token, "_closed");
    }
  }
}

void OnMainShellDeactivated(bool layout_failed) {
  const char* close_reason = layout_failed ? "\"shellLayoutFailed\"" : "";
  HWND main_hwnd = GetHostHwnd();
  if (!g_toast.on_settings) {
    HideActiveToast();
  }
  if (g_active_menu && g_active_menu->owner_hwnd == main_hwnd) {
    auto old = g_active_menu;
    try {
      if (old->flyout) old->flyout.Hide();
    } catch (...) {
    }
    ResolveActiveMenu(old, /*ok=*/true, nullptr, /*immediate_destroy=*/true);
  }
  auto& slot = SlotFor(SheetTarget::Main);
  if (slot.has_pending) {
    std::string pending_token = slot.pending_state.GetString("sheet");
    slot.has_pending = false;
    slot.pending_state.Clear();
    if (!pending_token.empty()) {
      EmitSheetEvent(pending_token, "_closed", close_reason);
    }
  }
  if (!slot.token.empty() || slot.dialog_showing) {
    slot.generation++;
    std::string old_token = slot.token;
    slot.token.clear();
    slot.programmatic_close = true;
    slot.notify_on_close = false;
    slot.dialog_showing = false;
    if (slot.dialog) {
      try {
        slot.dialog.Hide();
      } catch (...) {
      }
    }
    ClearSheetControls(slot);
    if (!old_token.empty()) {
      EmitSheetEvent(old_token, "_closed", close_reason);
    }
  }
  if (main_hwnd) {
    DismissNativeAlerts(main_hwnd, MdJsonValue{});
  }
}

void ShutdownDialogs() {
  HideActiveToast();
  HideAllSessionToasts();
  g_captcha_cache.clear();

  if (g_active_menu) {
    auto old = g_active_menu;
    try {
      if (old->flyout) old->flyout.Hide();
    } catch (...) {
    }
    ResolveActiveMenu(old, /*ok=*/true, nullptr, /*immediate_destroy=*/true);
  }

  for (int i = 0; i < 2; ++i) {
    auto& slot = g_sheets[i];
    slot.generation++;
    slot.has_pending = false;
    slot.pending_state.Clear();
    slot.token.clear();
    slot.programmatic_close = true;
    slot.notify_on_close = false;
    slot.dialog_showing = false;
    if (slot.dialog) {
      try {
        slot.dialog.Hide();
      } catch (...) {
      }
    }
    ClearSheetControls(slot);
  }

  auto lanes = std::move(g_alert_lanes);
  g_alert_lanes.clear();
  for (auto& kv : lanes) {
    if (!kv.second) {
      continue;
    }
    auto& lane = *kv.second;
    lane.closing = true;
    while (!lane.waiting.empty()) {
      auto req = std::move(lane.waiting.front());
      lane.waiting.pop_front();
      EmitAlertResult(lane.owner_hwnd, req.request_id, true, -1);
    }
    if (lane.current) {
      auto cur = std::move(lane.current);
      cur->dismissed = true;
      FinishActiveAlert(cur.get(), /*ok=*/true);
      CloseActiveAlertVisual(*cur, /*restore_foreground=*/false);
      cur.reset();
    }
  }
}

}  // namespace md_winui_internal
