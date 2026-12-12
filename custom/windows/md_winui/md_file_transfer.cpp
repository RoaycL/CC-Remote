#include "pch.h"

#include "md_json.h"
#include "md_symbols.h"
#include "md_winui_internal.h"
#include "resource.h"

#include <commctrl.h>
#include <winrt/Windows.ApplicationModel.DataTransfer.h>
#include <winrt/Windows.Storage.h>

#include <ctime>

#pragma comment(lib, "comctl32.lib")

namespace md_winui_internal {

namespace {

namespace MUC = winrt::Microsoft::UI::Content;
namespace MUXA = winrt::Microsoft::UI::Xaml::Automation;
namespace MUXH = winrt::Microsoft::UI::Xaml::Hosting;
namespace MUXM = winrt::Microsoft::UI::Xaml::Markup;
namespace WS = winrt::Windows::System;

// UU Remote Windows 4.50 file-transfer palette (GameViewer.exe QSS & ThemeColor
// table: #TransferListMainWindowClass @0x4094ed0, #contentWidget @0x4094b70 /
// @0x4095d30, QHeaderView @0x40a0fb3, QProgressBar @0x40873b0,
// FileTransferTitleClass @0x4096038).
constexpr WUI::Color kPageBg{255, 0xF2, 0xF4, 0xF8};
constexpr WUI::Color kTitleBgActive{255, 0xE9, 0xEC, 0xF1};
constexpr WUI::Color kTitleBgInactive{255, 0xD7, 0xDC, 0xE0};
constexpr WUI::Color kTitleText{255, 0x04, 0x0B, 0x18};
constexpr WUI::Color kCaptionFg{0xE6, 0x00, 0x00, 0x00};
constexpr WUI::Color kCaptionHoverBg{0x14, 0x00, 0x00, 0x00};
constexpr WUI::Color kCaptionPressedBg{0x24, 0x00, 0x00, 0x00};
constexpr WUI::Color kCaptionPressedFg{0x99, 0x00, 0x00, 0x00};
constexpr WUI::Color kCloseHoverBg{0xCC, 0xE7, 0x10, 0x23};
constexpr WUI::Color kClosePressedBg{255, 0xF2, 0x71, 0x7B};

constexpr WUI::Color kPaneBorderNormal{255, 0xD9, 0xD9, 0xD9};  // rgb(217,217,217)
constexpr WUI::Color kPaneBorderActive{255, 0x3A, 0x7B, 0xFC};  // rgb(58,123,252)
constexpr WUI::Color kTableHeaderBg{255, 0xF9, 0xFB, 0xFD};     // rgb(249,251,253)
constexpr WUI::Color kTableHeaderFg{0x9A, 0x00, 0x00, 0x00};    // rgba(0,0,0,154)
constexpr WUI::Color kPathBorder{255, 0xDC, 0xDF, 0xE6};
constexpr WUI::Color kToolGlyph{0xB3, 0x04, 0x0B, 0x18};        // #040B18 @ 0.7
constexpr WUI::Color kToolDisabledGlyph{0x4D, 0x04, 0x0B, 0x18};
constexpr WUI::Color kToolHoverBg{0x0F, 0x00, 0x00, 0x00};
constexpr WUI::Color kToolPressedBg{0x1A, 0x00, 0x00, 0x00};
constexpr WUI::Color kRowHoverBg{255, 0xF2, 0xF4, 0xF8};
constexpr WUI::Color kRowSelectedBg{255, 0xE8, 0xF0, 0xFE};
constexpr WUI::Color kRowDivider{255, 0xEF, 0xEF, 0xEF};
constexpr WUI::Color kSendDisabledBg{255, 0xD5, 0xD8, 0xDD};
constexpr WUI::Color kProgressTrack{255, 0xE6, 0xE8, 0xEC};
constexpr WUI::Color kStatusDoneFg{255, 0x1C, 0x9B, 0x62};
constexpr WUI::Color kLocalBadgeBg{255, 0xE6, 0xE8, 0xEC};
constexpr WUI::Color kRemoteBadgeBg{255, 0xD8, 0xF3, 0xE6};

constexpr double kTitleBarLogicalHeight = 40.0;
constexpr double kCaptionButtonLogicalWidth = 46.0;
constexpr int kTopResizeLogicalPx = 5;

enum class FtSide { Local = 0, Remote = 1 };

struct FtPendingRequest {
  std::string id;
  bool hidden = false;
  bool back = false;
  bool has_fallback = false;
  std::string fallback;
};

struct FtRow {
  std::string name;
  std::wstring wide_name;
  int entry_type = 4;
  uint64_t size = 0;
  uint64_t modified = 0;

  bool IsDirectory() const { return entry_type <= 3; }
  bool IsDrive() const { return entry_type == 3; }
};

struct FtJob {
  int64_t id = 0;
  bool download = false;
  std::string name;
  std::string status;
  std::string state;
  double percent = 0.0;
  std::string size;
  std::string source;
  std::string destination;
  bool resume = false;
  bool cancel = false;

  bool HasSameLayout(const FtJob& other) const {
    return id == other.id && download == other.download && name == other.name &&
           state == other.state && size == other.size && source == other.source &&
           destination == other.destination && resume == other.resume &&
           cancel == other.cancel;
  }
};

struct FtJobVisual {
  FtJob data;
  MUXC::TextBlock status{nullptr};
  MUXC::Border progress{nullptr};
  MUXC::Button action{nullptr};
};

struct FtPaneUi {
  MUXC::Border card{nullptr};
  MUXC::Button send_btn{nullptr};
  MUXC::TextBlock send_label{nullptr};
  MUXC::TextBlock name_text{nullptr};
  MUXC::TextBlock badge_text{nullptr};
  MUXC::TextBlock selected_text{nullptr};
  MUXC::Button back_btn{nullptr};
  MUXC::Button up_btn{nullptr};
  MUXC::Button home_btn{nullptr};
  MUXC::Button drives_btn{nullptr};
  MUXC::TextBox path_box{nullptr};
  MUXC::Button refresh_btn{nullptr};
  MUXC::Button hidden_btn{nullptr};
  MUXC::FontIcon hidden_glyph{nullptr};
  MUXC::Border error_banner{nullptr};
  MUXC::TextBlock error_text{nullptr};
  MUXC::CheckBox select_all_box{nullptr};
  MUXC::TextBlock header_name{nullptr};
  MUXC::TextBlock header_modified{nullptr};
  MUXC::TextBlock header_size{nullptr};
  MUXC::ScrollViewer list_scroll{nullptr};
  MUXC::ItemsRepeater rows_host{nullptr};
  MUXC::TextBlock empty_text{nullptr};
  MUXC::ProgressRing loading_ring{nullptr};

  MUXC::Button::Click_revoker send_click;
  MUXC::Button::Click_revoker back_click;
  MUXC::Button::Click_revoker up_click;
  MUXC::Button::Click_revoker home_click;
  MUXC::Button::Click_revoker drives_click;
  MUXC::Button::Click_revoker refresh_click;
  MUXC::Button::Click_revoker hidden_click;
  MUX::UIElement::KeyDown_revoker path_key_down;
  MUX::UIElement::GotFocus_revoker path_got_focus;
  MUXCP::ToggleButton::Checked_revoker select_all_checked;
  MUXCP::ToggleButton::Unchecked_revoker select_all_unchecked;
};

struct FtPaneState {
  std::string home;
  std::string path;
  std::vector<std::string> history;
  bool hidden = false;
  bool is_windows = false;
  bool has_pending = false;
  FtPendingRequest pending;
  std::vector<FtRow> rows;
  std::unordered_set<std::string> selection;
  int last_clicked_index = -1;
  std::string error;
  bool updating_ui = false;

  FtPaneUi ui;
};

struct FileTransferInstance
    : std::enable_shared_from_this<FileTransferInstance> {
  HWND owner_hwnd = nullptr;
  HWND view_hwnd = nullptr;
  HWND island_hwnd = nullptr;

  std::string session_id;
  std::string title;
  std::string local_name;
  std::string remote_name;
  std::wstring locale;
  std::unordered_map<std::string, std::string> labels;

  std::string connection;
  bool allowed = false;
  bool sending = false;
  bool title_only = false;
  bool maximized = false;
  bool window_active = true;
  bool max_nc_hover = false;
  bool max_nc_pressed = false;

  bool has_selected_side = false;
  FtSide selected_side = FtSide::Local;
  bool has_conflict_side = false;
  FtSide conflict_side = FtSide::Local;
  std::string conflict_id;

  uint64_t next_request_seq = 1;
  uint64_t last_drag_click_ms = 0;
  POINT last_drag_click_pt{0, 0};

  FtPaneState panes[2];
  std::vector<FtJob> jobs;
  std::vector<FtJobVisual> job_visuals;

  MUXH::DesktopWindowXamlSource source{nullptr};
  MUXC::Grid root_grid{nullptr};
  MUXC::Grid title_bar_grid{nullptr};
  MUXC::Grid title_drag_area{nullptr};
  MUXC::Border brand_icon_host{nullptr};
  MUXC::TextBlock title_text{nullptr};
  MUXC::Border connection_badge{nullptr};
  MUXC::TextBlock connection_text{nullptr};
  MUXC::Button min_btn{nullptr};
  MUXC::Button max_btn{nullptr};
  MUXC::FontIcon max_glyph{nullptr};
  MUXC::Button close_btn{nullptr};
  MUXC::Grid body_grid{nullptr};

  MUXC::TextBlock queue_title_text{nullptr};
  MUXC::Button resume_all_btn{nullptr};
  MUXC::Button cancel_all_btn{nullptr};
  MUXC::Button clear_finished_btn{nullptr};
  MUXC::TextBlock queue_header_name{nullptr};
  MUXC::TextBlock queue_header_status{nullptr};
  MUXC::TextBlock queue_header_size{nullptr};
  MUXC::TextBlock queue_header_source{nullptr};
  MUXC::TextBlock queue_header_dest{nullptr};
  MUXC::TextBlock queue_header_action{nullptr};
  MUXC::StackPanel queue_rows_host{nullptr};
  MUXC::TextBlock queue_empty_text{nullptr};

  MUX::UIElement::PointerPressed_revoker drag_pressed_revoker;
  MUXC::Button::Click_revoker min_click_revoker;
  MUXC::Button::Click_revoker max_click_revoker;
  MUXC::Button::Click_revoker close_click_revoker;
  MUXC::Button::Click_revoker resume_all_revoker;
  MUXC::Button::Click_revoker cancel_all_revoker;
  MUXC::Button::Click_revoker clear_finished_revoker;

  FtPaneState& Pane(FtSide side) {
    return panes[side == FtSide::Local ? 0 : 1];
  }
  const FtPaneState& Pane(FtSide side) const {
    return panes[side == FtSide::Local ? 0 : 1];
  }

  std::string Label(std::string_view key,
                    std::string_view fallback = {}) const {
    auto it = labels.find(std::string(key));
    if (it != labels.end() && !it->second.empty()) {
      return it->second;
    }
    return fallback.empty() ? std::string(key) : std::string(fallback);
  }
};

std::unordered_map<HWND, std::shared_ptr<FileTransferInstance>> g_transfers;

UINT QueryHwndDpiFt(HWND hwnd) {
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

void SetA11yName(MUX::DependencyObject const& target, std::string_view text) {
  if (!target || text.empty()) {
    return;
  }
  try {
    MUXA::AutomationProperties::SetName(target, Utf8ToWide(text));
  } catch (...) {
  }
}

void StyleToolIconButton(MUXC::Button const& btn, bool active_tint = false) {
  if (!btn) {
    return;
  }
  WUI::Color bg = active_tint ? kColorAccentSoft : kColorTransparent;
  WUI::Color hover = active_tint ? kColorAccentSoft : kToolHoverBg;
  WUI::Color pressed = active_tint ? kColorAccentSoft : kToolPressedBg;
  WUI::Color fg = active_tint ? kColorAccent : kToolGlyph;
  StyleFlatButton(btn, bg, hover, pressed, fg, fg, fg);
  auto res = btn.Resources();
  res.Insert(winrt::box_value(L"ButtonBackgroundDisabled"),
             Brush(kColorTransparent));
  res.Insert(winrt::box_value(L"ButtonBorderBrushDisabled"),
             Brush(kColorTransparent));
  res.Insert(winrt::box_value(L"ButtonForegroundDisabled"),
             Brush(kToolDisabledGlyph));
}

void StylePrimarySendButton(MUXC::Button const& btn, bool conflict_highlight) {
  if (!btn) {
    return;
  }
  StyleFlatButton(btn, kColorAccent, kColorAccentHover, kColorAccentPressed,
                  kColorWhite, kColorWhite, kColorWhite);
  auto res = btn.Resources();
  res.Insert(winrt::box_value(L"ButtonBackgroundDisabled"),
             Brush(kSendDisabledBg));
  res.Insert(winrt::box_value(L"ButtonForegroundDisabled"), Brush(kColorWhite));
  if (conflict_highlight) {
    btn.BorderBrush(Brush(kColorWarnAccent));
    btn.BorderThickness(MUX::Thickness{2, 2, 2, 2});
  } else {
    btn.BorderBrush(Brush(kColorTransparent));
    btn.BorderThickness(MUX::Thickness{0, 0, 0, 0});
  }
}

void StyleCaptionButtonFt(MUXC::Button const& btn, bool is_close) {
  if (!btn) {
    return;
  }
  btn.IsTabStop(false);
  btn.AllowFocusOnInteraction(false);
  if (is_close) {
    StyleFlatButton(btn, kColorTransparent, kCloseHoverBg, kClosePressedBg,
                    kCaptionFg, kColorWhite, kColorWhite);
  } else {
    StyleFlatButton(btn, kColorTransparent, kCaptionHoverBg, kCaptionPressedBg,
                    kCaptionFg, kCaptionFg, kCaptionPressedFg);
  }
}

void StyleQueueHeaderButton(MUXC::Button const& btn) {
  if (!btn) {
    return;
  }
  StyleFlatButton(btn, kColorTransparent, kRowHoverBg, kColorPressed,
                  kColorTextSecondary, kColorTextPrimary, kColorTextPrimary);
  auto res = btn.Resources();
  res.Insert(winrt::box_value(L"ButtonBackgroundDisabled"),
             Brush(kColorTransparent));
  res.Insert(winrt::box_value(L"ButtonForegroundDisabled"),
             Brush(kColorActionDisabled));
}

std::string FormatFileSize(uint64_t bytes) {
  static constexpr const char* kUnits[] = {"B", "KB", "MB", "GB", "TB"};
  double val = static_cast<double>(bytes);
  int unit = 0;
  while (val >= 1024.0 && unit < 4) {
    val /= 1024.0;
    ++unit;
  }
  char buf[48];
  if (unit == 0) {
    std::snprintf(buf, sizeof(buf), "%llu B",
                  static_cast<unsigned long long>(bytes));
  } else if (val >= 100.0) {
    std::snprintf(buf, sizeof(buf), "%.0f %s", val, kUnits[unit]);
  } else {
    std::snprintf(buf, sizeof(buf), "%.1f %s", val, kUnits[unit]);
  }
  return buf;
}

std::string FormatTimestamp(uint64_t epoch_seconds, const std::wstring& locale) {
  if (epoch_seconds == 0) {
    return {};
  }
  std::time_t tt = static_cast<std::time_t>(epoch_seconds);
  std::tm local_tm{};
  if (localtime_s(&local_tm, &tt) != 0) {
    return {};
  }
  if (!locale.empty() && locale != L"zh-CN") {
    SYSTEMTIME local{};
    local.wYear = static_cast<WORD>(local_tm.tm_year + 1900);
    local.wMonth = static_cast<WORD>(local_tm.tm_mon + 1);
    local.wDay = static_cast<WORD>(local_tm.tm_mday);
    local.wDayOfWeek = static_cast<WORD>(local_tm.tm_wday);
    local.wHour = static_cast<WORD>(local_tm.tm_hour);
    local.wMinute = static_cast<WORD>(local_tm.tm_min);
    wchar_t date[64], time[64];
    if (GetDateFormatEx(locale.c_str(), DATE_SHORTDATE | LOCALE_NOUSEROVERRIDE,
                        &local, nullptr, date, ARRAYSIZE(date), nullptr) &&
        GetTimeFormatEx(locale.c_str(), TIME_NOSECONDS | LOCALE_NOUSEROVERRIDE,
                        &local, nullptr, time, ARRAYSIZE(time))) {
      return WideToUtf8(std::wstring(date) + L" " + time);
    }
  }
  char buf[32];
  std::snprintf(buf, sizeof(buf), "%04d-%02d-%02d %02d:%02d",
                local_tm.tm_year + 1900, local_tm.tm_mon + 1, local_tm.tm_mday,
                local_tm.tm_hour, local_tm.tm_min);
  return buf;
}

struct FileIconStyle {
  const wchar_t* glyph;
  WUI::Color color;
};

FileIconStyle FileIconForRow(const FtRow& row) {
  if (row.IsDrive()) {
    return {L"\uEDA2", WUI::Color{255, 0x6D, 0x7A, 0x8A}};
  }
  if (row.IsDirectory()) {
    // UU Windows yellow folder (#EAB03C).
    return {L"\uE8B7", WUI::Color{255, 0xEA, 0xB0, 0x3C}};
  }
  size_t dot = row.name.find_last_of('.');
  std::string ext;
  if (dot != std::string::npos && dot + 1 < row.name.size()) {
    ext = row.name.substr(dot + 1);
    for (char& c : ext) {
      if (c >= 'A' && c <= 'Z') {
        c = static_cast<char>(c - 'A' + 'a');
      }
    }
  }
  auto is_one_of = [&](std::initializer_list<const char*> list) {
    for (const char* item : list) {
      if (ext == item) return true;
    }
    return false;
  };
  if (is_one_of({"doc", "docx", "rtf", "odt", "pages", "wps"})) {
    return {L"\uE8A5", WUI::Color{255, 0x37, 0x70, 0xC3}};
  }
  if (is_one_of({"xls", "xlsx", "xlsm", "csv", "ods", "numbers", "et"})) {
    return {L"\uE9F9", WUI::Color{255, 0x3D, 0x8A, 0x58}};
  }
  if (is_one_of({"ppt", "pptx", "pps", "ppsx", "odp", "key", "dps"})) {
    return {L"\uE8A5", WUI::Color{255, 0xC2, 0x5B, 0x33}};
  }
  if (ext == "pdf") {
    return {L"\uEA90", WUI::Color{255, 0xA0, 0x26, 0x21}};
  }
  if (is_one_of({"png", "jpg", "jpeg", "gif", "bmp", "webp", "heic", "heif",
                 "tif", "tiff", "svg", "ico", "psd"})) {
    return {L"\uEB9F", WUI::Color{255, 0x24, 0xA5, 0xEC}};
  }
  if (is_one_of(
          {"mp4", "mov", "mkv", "avi", "wmv", "flv", "webm", "m4v", "3gp"})) {
    return {L"\uE714", WUI::Color{255, 0x53, 0x57, 0x67}};
  }
  if (is_one_of({"mp3", "wav", "flac", "aac", "m4a", "ogg", "wma"})) {
    return {L"\uE8D6", WUI::Color{255, 0x3A, 0x7B, 0xFC}};
  }
  if (is_one_of({"zip", "rar", "7z", "tar", "gz", "bz2", "xz", "dmg", "iso"})) {
    return {L"\uF012", WUI::Color{255, 0x8A, 0x8D, 0x91}};
  }
  if (is_one_of({"lnk", "url"})) {
    return {L"\uE71B", WUI::Color{255, 0x3F, 0x60, 0x96}};
  }
  if (is_one_of({"exe", "msi", "dll", "bat", "ps1", "app", "apk"})) {
    return {L"\uE756", WUI::Color{255, 0x3A, 0x7B, 0xFC}};
  }
  if (is_one_of({"txt", "md", "log", "ini", "cfg", "conf", "json", "xml",
                 "yaml", "yml", "toml", "c", "h", "cpp", "rs", "py", "js",
                 "ts", "dart", "java", "go", "sh", "html", "css"})) {
    return {L"\uE8A5", WUI::Color{255, 0x60, 0x62, 0x66}};
  }
  return {L"\uE7C3", WUI::Color{255, 0x8A, 0x8D, 0x91}};
}

bool CanSendSide(const FileTransferInstance& inst, FtSide side) {
  if (!inst.allowed || inst.sending) {
    return false;
  }
  const auto& local = inst.Pane(FtSide::Local);
  const auto& remote = inst.Pane(FtSide::Remote);
  if (local.has_pending || remote.has_pending) {
    return false;
  }
  if (local.path.empty() || remote.path.empty()) {
    return false;
  }
  if (local.is_windows && local.path == "/") {
    return false;
  }
  if (remote.is_windows && remote.path == "/") {
    return false;
  }
  const auto& src = inst.Pane(side);
  for (const auto& row : src.rows) {
    if (!row.IsDrive() && src.selection.find(row.name) != src.selection.end()) {
      return true;
    }
  }
  return false;
}

std::string DisplayPathForPane(const FileTransferInstance& inst,
                               const FtPaneState& pane) {
  if (pane.is_windows && pane.path == "/") {
    return inst.Label("drives", "This PC");
  }
  return pane.path;
}

void ApplyBrandIcon(FileTransferInstance& inst) {
  if (!inst.brand_icon_host) {
    return;
  }
  EnsureBrandIconLoaded();
  MUXImaging::BitmapImage bmp = FindCachedImage("_brand_icon");
  if (bmp) {
    MUXC::Image img;
    img.Source(bmp);
    img.Width(20.0);
    img.Height(20.0);
    img.Stretch(MUXMedia::Stretch::Uniform);
    inst.brand_icon_host.Child(img);
  } else {
    MUXC::FontIcon icon;
    icon.FontFamily(IconFont());
    icon.Glyph(L"\uE8B7");
    icon.FontSize(14.0);
    icon.Foreground(Brush(kColorAccent));
    inst.brand_icon_host.Child(icon);
  }
}

void ApplyTitleBarColors(FileTransferInstance& inst) {
  if (inst.title_bar_grid) {
    inst.title_bar_grid.Background(
        Brush(inst.window_active ? kTitleBgActive : kTitleBgInactive));
  }
  if (inst.max_glyph) {
    inst.max_glyph.Glyph(inst.maximized ? L"\uE923" : L"\uE922");
  }
  if (inst.max_btn) {
    WUI::Color bg = kColorTransparent;
    WUI::Color fg = kCaptionFg;
    if (inst.max_nc_pressed) {
      bg = kCaptionPressedBg;
      fg = kCaptionPressedFg;
    } else if (inst.max_nc_hover) {
      bg = kCaptionHoverBg;
    }
    inst.max_btn.Background(Brush(bg));
    inst.max_btn.Foreground(Brush(fg));
  }
}

void UpdateConnectionUi(FileTransferInstance& inst) {
  if (!inst.connection_badge || !inst.connection_text) {
    return;
  }
  if (inst.connection.empty()) {
    inst.connection_badge.Visibility(MUX::Visibility::Collapsed);
  } else {
    inst.connection_text.Text(Utf8ToWide(inst.connection));
    inst.connection_badge.Visibility(MUX::Visibility::Visible);
  }
}

void RefreshPaneChrome(FileTransferInstance& inst, FtSide side) {
  auto& pane = inst.Pane(side);
  auto& ui = pane.ui;
  bool pane_disabled =
      inst.sending || (side == FtSide::Remote && !inst.allowed);
  bool is_conflict = inst.has_conflict_side && inst.conflict_side == side;
  bool is_selected =
      is_conflict || (inst.has_selected_side && inst.selected_side == side);

  if (ui.card) {
    ui.card.BorderBrush(
        Brush(is_selected ? kPaneBorderActive : kPaneBorderNormal));
  }
  if (ui.send_btn) {
    bool can_send = CanSendSide(inst, side);
    ui.send_btn.IsEnabled(can_send);
    StylePrimarySendButton(ui.send_btn, is_conflict);
  }
  if (ui.selected_text) {
    size_t count = 0;
    for (const auto& row : pane.rows) {
      if (!row.IsDrive() &&
          pane.selection.find(row.name) != pane.selection.end()) {
        ++count;
      }
    }
    if (count > 0) {
      const auto number = std::to_string(count);
      auto text = inst.Label(
          "selectedCount", inst.Label("selected", "\xE5\xB7\xB2\xE9\x80\x89") +
                               " " + number + " " + inst.Label("items", "\xE9\xA1\xB9"));
      const auto pos = text.find("{0}");
      if (pos != std::string::npos) text.replace(pos, 3, number);
      ui.selected_text.Text(Utf8ToWide(text));
    } else {
      ui.selected_text.Text(L"");
    }
  }

  if (ui.back_btn) {
    ui.back_btn.IsEnabled(!pane_disabled && !pane.history.empty());
  }
  if (ui.up_btn) {
    bool at_root = pane.path.empty() || pane.path == "/";
    ui.up_btn.IsEnabled(!pane_disabled && !at_root);
  }
  if (ui.home_btn) {
    bool home_ok = (side == FtSide::Remote) || !pane.home.empty();
    ui.home_btn.IsEnabled(!pane_disabled && home_ok);
  }
  if (ui.drives_btn) {
    ui.drives_btn.Visibility(pane.is_windows ? MUX::Visibility::Visible
                                             : MUX::Visibility::Collapsed);
    ui.drives_btn.IsEnabled(!pane_disabled);
    StyleToolIconButton(ui.drives_btn, pane.is_windows && pane.path == "/");
  }
  if (ui.path_box) {
    ui.path_box.IsEnabled(!pane_disabled);
    std::wstring desired = Utf8ToWide(DisplayPathForPane(inst, pane));
    if (ui.path_box.Text() != desired) {
      ui.path_box.Text(desired);
    }
    SetTooltipIfNonEmpty(ui.path_box, DisplayPathForPane(inst, pane));
  }
  if (ui.refresh_btn) {
    ui.refresh_btn.IsEnabled(!pane_disabled && !pane.path.empty());
  }
  if (ui.hidden_btn) {
    bool effective_hidden =
        pane.has_pending ? pane.pending.hidden : pane.hidden;
    ui.hidden_btn.IsEnabled(!pane_disabled && !pane.path.empty());
    StyleToolIconButton(ui.hidden_btn, effective_hidden);
    if (ui.hidden_glyph) {
      ui.hidden_glyph.Glyph(effective_hidden ? L"\uE7B3" : L"\uED1A");
    }
  }
  if (ui.error_banner && ui.error_text) {
    if (pane.error.empty()) {
      ui.error_banner.Visibility(MUX::Visibility::Collapsed);
    } else {
      ui.error_text.Text(Utf8ToWide(pane.error));
      ui.error_banner.Visibility(MUX::Visibility::Visible);
    }
  }
  if (ui.loading_ring) {
    bool loading = pane.has_pending && pane.rows.empty();
    ui.loading_ring.IsActive(loading);
    ui.loading_ring.Visibility(loading ? MUX::Visibility::Visible
                                       : MUX::Visibility::Collapsed);
  }
  if (ui.empty_text) {
    bool show_empty =
        !pane.has_pending && pane.rows.empty() && !pane.path.empty();
    ui.empty_text.Visibility(show_empty ? MUX::Visibility::Visible
                                        : MUX::Visibility::Collapsed);
  }
  if (ui.select_all_box) {
    size_t selectable = 0;
    size_t selected = 0;
    for (const auto& row : pane.rows) {
      if (!row.IsDrive()) {
        ++selectable;
        if (pane.selection.find(row.name) != pane.selection.end()) {
          ++selected;
        }
      }
    }
    pane.updating_ui = true;
    ui.select_all_box.IsEnabled(!pane_disabled && selectable > 0);
    ui.select_all_box.IsChecked(selectable > 0 && selected == selectable);
    pane.updating_ui = false;
  }
}

void RefreshAllChrome(FileTransferInstance& inst) {
  RefreshPaneChrome(inst, FtSide::Local);
  RefreshPaneChrome(inst, FtSide::Remote);
  UpdateConnectionUi(inst);
}

void UpdateRowVisualSelection(FileTransferInstance& inst, FtSide side) {
  auto& pane = inst.Pane(side);
  pane.updating_ui = true;
  if (auto rows = pane.ui.rows_host) {
    using MUXMedia::VisualTreeHelper;
    const int count = VisualTreeHelper::GetChildrenCount(rows);
    for (int i = 0; i < count; ++i) {
      auto presenter = VisualTreeHelper::GetChild(rows, i)
                           .try_as<MUXC::ContentPresenter>();
      auto grid = presenter ? presenter.Content().try_as<MUXC::Grid>() : nullptr;
      if (!grid) continue;
      const auto index = winrt::unbox_value<uint32_t>(grid.Tag());
      if (index >= pane.rows.size() || pane.rows[index].IsDrive()) continue;
      bool selected = pane.selection.count(pane.rows[index].name) != 0;
      grid.Background(Brush(selected ? kRowSelectedBg : kColorTransparent));
      auto box = grid.Children().GetAt(0).as<MUXC::CheckBox>();
      auto checked = box.IsChecked();
      if (!checked || checked.Value() != selected) box.IsChecked(selected);
    }
  }
  pane.updating_ui = false;
  RefreshPaneChrome(inst, FtSide::Local);
  RefreshPaneChrome(inst, FtSide::Remote);
}

void BrowsePane(FileTransferInstance& inst,
                FtSide side,
                const std::string& path,
                std::string_view navigation = "path",
                const bool* hidden_override = nullptr,
                const std::string* fallback = nullptr);

void BindPaneRows(FileTransferInstance& instance, FtSide side) {
  auto& ui = instance.Pane(side).ui;
  if (!ui.list_scroll) return;
  ui.rows_host = MakeVirtualRows([weak = instance.weak_from_this(), side](
                                    size_t idx) -> MUX::UIElement {
    auto transfer = weak.lock();
    if (!transfer) return nullptr;
    auto& inst = *transfer;
    auto current = g_transfers.find(inst.owner_hwnd);
    if (current == g_transfers.end() || current->second != transfer) return nullptr;
    auto& pane = inst.Pane(side);
    if (idx >= pane.rows.size()) return nullptr;
    const auto owner = inst.owner_hwnd;
    const FtRow& row = pane.rows[idx];
    bool is_drive = row.IsDrive();
    bool is_dir = row.IsDirectory();
    bool selected = !is_drive &&
                    pane.selection.find(row.name) != pane.selection.end();

    MUXC::Grid row_grid;
    row_grid.Tag(winrt::box_value(static_cast<uint32_t>(idx)));
    row_grid.Height(30.0);
    row_grid.Background(Brush(selected ? kRowSelectedBg : kColorTransparent));
    row_grid.BorderBrush(Brush(kRowDivider));
    row_grid.BorderThickness(MUX::Thickness{0, 0, 0, 1});

    auto add_col = [&](MUX::GridLength len) {
      MUXC::ColumnDefinition col;
      col.Width(len);
      row_grid.ColumnDefinitions().Append(col);
    };
    add_col(MUX::GridLength{34.0, MUX::GridUnitType::Pixel});
    add_col(MUX::GridLength{1.0, MUX::GridUnitType::Star});
    add_col(MUX::GridLength{136.0, MUX::GridUnitType::Pixel});
    add_col(MUX::GridLength{84.0, MUX::GridUnitType::Pixel});

    MUXC::CheckBox cb{nullptr};
    if (!is_drive) {
      cb = MUXC::CheckBox();
      cb.MinWidth(0.0);
      cb.Padding(MUX::Thickness{0, 0, 0, 0});
      cb.HorizontalAlignment(MUX::HorizontalAlignment::Center);
      cb.VerticalAlignment(MUX::VerticalAlignment::Center);
      cb.IsChecked(selected);
      MUXC::Grid::SetColumn(cb, 0);
      row_grid.Children().Append(cb);

      std::string row_name = row.name;
      auto on_toggle = [owner, side, row_name, idx](bool checked) {
        auto it = g_transfers.find(owner);
        if (it == g_transfers.end() || !it->second) {
          return;
        }
        auto& st = *it->second;
        auto& p = st.Pane(side);
        if (p.updating_ui || st.sending ||
            (side == FtSide::Remote && !st.allowed)) {
          return;
        }
        st.has_selected_side = true;
        st.selected_side = side;
        p.last_clicked_index = static_cast<int>(idx);
        if (checked) {
          p.selection.insert(row_name);
        } else {
          p.selection.erase(row_name);
        }
        UpdateRowVisualSelection(st, side);
      };
      cb.Checked([on_toggle](winrt::Windows::Foundation::IInspectable const&,
                             MUX::RoutedEventArgs const&) { on_toggle(true); });
      cb.Unchecked(
          [on_toggle](winrt::Windows::Foundation::IInspectable const&,
                      MUX::RoutedEventArgs const&) { on_toggle(false); });
    }

    // Col 1: file icon + name.
    MUXC::StackPanel name_panel;
    name_panel.Orientation(MUXC::Orientation::Horizontal);
    name_panel.Spacing(7.0);
    name_panel.Padding(MUX::Thickness{7, 0, 7, 0});
    name_panel.VerticalAlignment(MUX::VerticalAlignment::Center);
    MUXC::Grid::SetColumn(name_panel, 1);

    FileIconStyle icon_style = FileIconForRow(row);
    MUXC::FontIcon icon;
    icon.FontFamily(IconFont());
    icon.Glyph(icon_style.glyph);
    icon.FontSize(15.0);
    icon.Foreground(Brush(icon_style.color));
    icon.VerticalAlignment(MUX::VerticalAlignment::Center);
    name_panel.Children().Append(icon);

    MUXC::TextBlock name_tb;
    name_tb.Text(row.wide_name);
    name_tb.FontFamily(UiFont());
    name_tb.FontSize(13.0);
    name_tb.Foreground(Brush(kColorTextPrimary));
    name_tb.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
    name_tb.VerticalAlignment(MUX::VerticalAlignment::Center);
    SetTooltipIfNonEmpty(name_tb, row.name);
    name_panel.Children().Append(name_tb);
    row_grid.Children().Append(name_panel);

    // Col 2: modified time.
    MUXC::TextBlock mod_tb;
    mod_tb.Text(Utf8ToWide(FormatTimestamp(row.modified, inst.locale)));
    mod_tb.FontFamily(UiFont());
    mod_tb.FontSize(12.0);
    mod_tb.Foreground(Brush(kColorTextSecondary));
    mod_tb.Padding(MUX::Thickness{7, 0, 7, 0});
    mod_tb.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
    mod_tb.VerticalAlignment(MUX::VerticalAlignment::Center);
    MUXC::Grid::SetColumn(mod_tb, 2);
    row_grid.Children().Append(mod_tb);

    // Col 3: file size (blank for directories/drives).
    MUXC::TextBlock size_tb;
    if (!is_dir) {
      size_tb.Text(Utf8ToWide(FormatFileSize(row.size)));
    }
    size_tb.FontFamily(UiFont());
    size_tb.FontSize(12.0);
    size_tb.Foreground(Brush(kColorTextSecondary));
    size_tb.Padding(MUX::Thickness{7, 0, 7, 0});
    size_tb.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
    size_tb.VerticalAlignment(MUX::VerticalAlignment::Center);
    MUXC::Grid::SetColumn(size_tb, 3);
    row_grid.Children().Append(size_tb);

    // Hover highlight.
    std::string row_name = row.name;
    row_grid.PointerEntered(
        [owner, side, row_name](
            winrt::Windows::Foundation::IInspectable const& sender,
            MUXI::PointerRoutedEventArgs const&) {
          auto it = g_transfers.find(owner);
          if (it == g_transfers.end() || !it->second) return;
          auto& p = it->second->Pane(side);
          if (p.selection.find(row_name) != p.selection.end()) return;
          if (auto g = sender.try_as<MUXC::Grid>()) {
            g.Background(Brush(kRowHoverBg));
          }
        });
    row_grid.PointerExited(
        [owner, side, row_name](
            winrt::Windows::Foundation::IInspectable const& sender,
            MUXI::PointerRoutedEventArgs const&) {
          auto it = g_transfers.find(owner);
          if (it == g_transfers.end() || !it->second) return;
          auto& p = it->second->Pane(side);
          bool sel = p.selection.find(row_name) != p.selection.end();
          if (auto g = sender.try_as<MUXC::Grid>()) {
            g.Background(Brush(sel ? kRowSelectedBg : kColorTransparent));
          }
        });

    // Click selection (single / Ctrl toggle / Shift range).
    row_grid.PointerPressed(
        [owner, side, row_name, idx, is_drive](
            winrt::Windows::Foundation::IInspectable const&,
            MUXI::PointerRoutedEventArgs const& args) {
          auto it = g_transfers.find(owner);
          if (it == g_transfers.end() || !it->second) return;
          auto& st = *it->second;
          if (st.sending || (side == FtSide::Remote && !st.allowed)) return;
          auto pt = args.GetCurrentPoint(nullptr);
          if (!pt.Properties().IsLeftButtonPressed()) return;

          st.has_selected_side = true;
          st.selected_side = side;
          auto& p = st.Pane(side);
          if (is_drive) {
            p.selection.clear();
            UpdateRowVisualSelection(st, side);
            return;
          }

          bool ctrl = (GetKeyState(VK_CONTROL) & 0x8000) != 0;
          bool shift = (GetKeyState(VK_SHIFT) & 0x8000) != 0;

          if (shift && p.last_clicked_index >= 0 &&
              p.last_clicked_index < static_cast<int>(p.rows.size())) {
            int lo = std::min(p.last_clicked_index, static_cast<int>(idx));
            int hi = std::max(p.last_clicked_index, static_cast<int>(idx));
            if (!ctrl) {
              p.selection.clear();
            }
            for (int i = lo; i <= hi; ++i) {
              if (!p.rows[i].IsDrive()) {
                p.selection.insert(p.rows[i].name);
              }
            }
          } else if (ctrl) {
            if (p.selection.find(row_name) != p.selection.end()) {
              p.selection.erase(row_name);
            } else {
              p.selection.insert(row_name);
            }
            p.last_clicked_index = static_cast<int>(idx);
          } else {
            p.selection.clear();
            p.selection.insert(row_name);
            p.last_clicked_index = static_cast<int>(idx);
          }
          UpdateRowVisualSelection(st, side);
        });

    // Double-click opens directories and drive roots.
    if (is_dir) {
      row_grid.DoubleTapped(
          [owner, side, row_name](
              winrt::Windows::Foundation::IInspectable const&,
              MUXI::DoubleTappedRoutedEventArgs const& args) {
            args.Handled(true);
            auto it = g_transfers.find(owner);
            if (it == g_transfers.end() || !it->second) return;
            auto& st = *it->second;
            st.has_selected_side = true;
            st.selected_side = side;
            BrowsePane(st, side, row_name, "entry");
          });
    }

    return row_grid;
  });
  ui.list_scroll.Content(ui.rows_host);
}

void RebuildJobsUi(FileTransferInstance& inst) {
  if (!inst.queue_rows_host) {
    return;
  }
  auto children = inst.queue_rows_host.Children();

  bool has_paused = false;
  bool has_running = false;
  bool has_finished = false;
  for (const auto& job : inst.jobs) {
    if (job.resume) has_paused = true;
    if (job.cancel) has_running = true;
    if (job.state == "done" || job.state == "error" ||
        (!job.resume && !job.cancel)) {
      has_finished = true;
    }
  }
  if (inst.resume_all_btn) {
    inst.resume_all_btn.IsEnabled(inst.allowed && has_paused);
  }
  if (inst.cancel_all_btn) {
    inst.cancel_all_btn.IsEnabled(inst.allowed && has_running);
  }
  if (inst.clear_finished_btn) {
    inst.clear_finished_btn.IsEnabled(has_finished);
  }
  if (inst.queue_empty_text) {
    inst.queue_empty_text.Visibility(inst.jobs.empty()
                                         ? MUX::Visibility::Visible
                                         : MUX::Visibility::Collapsed);
  }

  HWND owner = inst.owner_hwnd;
  for (size_t i = 0; i < inst.jobs.size(); ++i) {
    const auto& job = inst.jobs[i];
    const auto index = static_cast<uint32_t>(i);
    if (i < inst.job_visuals.size() && inst.job_visuals[i].data.HasSameLayout(job)) {
      auto& visual = inst.job_visuals[i];
      if (visual.data.status != job.status) {
        visual.status.Text(Utf8ToWide(job.status));
        if (job.status.empty()) {
          MUXC::ToolTipService::SetToolTip(visual.status, nullptr);
        } else {
          SetTooltipIfNonEmpty(visual.status, job.status);
        }
        visual.data.status = job.status;
      }
      if (visual.progress && visual.data.percent != job.percent) {
        visual.progress.Width(std::round(64.0 * std::clamp(job.percent, 0.0, 1.0)));
        visual.data.percent = job.percent;
      }
      if (visual.action && visual.action.IsEnabled() != inst.allowed) {
        visual.action.IsEnabled(inst.allowed);
      }
      continue;
    }

    FtJobVisual visual;
    visual.data = job;
    MUXC::Grid row;
    row.Height(34.0);
    row.BorderBrush(Brush(kRowDivider));
    row.BorderThickness(MUX::Thickness{0, 0, 0, 1});

    static constexpr double kWeights[6] = {4.0, 4.0, 2.0, 4.0, 4.0, 2.0};
    for (double w : kWeights) {
      MUXC::ColumnDefinition col;
      col.Width(MUX::GridLength{w, MUX::GridUnitType::Star});
      row.ColumnDefinitions().Append(col);
    }

    // Col 0: direction icon + name.
    MUXC::StackPanel name_cell;
    name_cell.Orientation(MUXC::Orientation::Horizontal);
    name_cell.Spacing(6.0);
    name_cell.Padding(MUX::Thickness{8, 0, 8, 0});
    name_cell.VerticalAlignment(MUX::VerticalAlignment::Center);
    MUXC::Grid::SetColumn(name_cell, 0);

    MUXC::FontIcon dir_icon;
    dir_icon.FontFamily(IconFont());
    dir_icon.Glyph(job.download ? L"\uE72B" : L"\uE72A");
    dir_icon.FontSize(11.0);
    dir_icon.Foreground(
        Brush(job.download ? kStatusDoneFg : kColorAccent));
    dir_icon.VerticalAlignment(MUX::VerticalAlignment::Center);
    name_cell.Children().Append(dir_icon);

    MUXC::TextBlock name_tb;
    name_tb.Text(Utf8ToWide(job.name));
    name_tb.FontFamily(UiFont());
    name_tb.FontSize(12.0);
    name_tb.Foreground(Brush(kColorTextPrimary));
    name_tb.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
    name_tb.VerticalAlignment(MUX::VerticalAlignment::Center);
    SetTooltipIfNonEmpty(name_tb, job.name);
    name_cell.Children().Append(name_tb);
    row.Children().Append(name_cell);

    // Col 1: status (+ UU 4px rounded progress bar when inProgress).
    if (job.state == "inProgress") {
      MUXC::Grid st_grid;
      st_grid.Padding(MUX::Thickness{8, 0, 8, 0});
      st_grid.ColumnSpacing(6.0);
      st_grid.VerticalAlignment(MUX::VerticalAlignment::Center);
      MUXC::ColumnDefinition c0;
      c0.Width(MUX::GridLength{64.0, MUX::GridUnitType::Pixel});
      MUXC::ColumnDefinition c1;
      c1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
      st_grid.ColumnDefinitions().Append(c0);
      st_grid.ColumnDefinitions().Append(c1);

      double clamped = std::clamp(job.percent, 0.0, 1.0);
      MUXC::Border track;
      track.Width(64.0);
      track.Height(4.0);
      track.CornerRadius(UniformRadius(2.0));
      track.Background(Brush(kProgressTrack));
      track.VerticalAlignment(MUX::VerticalAlignment::Center);
      MUXC::Border fill;
      fill.Width(std::round(64.0 * clamped));
      fill.Height(4.0);
      fill.CornerRadius(UniformRadius(2.0));
      fill.Background(Brush(kColorAccent));
      fill.HorizontalAlignment(MUX::HorizontalAlignment::Left);
      track.Child(fill);
      visual.progress = fill;
      MUXC::Grid::SetColumn(track, 0);
      st_grid.Children().Append(track);

      MUXC::TextBlock st_tb;
      visual.status = st_tb;
      st_tb.Text(Utf8ToWide(job.status));
      st_tb.FontFamily(UiFont());
      st_tb.FontSize(12.0);
      st_tb.Foreground(Brush(kColorTextPrimary));
      st_tb.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
      st_tb.VerticalAlignment(MUX::VerticalAlignment::Center);
      SetTooltipIfNonEmpty(st_tb, job.status);
      MUXC::Grid::SetColumn(st_tb, 1);
      st_grid.Children().Append(st_tb);

      MUXC::Grid::SetColumn(st_grid, 1);
      row.Children().Append(st_grid);
    } else {
      MUXC::TextBlock st_tb;
      visual.status = st_tb;
      st_tb.Text(Utf8ToWide(job.status));
      st_tb.FontFamily(UiFont());
      st_tb.FontSize(12.0);
      WUI::Color st_color = kColorTextPrimary;
      if (job.state == "done") {
        st_color = kStatusDoneFg;
      } else if (job.state == "error") {
        st_color = kColorDanger;
      } else if (job.state == "paused" || job.state == "none") {
        st_color = kColorTextSecondary;
      }
      st_tb.Foreground(Brush(st_color));
      st_tb.Padding(MUX::Thickness{8, 0, 8, 0});
      st_tb.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
      st_tb.VerticalAlignment(MUX::VerticalAlignment::Center);
      SetTooltipIfNonEmpty(st_tb, job.status);
      MUXC::Grid::SetColumn(st_tb, 1);
      row.Children().Append(st_tb);
    }

    auto make_cell_text = [&](int col_idx, const std::string& val) {
      MUXC::TextBlock tb;
      std::string display = val.empty() ? "--" : val;
      tb.Text(Utf8ToWide(display));
      tb.FontFamily(UiFont());
      tb.FontSize(12.0);
      tb.Foreground(Brush(kColorTextPrimary));
      tb.Padding(MUX::Thickness{8, 0, 8, 0});
      tb.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
      tb.VerticalAlignment(MUX::VerticalAlignment::Center);
      SetTooltipIfNonEmpty(tb, val);
      MUXC::Grid::SetColumn(tb, col_idx);
      row.Children().Append(tb);
    };
    make_cell_text(2, job.size);
    make_cell_text(3, job.source);
    make_cell_text(4, job.destination);

    // Col 5: Cancel / Resume button.
    if (job.resume || job.cancel) {
      MUXC::Button act_btn;
      visual.action = act_btn;
      act_btn.Height(24.0);
      act_btn.Padding(MUX::Thickness{8, 0, 8, 0});
      act_btn.Margin(MUX::Thickness{4, 0, 4, 0});
      act_btn.CornerRadius(UniformRadius(4.0));
      act_btn.BorderThickness(MUX::Thickness{0, 0, 0, 0});
      act_btn.FontFamily(UiFont());
      act_btn.FontSize(12.0);
      act_btn.VerticalAlignment(MUX::VerticalAlignment::Center);
      act_btn.HorizontalAlignment(MUX::HorizontalAlignment::Left);
      act_btn.Content(winrt::box_value(Utf8ToWide(
          job.resume ? inst.Label("resume", "Resume")
                     : inst.Label("cancel", "Cancel"))));
      act_btn.IsEnabled(inst.allowed);
      StyleFlatButton(act_btn, kColorTransparent, kColorAccentSoft,
                      kColorAccentSoft, kColorAccent, kColorAccentHover,
                      kColorAccentPressed);
      auto res = act_btn.Resources();
      res.Insert(winrt::box_value(L"ButtonBackgroundDisabled"),
                 Brush(kColorTransparent));
      res.Insert(winrt::box_value(L"ButtonForegroundDisabled"),
                 Brush(kColorActionDisabled));

      int64_t job_id = job.id;
      bool is_resume = job.resume;
      act_btn.Click([owner, job_id, is_resume](
                        winrt::Windows::Foundation::IInspectable const&,
                        MUX::RoutedEventArgs const&) {
        auto it = g_transfers.find(owner);
        if (it == g_transfers.end() || !it->second) return;
        auto& st = *it->second;
        if (!st.allowed) return;
        EmitFileTransferJobAction(st.owner_hwnd, st.session_id,
                                  is_resume ? "resume" : "cancel", &job_id);
      });
      MUXC::Grid::SetColumn(act_btn, 5);
      row.Children().Append(act_btn);
    }

    if (i < inst.job_visuals.size()) {
      children.SetAt(index, row);
      inst.job_visuals[i] = std::move(visual);
    } else {
      children.Append(row);
      inst.job_visuals.push_back(std::move(visual));
    }
  }
  while (children.Size() > inst.jobs.size()) children.RemoveAtEnd();
  inst.job_visuals.resize(inst.jobs.size());
}

void BrowsePane(FileTransferInstance& inst,
                FtSide side,
                const std::string& path,
                std::string_view navigation,
                const bool* hidden_override,
                const std::string* fallback) {
  if (inst.sending) {
    return;
  }
  if (side == FtSide::Remote && !inst.allowed) {
    return;
  }
  auto& pane = inst.Pane(side);
  FtPendingRequest req;
  req.id = inst.session_id + "-" + std::to_string(inst.next_request_seq++);
  req.hidden = hidden_override ? *hidden_override : pane.hidden;
  req.back = (navigation == "back");
  if (fallback && !fallback->empty()) {
    req.has_fallback = true;
    req.fallback = *fallback;
  }
  pane.has_pending = true;
  pane.pending = req;
  pane.error.clear();
  RefreshAllChrome(inst);

  EmitFileTransferReadDir(inst.owner_hwnd, inst.session_id,
                          side == FtSide::Local, req.id, path, pane.path,
                          req.hidden, navigation);
}

void StartPane(FileTransferInstance& inst,
               FtSide side,
               const MdJsonValue* opts) {
  auto& pane = inst.Pane(side);
  if (opts && opts->IsObject()) {
    pane.home = opts->GetString("home");
    if (pane.path.empty()) {
      pane.hidden = opts->GetBool("hidden", false);
    }
    std::string saved = opts->GetString("path");
    std::string target =
        pane.path.empty() ? (saved.empty() ? pane.home : saved) : pane.path;
    if (target.empty() && side == FtSide::Local && pane.is_windows) {
      target = "/";
    }
    std::string fallback;
    if (!pane.home.empty() && target != pane.home) {
      fallback = pane.home;
    } else if (side == FtSide::Local && pane.is_windows && target != "/") {
      fallback = "/";
    }
    BrowsePane(inst, side, target, "path", nullptr,
               fallback.empty() ? nullptr : &fallback);
  } else if (side == FtSide::Local && pane.is_windows) {
    BrowsePane(inst, side, "/");
  }
}

void SendFromPane(FileTransferInstance& inst, FtSide side) {
  if (!CanSendSide(inst, side)) {
    return;
  }
  auto& pane = inst.Pane(side);
  std::string entries_json = "[";
  bool first = true;
  for (const auto& row : pane.rows) {
    if (row.IsDrive() || pane.selection.find(row.name) == pane.selection.end()) {
      continue;
    }
    if (!first) {
      entries_json.push_back(',');
    }
    first = false;
    entries_json += "{\"name\":\"";
    entries_json += MdJsonEscape(row.name);
    entries_json += "\",\"entry_type\":";
    entries_json += std::to_string(row.entry_type);
    entries_json.push_back('}');
  }
  entries_json.push_back(']');
  if (first) {
    return;
  }

  inst.sending = true;
  inst.has_selected_side = true;
  inst.selected_side = side;
  RefreshAllChrome(inst);

  EmitFileTransferSendFiles(inst.owner_hwnd, inst.session_id,
                            side == FtSide::Local, entries_json);
}

void DismissActiveConflict(FileTransferInstance& inst) {
  if (inst.conflict_id.empty() || !inst.owner_hwnd) {
    return;
  }
  MdJsonValue dismiss_args;
  dismiss_args.type = MdJsonValue::Type::kObject;
  MdJsonValue ids;
  ids.type = MdJsonValue::Type::kArray;
  MdJsonValue id_val;
  id_val.type = MdJsonValue::Type::kString;
  id_val.string_val = inst.conflict_id;
  ids.array_val.push_back(std::move(id_val));
  dismiss_args.object_val.emplace("ids", std::move(ids));
  DismissNativeAlerts(inst.owner_hwnd, dismiss_args);
}

void ShowOwnerSystemMenu(std::shared_ptr<FileTransferInstance> transfer) {
  HWND owner_hwnd = transfer->owner_hwnd;
  if (!transfer->island_hwnd || !IsWindow(owner_hwnd)) {
    return;
  }
  HMENU menu = GetSystemMenu(owner_hwnd, FALSE);
  if (!menu) {
    return;
  }
  bool zoomed = IsZoomed(owner_hwnd) != FALSE;
  EnableMenuItem(menu, SC_RESTORE,
                 MF_BYCOMMAND | (zoomed ? MF_ENABLED : MF_GRAYED));
  EnableMenuItem(menu, SC_MOVE,
                 MF_BYCOMMAND | (zoomed ? MF_GRAYED : MF_ENABLED));
  EnableMenuItem(menu, SC_SIZE,
                 MF_BYCOMMAND | (zoomed ? MF_GRAYED : MF_ENABLED));
  EnableMenuItem(menu, SC_MINIMIZE, MF_BYCOMMAND | MF_ENABLED);
  EnableMenuItem(menu, SC_MAXIMIZE,
                 MF_BYCOMMAND | (zoomed ? MF_GRAYED : MF_ENABLED));
  EnableMenuItem(menu, SC_CLOSE, MF_BYCOMMAND | MF_ENABLED);

  POINT pt{};
  GetCursorPos(&pt);
  SetForegroundWindow(owner_hwnd);
  if (!transfer->island_hwnd) {
    return;
  }
  UINT cmd = TrackPopupMenu(menu, TPM_RIGHTBUTTON | TPM_RETURNCMD, pt.x, pt.y,
                            0, owner_hwnd, nullptr);
  if (cmd != 0 && transfer->island_hwnd) {
    PostMessageW(owner_hwnd, WM_SYSCOMMAND, cmd, 0);
  }
}

LRESULT CALLBACK FileTransferIslandSubclassProc(HWND hwnd,
                                                UINT msg,
                                                WPARAM wparam,
                                                LPARAM lparam,
                                                UINT_PTR id,
                                                DWORD_PTR data) {
  auto* inst = reinterpret_cast<FileTransferInstance*>(data);
  if (msg == WM_NCDESTROY) {
    RemoveWindowSubclass(hwnd, &FileTransferIslandSubclassProc, id);
    inst->island_hwnd = nullptr;
  }

  if (msg == WM_NCHITTEST && IsWindow(inst->owner_hwnd)) {
    POINT pt{static_cast<LONG>(static_cast<SHORT>(LOWORD(lparam))),
             static_cast<LONG>(static_cast<SHORT>(HIWORD(lparam)))};
    POINT client_pt = pt;
    ScreenToClient(inst->owner_hwnd, &client_pt);
    RECT client{};
    if (GetClientRect(inst->owner_hwnd, &client)) {
      UINT dpi = QueryHwndDpiFt(inst->owner_hwnd);
      int client_w = static_cast<int>(client.right - client.left);
      int title_h = MulDiv(static_cast<int>(kTitleBarLogicalHeight),
                           static_cast<int>(dpi), 96);
      int top_edge = MulDiv(kTopResizeLogicalPx, static_cast<int>(dpi), 96);
      int cap_w = MulDiv(static_cast<int>(kCaptionButtonLogicalWidth),
                         static_cast<int>(dpi), 96);
      if (!IsZoomed(inst->owner_hwnd) && client_pt.y >= 0 &&
          client_pt.y < top_edge) {
        return HTTRANSPARENT;
      }
      int max_left = client_w - 2 * cap_w;
      int max_right = client_w - cap_w;
      if (MdWindowsBuild() >= 22000 && client_pt.x >= max_left &&
          client_pt.x < max_right && client_pt.y >= 0 && client_pt.y < title_h) {
        return HTTRANSPARENT;
      }
    }
  }
  return DefSubclassProc(hwnd, msg, wparam, lparam);
}

// Programmatic fallback tree if FileTransferWindow.xaml fails to parse at
// runtime. Uses identical x:Name identifiers so BindControls() works unchanged.
MUXC::Grid BuildFallbackFileTransferTree() {
  MUXC::Grid root;
  root.Name(L"FileTransferRoot");
  root.RequestedTheme(MUX::ElementTheme::Light);
  root.Background(Brush(kPageBg));

  MUXC::RowDefinition r0;
  r0.Height(MUX::GridLength{kTitleBarLogicalHeight, MUX::GridUnitType::Pixel});
  MUXC::RowDefinition r1;
  r1.Height(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  root.RowDefinitions().Append(r0);
  root.RowDefinitions().Append(r1);

  // Title bar.
  MUXC::Grid title_bar;
  title_bar.Name(L"TitleBarGrid");
  title_bar.Background(Brush(kTitleBgActive));
  MUXC::Grid::SetRow(title_bar, 0);

  MUXC::Grid drag;
  drag.Name(L"TitleDragArea");
  drag.Background(Brush(kColorTransparent));
  MUXC::ColumnDefinition tc0, tc1, tc2, tc3;
  tc0.Width(MUX::GridLength{46.0, MUX::GridUnitType::Pixel});
  tc1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  tc2.Width(MUX::GridLengthHelper::Auto());
  tc3.Width(MUX::GridLengthHelper::Auto());
  drag.ColumnDefinitions().Append(tc0);
  drag.ColumnDefinitions().Append(tc1);
  drag.ColumnDefinitions().Append(tc2);
  drag.ColumnDefinitions().Append(tc3);

  MUXC::Border brand;
  brand.Name(L"BrandIconHost");
  brand.Width(20.0);
  brand.Height(20.0);
  MUXC::Grid::SetColumn(brand, 0);
  drag.Children().Append(brand);

  MUXC::TextBlock title_tb;
  title_tb.Name(L"TitleText");
  title_tb.FontFamily(UiFont());
  title_tb.FontSize(13.0);
  title_tb.FontWeight(kWeightSemiBold);
  title_tb.Foreground(Brush(kTitleText));
  title_tb.VerticalAlignment(MUX::VerticalAlignment::Center);
  MUXC::Grid::SetColumn(title_tb, 1);
  drag.Children().Append(title_tb);

  MUXC::Border conn_badge;
  conn_badge.Name(L"ConnectionBadge");
  conn_badge.Visibility(MUX::Visibility::Collapsed);
  conn_badge.Background(Brush(kColorDangerSoft));
  conn_badge.CornerRadius(UniformRadius(4.0));
  conn_badge.Padding(MUX::Thickness{8, 2, 8, 2});
  conn_badge.VerticalAlignment(MUX::VerticalAlignment::Center);
  MUXC::TextBlock conn_tb;
  conn_tb.Name(L"ConnectionText");
  conn_tb.FontFamily(UiFont());
  conn_tb.FontSize(12.0);
  conn_tb.Foreground(Brush(kColorErrorText));
  conn_badge.Child(conn_tb);
  MUXC::Grid::SetColumn(conn_badge, 2);
  drag.Children().Append(conn_badge);

  MUXC::StackPanel cap_panel;
  cap_panel.Orientation(MUXC::Orientation::Horizontal);
  MUXC::Grid::SetColumn(cap_panel, 3);
  auto make_cap = [&](const wchar_t* name, const wchar_t* glyph,
                      const wchar_t* glyph_name) {
    MUXC::Button btn;
    btn.Name(name);
    btn.Width(kCaptionButtonLogicalWidth);
    btn.Height(kTitleBarLogicalHeight);
    btn.Padding(MUX::Thickness{0, 0, 0, 0});
    btn.BorderThickness(MUX::Thickness{0, 0, 0, 0});
    btn.CornerRadius(UniformRadius(0.0));
    MUXC::FontIcon fi;
    if (glyph_name) fi.Name(glyph_name);
    fi.FontFamily(IconFont());
    fi.Glyph(glyph);
    fi.FontSize(10.0);
    btn.Content(fi);
    cap_panel.Children().Append(btn);
  };
  make_cap(L"MinimizeButton", L"\uE921", nullptr);
  make_cap(L"MaximizeButton", L"\uE922", L"MaximizeGlyph");
  make_cap(L"CloseButton", L"\uE8BB", nullptr);
  drag.Children().Append(cap_panel);
  title_bar.Children().Append(drag);
  root.Children().Append(title_bar);

  // Body.
  MUXC::Grid body;
  body.Name(L"BodyGrid");
  body.Padding(MUX::Thickness{20, 12, 20, 16});
  body.RowSpacing(14.0);
  MUXC::Grid::SetRow(body, 1);
  MUXC::RowDefinition br0, br1;
  br0.Height(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  br1.Height(MUX::GridLength{196.0, MUX::GridUnitType::Pixel});
  body.RowDefinitions().Append(br0);
  body.RowDefinitions().Append(br1);

  MUXC::Grid panes;
  panes.ColumnSpacing(20.0);
  MUXC::RowDefinition pr0, pr1;
  pr0.Height(MUX::GridLength{44.0, MUX::GridUnitType::Pixel});
  pr1.Height(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  panes.RowDefinitions().Append(pr0);
  panes.RowDefinitions().Append(pr1);
  for (int i = 0; i < 2; ++i) {
    MUXC::ColumnDefinition pc;
    pc.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
    panes.ColumnDefinitions().Append(pc);
  }

  auto build_pane = [&](bool is_local) {
    std::wstring pfx = is_local ? L"Local" : L"Remote";
    int col = is_local ? 0 : 1;

    // Header row.
    MUXC::Grid hdr;
    MUXC::Grid::SetRow(hdr, 0);
    MUXC::Grid::SetColumn(hdr, col);
    MUXC::ColumnDefinition hc0, hc1;
    hc0.Width(is_local ? MUX::GridLength{1.0, MUX::GridUnitType::Star}
                       : MUX::GridLengthHelper::Auto());
    hc1.Width(is_local ? MUX::GridLengthHelper::Auto()
                       : MUX::GridLength{1.0, MUX::GridUnitType::Star});
    hdr.ColumnDefinitions().Append(hc0);
    hdr.ColumnDefinitions().Append(hc1);

    MUXC::StackPanel info;
    info.Orientation(MUXC::Orientation::Horizontal);
    info.Spacing(8.0);
    info.VerticalAlignment(MUX::VerticalAlignment::Center);
    if (!is_local) {
      info.HorizontalAlignment(MUX::HorizontalAlignment::Right);
    }
    MUXC::Grid::SetColumn(info, is_local ? 0 : 1);

    MUXC::TextBlock name_tb;
    name_tb.Name(pfx + L"NameText");
    name_tb.FontFamily(UiFont());
    name_tb.FontSize(20.0);
    name_tb.FontWeight(kWeightBold);
    name_tb.Foreground(Brush(kColorTextPrimary));

    MUXC::Border badge;
    badge.Background(Brush(is_local ? kLocalBadgeBg : kRemoteBadgeBg));
    badge.CornerRadius(UniformRadius(3.0));
    badge.Padding(MUX::Thickness{6, 2, 6, 2});
    MUXC::TextBlock badge_tb;
    badge_tb.Name(pfx + L"BadgeText");
    badge_tb.FontFamily(UiFont());
    badge_tb.FontSize(12.0);
    badge_tb.Foreground(Brush(is_local ? kColorTextSecondary : kStatusDoneFg));
    badge.Child(badge_tb);

    MUXC::TextBlock sel_tb;
    sel_tb.Name(pfx + L"SelectedText");
    sel_tb.FontFamily(UiFont());
    sel_tb.FontSize(12.0);
    sel_tb.Foreground(Brush(kColorTextMuted));

    if (is_local) {
      info.Children().Append(name_tb);
      info.Children().Append(badge);
      info.Children().Append(sel_tb);
    } else {
      info.Children().Append(sel_tb);
      info.Children().Append(badge);
      info.Children().Append(name_tb);
    }
    hdr.Children().Append(info);

    MUXC::Button send_btn;
    send_btn.Name(pfx + L"SendButton");
    send_btn.Height(28.0);
    send_btn.MinWidth(74.0);
    send_btn.Padding(MUX::Thickness{12, 0, 12, 0});
    send_btn.CornerRadius(UniformRadius(4.0));
    send_btn.IsEnabled(false);
    MUXC::StackPanel sp;
    sp.Orientation(MUXC::Orientation::Horizontal);
    sp.Spacing(5.0);
    MUXC::TextBlock slbl;
    slbl.Name(pfx + L"SendLabel");
    slbl.FontFamily(UiFont());
    slbl.FontSize(13.0);
    MUXC::FontIcon sico;
    sico.FontFamily(IconFont());
    sico.Glyph(is_local ? L"\uE72A" : L"\uE72B");
    sico.FontSize(11.0);
    if (is_local) {
      sp.Children().Append(slbl);
      sp.Children().Append(sico);
    } else {
      sp.Children().Append(sico);
      sp.Children().Append(slbl);
    }
    send_btn.Content(sp);
    MUXC::Grid::SetColumn(send_btn, is_local ? 1 : 0);
    hdr.Children().Append(send_btn);
    panes.Children().Append(hdr);

    // Card.
    MUXC::Border card;
    card.Name(pfx + L"PaneCard");
    card.Background(Brush(kColorWhite));
    card.BorderBrush(Brush(kPaneBorderNormal));
    card.BorderThickness(MUX::Thickness{1, 1, 1, 1});
    card.CornerRadius(UniformRadius(4.0));
    MUXC::Grid::SetRow(card, 1);
    MUXC::Grid::SetColumn(card, col);

    MUXC::Grid cg;
    MUXC::RowDefinition cr0, cr1, cr2, cr3;
    cr0.Height(MUX::GridLengthHelper::Auto());
    cr1.Height(MUX::GridLengthHelper::Auto());
    cr2.Height(MUX::GridLength{28.0, MUX::GridUnitType::Pixel});
    cr3.Height(MUX::GridLength{1.0, MUX::GridUnitType::Star});
    cg.RowDefinitions().Append(cr0);
    cg.RowDefinitions().Append(cr1);
    cg.RowDefinitions().Append(cr2);
    cg.RowDefinitions().Append(cr3);

    // Toolbar.
    MUXC::Grid tb;
    tb.Padding(MUX::Thickness{8, 6, 8, 6});
    tb.ColumnSpacing(4.0);
    MUXC::ColumnDefinition bc0, bc1, bc2;
    bc0.Width(MUX::GridLengthHelper::Auto());
    bc1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
    bc2.Width(MUX::GridLengthHelper::Auto());
    tb.ColumnDefinitions().Append(bc0);
    tb.ColumnDefinitions().Append(bc1);
    tb.ColumnDefinitions().Append(bc2);

    auto make_icon_btn = [&](const std::wstring& n, const wchar_t* glyph,
                             const std::wstring& gname = {}) {
      MUXC::Button b;
      b.Name(n);
      b.Width(32.0);
      b.Height(32.0);
      b.Padding(MUX::Thickness{0, 0, 0, 0});
      b.CornerRadius(UniformRadius(4.0));
      MUXC::FontIcon fi;
      if (!gname.empty()) fi.Name(gname);
      fi.FontFamily(IconFont());
      fi.Glyph(glyph);
      fi.FontSize(14.0);
      b.Content(fi);
      return b;
    };

    MUXC::StackPanel left_btns;
    left_btns.Orientation(MUXC::Orientation::Horizontal);
    left_btns.Spacing(2.0);
    left_btns.Children().Append(make_icon_btn(pfx + L"BackButton", L"\uE72B"));
    left_btns.Children().Append(make_icon_btn(pfx + L"UpButton", L"\uE74A"));
    left_btns.Children().Append(make_icon_btn(pfx + L"HomeButton", L"\uE80F"));
    left_btns.Children().Append(
        make_icon_btn(pfx + L"DrivesButton", L"\uE7F4"));
    MUXC::Grid::SetColumn(left_btns, 0);
    tb.Children().Append(left_btns);

    MUXC::TextBox path_box;
    path_box.Name(pfx + L"PathBox");
    path_box.Height(32.0);
    path_box.FontFamily(UiFont());
    path_box.FontSize(13.0);
    path_box.BorderBrush(Brush(kPathBorder));
    path_box.CornerRadius(UniformRadius(4.0));
    MUXC::Grid::SetColumn(path_box, 1);
    tb.Children().Append(path_box);

    MUXC::StackPanel right_btns;
    right_btns.Orientation(MUXC::Orientation::Horizontal);
    right_btns.Spacing(2.0);
    right_btns.Children().Append(
        make_icon_btn(pfx + L"RefreshButton", L"\uE72C"));
    right_btns.Children().Append(
        make_icon_btn(pfx + L"HiddenButton", L"\uE7B3", pfx + L"HiddenGlyph"));
    MUXC::Grid::SetColumn(right_btns, 2);
    tb.Children().Append(right_btns);
    MUXC::Grid::SetRow(tb, 0);
    cg.Children().Append(tb);

    // Error banner.
    MUXC::Border err_b;
    err_b.Name(pfx + L"ErrorBanner");
    err_b.Visibility(MUX::Visibility::Collapsed);
    err_b.Background(Brush(kColorDangerSoft));
    err_b.Padding(MUX::Thickness{10, 4, 10, 5});
    MUXC::TextBlock err_t;
    err_t.Name(pfx + L"ErrorText");
    err_t.FontFamily(UiFont());
    err_t.FontSize(12.0);
    err_t.Foreground(Brush(kColorErrorText));
    err_b.Child(err_t);
    MUXC::Grid::SetRow(err_b, 1);
    cg.Children().Append(err_b);

    // List header.
    MUXC::Border lh;
    lh.Background(Brush(kTableHeaderBg));
    lh.BorderBrush(Brush(kPaneBorderNormal));
    lh.BorderThickness(MUX::Thickness{0, 1, 0, 1});
    MUXC::Grid lhg;
    MUXC::ColumnDefinition lc0, lc1, lc2, lc3;
    lc0.Width(MUX::GridLength{34.0, MUX::GridUnitType::Pixel});
    lc1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
    lc2.Width(MUX::GridLength{136.0, MUX::GridUnitType::Pixel});
    lc3.Width(MUX::GridLength{84.0, MUX::GridUnitType::Pixel});
    lhg.ColumnDefinitions().Append(lc0);
    lhg.ColumnDefinitions().Append(lc1);
    lhg.ColumnDefinitions().Append(lc2);
    lhg.ColumnDefinitions().Append(lc3);

    MUXC::CheckBox sa;
    sa.Name(pfx + L"SelectAllBox");
    sa.MinWidth(0.0);
    sa.Padding(MUX::Thickness{0, 0, 0, 0});
    sa.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    sa.VerticalAlignment(MUX::VerticalAlignment::Center);
    MUXC::Grid::SetColumn(sa, 0);
    lhg.Children().Append(sa);

    auto make_hdr_lbl = [&](int c, const std::wstring& n) {
      MUXC::TextBlock t;
      t.Name(n);
      t.FontFamily(UiFont());
      t.FontSize(12.0);
      t.Foreground(Brush(kTableHeaderFg));
      t.Padding(MUX::Thickness{7, 0, 7, 0});
      t.VerticalAlignment(MUX::VerticalAlignment::Center);
      MUXC::Grid::SetColumn(t, c);
      lhg.Children().Append(t);
    };
    make_hdr_lbl(1, pfx + L"HeaderName");
    make_hdr_lbl(2, pfx + L"HeaderModified");
    make_hdr_lbl(3, pfx + L"HeaderSize");
    lh.Child(lhg);
    MUXC::Grid::SetRow(lh, 2);
    cg.Children().Append(lh);

    // List body.
    MUXC::Grid lb;
    MUXC::ScrollViewer sv;
    sv.Name(pfx + L"ListScroll");
    MUXC::StackPanel rh;
    rh.Name(pfx + L"RowsHost");
    sv.Content(rh);
    lb.Children().Append(sv);

    MUXC::TextBlock emp;
    emp.Name(pfx + L"EmptyText");
    emp.FontFamily(UiFont());
    emp.FontSize(13.0);
    emp.Foreground(Brush(kColorTextMuted));
    emp.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    emp.VerticalAlignment(MUX::VerticalAlignment::Center);
    emp.Visibility(MUX::Visibility::Collapsed);
    lb.Children().Append(emp);

    MUXC::ProgressRing ring;
    ring.Name(pfx + L"LoadingRing");
    ring.Width(24.0);
    ring.Height(24.0);
    ring.IsActive(false);
    ring.Visibility(MUX::Visibility::Collapsed);
    ring.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    ring.VerticalAlignment(MUX::VerticalAlignment::Center);
    lb.Children().Append(ring);

    MUXC::Grid::SetRow(lb, 3);
    cg.Children().Append(lb);
    card.Child(cg);
    panes.Children().Append(card);
  };
  build_pane(true);
  build_pane(false);
  MUXC::Grid::SetRow(panes, 0);
  body.Children().Append(panes);

  // Queue card.
  MUXC::Border qcard;
  qcard.Name(L"QueueCard");
  qcard.Background(Brush(kColorWhite));
  qcard.BorderBrush(Brush(kPaneBorderNormal));
  qcard.BorderThickness(MUX::Thickness{1, 1, 1, 1});
  qcard.CornerRadius(UniformRadius(4.0));
  MUXC::Grid::SetRow(qcard, 1);

  MUXC::Grid qg;
  MUXC::RowDefinition qr0, qr1, qr2;
  qr0.Height(MUX::GridLength{40.0, MUX::GridUnitType::Pixel});
  qr1.Height(MUX::GridLength{28.0, MUX::GridUnitType::Pixel});
  qr2.Height(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  qg.RowDefinitions().Append(qr0);
  qg.RowDefinitions().Append(qr1);
  qg.RowDefinitions().Append(qr2);

  MUXC::Grid qhdr;
  qhdr.Padding(MUX::Thickness{14, 0, 14, 0});
  MUXC::ColumnDefinition qhc0, qhc1, qhc2;
  qhc0.Width(MUX::GridLengthHelper::Auto());
  qhc1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  qhc2.Width(MUX::GridLengthHelper::Auto());
  qhdr.ColumnDefinitions().Append(qhc0);
  qhdr.ColumnDefinitions().Append(qhc1);
  qhdr.ColumnDefinitions().Append(qhc2);

  MUXC::TextBlock qtitle;
  qtitle.Name(L"QueueTitleText");
  qtitle.FontFamily(UiFont());
  qtitle.FontSize(14.0);
  qtitle.FontWeight(kWeightSemiBold);
  qtitle.Foreground(Brush(kColorTextPrimary));
  qtitle.VerticalAlignment(MUX::VerticalAlignment::Center);
  MUXC::Grid::SetColumn(qtitle, 0);
  qhdr.Children().Append(qtitle);

  MUXC::StackPanel qbtns;
  qbtns.Orientation(MUXC::Orientation::Horizontal);
  qbtns.Spacing(4.0);
  qbtns.VerticalAlignment(MUX::VerticalAlignment::Center);
  auto add_qbtn = [&](const wchar_t* n) {
    MUXC::Button b;
    b.Name(n);
    b.Height(26.0);
    b.Padding(MUX::Thickness{8, 0, 8, 0});
    b.FontFamily(UiFont());
    b.FontSize(12.0);
    b.IsEnabled(false);
    qbtns.Children().Append(b);
  };
  add_qbtn(L"ResumeAllButton");
  add_qbtn(L"CancelAllButton");
  add_qbtn(L"ClearFinishedButton");
  MUXC::Grid::SetColumn(qbtns, 2);
  qhdr.Children().Append(qbtns);
  MUXC::Grid::SetRow(qhdr, 0);
  qg.Children().Append(qhdr);

  MUXC::Border qth;
  qth.Background(Brush(kTableHeaderBg));
  qth.BorderBrush(Brush(kPaneBorderNormal));
  qth.BorderThickness(MUX::Thickness{0, 1, 0, 1});
  MUXC::Grid qthg;
  static constexpr double kQW[6] = {4.0, 4.0, 2.0, 4.0, 4.0, 2.0};
  static constexpr const wchar_t* kQH[6] = {
      L"QueueHeaderName",   L"QueueHeaderStatus",
      L"QueueHeaderSize",   L"QueueHeaderSource",
      L"QueueHeaderDestination", L"QueueHeaderAction"};
  for (int i = 0; i < 6; ++i) {
    MUXC::ColumnDefinition c;
    c.Width(MUX::GridLength{kQW[i], MUX::GridUnitType::Star});
    qthg.ColumnDefinitions().Append(c);
    MUXC::TextBlock t;
    t.Name(kQH[i]);
    t.FontFamily(UiFont());
    t.FontSize(12.0);
    t.Foreground(Brush(kTableHeaderFg));
    t.Padding(MUX::Thickness{8, 0, 8, 0});
    t.VerticalAlignment(MUX::VerticalAlignment::Center);
    MUXC::Grid::SetColumn(t, i);
    qthg.Children().Append(t);
  }
  qth.Child(qthg);
  MUXC::Grid::SetRow(qth, 1);
  qg.Children().Append(qth);

  MUXC::Grid qbody;
  MUXC::ScrollViewer qsv;
  qsv.Name(L"QueueScroll");
  MUXC::StackPanel qrh;
  qrh.Name(L"QueueRowsHost");
  qsv.Content(qrh);
  qbody.Children().Append(qsv);
  MUXC::TextBlock qemp;
  qemp.Name(L"QueueEmptyText");
  qemp.FontFamily(UiFont());
  qemp.FontSize(12.0);
  qemp.Foreground(Brush(kColorTextMuted));
  qemp.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  qemp.VerticalAlignment(MUX::VerticalAlignment::Center);
  qbody.Children().Append(qemp);
  MUXC::Grid::SetRow(qbody, 2);
  qg.Children().Append(qbody);

  qcard.Child(qg);
  body.Children().Append(qcard);
  root.Children().Append(body);
  return root;
}

namespace DT = winrt::Windows::ApplicationModel::DataTransfer;

bool CanDropFiles(const FileTransferInstance& inst) {
  const auto& remote = inst.Pane(FtSide::Remote);
  return inst.allowed && !inst.sending && inst.conflict_id.empty() &&
         !remote.has_pending && !remote.path.empty() &&
         !(remote.is_windows && remote.path == "/");
}

winrt::fire_and_forget DropLocalFiles(std::shared_ptr<FileTransferInstance> inst,
                                     MUX::DragEventArgs args) {
  auto deferral = args.GetDeferral();
  try {
    const auto destination = inst->Pane(FtSide::Remote).path;
    auto items = co_await args.DataView().GetStorageItemsAsync();
    auto it = g_transfers.find(inst->owner_hwnd);
    if (it != g_transfers.end() && it->second == inst && CanDropFiles(*inst) &&
        inst->Pane(FtSide::Remote).path == destination) {
      std::string entries = "[";
      for (const auto& item : items) {
        auto path = item.Path();
        if (path.empty()) continue;
        if (entries.size() > 1) entries += ',';
        entries += "{\"dropPath\":\"" + MdJsonEscape(winrt::to_string(path)) + "\"}";
      }
      if (entries.size() > 1) {
        entries += ']';
        args.AcceptedOperation(DT::DataPackageOperation::Copy);
        inst->sending = true;
        RefreshAllChrome(*inst);
        EmitFileTransferSendFiles(inst->owner_hwnd, inst->session_id, true, entries);
      }
    }
  } catch (const winrt::hresult_error& e) {
    LogDebug(winrt::to_string(e.message()).c_str());
  }
  deferral.Complete();
}

void BindPaneControls(FileTransferInstance& inst,
                      MUXC::Grid const& root,
                      FtSide side) {
  auto& pane = inst.Pane(side);
  auto& ui = pane.ui;
  std::wstring pfx = (side == FtSide::Local) ? L"Local" : L"Remote";

  auto find = [&](const std::wstring& suffix) {
    return root.FindName(pfx + suffix);
  };
  ui.card = find(L"PaneCard").try_as<MUXC::Border>();
  ui.send_btn = find(L"SendButton").try_as<MUXC::Button>();
  ui.send_label = find(L"SendLabel").try_as<MUXC::TextBlock>();
  ui.name_text = find(L"NameText").try_as<MUXC::TextBlock>();
  ui.badge_text = find(L"BadgeText").try_as<MUXC::TextBlock>();
  ui.selected_text = find(L"SelectedText").try_as<MUXC::TextBlock>();
  ui.back_btn = find(L"BackButton").try_as<MUXC::Button>();
  ui.up_btn = find(L"UpButton").try_as<MUXC::Button>();
  ui.home_btn = find(L"HomeButton").try_as<MUXC::Button>();
  ui.drives_btn = find(L"DrivesButton").try_as<MUXC::Button>();
  ui.path_box = find(L"PathBox").try_as<MUXC::TextBox>();
  ui.refresh_btn = find(L"RefreshButton").try_as<MUXC::Button>();
  ui.hidden_btn = find(L"HiddenButton").try_as<MUXC::Button>();
  ui.hidden_glyph = find(L"HiddenGlyph").try_as<MUXC::FontIcon>();
  ui.error_banner = find(L"ErrorBanner").try_as<MUXC::Border>();
  ui.error_text = find(L"ErrorText").try_as<MUXC::TextBlock>();
  ui.select_all_box = find(L"SelectAllBox").try_as<MUXC::CheckBox>();
  ui.header_name = find(L"HeaderName").try_as<MUXC::TextBlock>();
  ui.header_modified = find(L"HeaderModified").try_as<MUXC::TextBlock>();
  ui.header_size = find(L"HeaderSize").try_as<MUXC::TextBlock>();
  ui.list_scroll = find(L"ListScroll").try_as<MUXC::ScrollViewer>();
  BindPaneRows(inst, side);
  ui.empty_text = find(L"EmptyText").try_as<MUXC::TextBlock>();
  ui.loading_ring = find(L"LoadingRing").try_as<MUXC::ProgressRing>();

  // Apply localized labels and tooltips.
  if (ui.badge_text) {
    ui.badge_text.Text(Utf8ToWide(
        side == FtSide::Local ? inst.Label("local", "\xE6\x9C\xAC\xE6\x9C\xBA")
                              : inst.Label("remote", "\xE8\xBF\x9C\xE7\xAB\xAF")));
  }
  if (ui.name_text) {
    const std::string& nm =
        (side == FtSide::Local) ? inst.local_name : inst.remote_name;
    ui.name_text.Text(Utf8ToWide(
        nm.empty() ? inst.Label(side == FtSide::Local ? "local" : "remote")
                   : nm));
  }
  if (ui.send_label) {
    ui.send_label.Text(Utf8ToWide(inst.Label("send", "\xE5\x8F\x91\xE9\x80\x81")));
  }
  if (ui.send_btn) {
    StylePrimarySendButton(ui.send_btn, false);
    SetTooltipIfNonEmpty(ui.send_btn, inst.Label("send"));
    SetA11yName(ui.send_btn, inst.Label("send"));
  }
  if (ui.header_name) {
    ui.header_name.Text(Utf8ToWide(inst.Label("name")));
  }
  if (ui.header_modified) {
    ui.header_modified.Text(Utf8ToWide(inst.Label("modified")));
  }
  if (ui.header_size) {
    ui.header_size.Text(Utf8ToWide(inst.Label("size")));
  }
  if (ui.empty_text) {
    ui.empty_text.Text(
        Utf8ToWide(inst.Label("empty", "\xE6\x9A\x82\xE6\x97\xA0\xE6\x96\x87\xE4\xBB\xB6")));
  }

  StyleToolIconButton(ui.back_btn);
  StyleToolIconButton(ui.up_btn);
  StyleToolIconButton(ui.home_btn);
  StyleToolIconButton(ui.drives_btn);
  StyleToolIconButton(ui.refresh_btn);
  StyleToolIconButton(ui.hidden_btn);

  SetTooltipIfNonEmpty(ui.back_btn, inst.Label("back"));
  SetTooltipIfNonEmpty(ui.up_btn, inst.Label("up"));
  SetTooltipIfNonEmpty(ui.home_btn, inst.Label("home"));
  SetTooltipIfNonEmpty(ui.drives_btn, inst.Label("drives", "This PC"));
  SetTooltipIfNonEmpty(ui.refresh_btn, inst.Label("refresh"));
  SetTooltipIfNonEmpty(ui.hidden_btn, inst.Label("hidden"));
  SetA11yName(ui.back_btn, inst.Label("back"));
  SetA11yName(ui.up_btn, inst.Label("up"));
  SetA11yName(ui.home_btn, inst.Label("home"));
  SetA11yName(ui.drives_btn, inst.Label("drives", "This PC"));
  SetA11yName(ui.refresh_btn, inst.Label("refresh"));
  SetA11yName(ui.hidden_btn, inst.Label("hidden"));
  if (ui.select_all_box && inst.labels.count("selectAll")) {
    const auto label = inst.Label("selectAll");
    SetTooltipIfNonEmpty(ui.select_all_box, label);
    SetA11yName(ui.select_all_box, label);
  }

  HWND owner = inst.owner_hwnd;
  if (side == FtSide::Remote && ui.card) {
    ui.card.AllowDrop(true);
    ui.card.DragOver([owner](auto const&, MUX::DragEventArgs const& args) {
      auto it = g_transfers.find(owner);
      const bool accept = it != g_transfers.end() && CanDropFiles(*it->second) &&
          args.DataView().Contains(DT::StandardDataFormats::StorageItems());
      args.AcceptedOperation(accept ? DT::DataPackageOperation::Copy
                                    : DT::DataPackageOperation::None);
      args.Handled(true);
    });
    ui.card.Drop([owner](auto const&, MUX::DragEventArgs const& args) {
      args.Handled(true);
      auto it = g_transfers.find(owner);
      if (it != g_transfers.end() && CanDropFiles(*it->second) &&
          args.DataView().Contains(DT::StandardDataFormats::StorageItems())) {
        DropLocalFiles(it->second, args);
      }
    });
  }
  if (ui.send_btn) {
    ui.send_click = ui.send_btn.Click(
        winrt::auto_revoke,
        [owner, side](winrt::Windows::Foundation::IInspectable const&,
                      MUX::RoutedEventArgs const&) {
          auto it = g_transfers.find(owner);
          if (it != g_transfers.end() && it->second) {
            SendFromPane(*it->second, side);
          }
        });
  }
  if (ui.back_btn) {
    ui.back_click = ui.back_btn.Click(
        winrt::auto_revoke,
        [owner, side](winrt::Windows::Foundation::IInspectable const&,
                      MUX::RoutedEventArgs const&) {
          auto it = g_transfers.find(owner);
          if (it == g_transfers.end() || !it->second) return;
          auto& st = *it->second;
          auto& p = st.Pane(side);
          if (p.history.empty()) return;
          std::string prev = p.history.back();
          BrowsePane(st, side, prev, "back");
        });
  }
  if (ui.up_btn) {
    ui.up_click = ui.up_btn.Click(
        winrt::auto_revoke,
        [owner, side](winrt::Windows::Foundation::IInspectable const&,
                      MUX::RoutedEventArgs const&) {
          auto it = g_transfers.find(owner);
          if (it != g_transfers.end() && it->second) {
            BrowsePane(*it->second, side, "", "parent");
          }
        });
  }
  if (ui.home_btn) {
    ui.home_click = ui.home_btn.Click(
        winrt::auto_revoke,
        [owner, side](winrt::Windows::Foundation::IInspectable const&,
                      MUX::RoutedEventArgs const&) {
          auto it = g_transfers.find(owner);
          if (it != g_transfers.end() && it->second) {
            auto& st = *it->second;
            BrowsePane(st, side, st.Pane(side).home, "path");
          }
        });
  }
  if (ui.drives_btn) {
    ui.drives_click = ui.drives_btn.Click(
        winrt::auto_revoke,
        [owner, side](winrt::Windows::Foundation::IInspectable const&,
                      MUX::RoutedEventArgs const&) {
          auto it = g_transfers.find(owner);
          if (it != g_transfers.end() && it->second) {
            BrowsePane(*it->second, side, "/", "path");
          }
        });
  }
  if (ui.refresh_btn) {
    ui.refresh_click = ui.refresh_btn.Click(
        winrt::auto_revoke,
        [owner, side](winrt::Windows::Foundation::IInspectable const&,
                      MUX::RoutedEventArgs const&) {
          auto it = g_transfers.find(owner);
          if (it != g_transfers.end() && it->second) {
            auto& st = *it->second;
            auto& p = st.Pane(side);
            if (!p.path.empty()) {
              BrowsePane(st, side, p.path, "path");
            }
          }
        });
  }
  if (ui.hidden_btn) {
    ui.hidden_click = ui.hidden_btn.Click(
        winrt::auto_revoke,
        [owner, side](winrt::Windows::Foundation::IInspectable const&,
                      MUX::RoutedEventArgs const&) {
          auto it = g_transfers.find(owner);
          if (it != g_transfers.end() && it->second) {
            auto& st = *it->second;
            auto& p = st.Pane(side);
            if (!p.path.empty()) {
              bool next = !(p.has_pending ? p.pending.hidden : p.hidden);
              BrowsePane(st, side, p.path, "path", &next);
            }
          }
        });
  }
  if (ui.path_box) {
    ui.path_got_focus = ui.path_box.GotFocus(
        winrt::auto_revoke,
        [owner, side](winrt::Windows::Foundation::IInspectable const&,
                      MUX::RoutedEventArgs const&) {
          auto it = g_transfers.find(owner);
          if (it != g_transfers.end() && it->second) {
            it->second->has_selected_side = true;
            it->second->selected_side = side;
            RefreshAllChrome(*it->second);
          }
        });
    ui.path_key_down = ui.path_box.KeyDown(
        winrt::auto_revoke,
        [owner, side](winrt::Windows::Foundation::IInspectable const& sender,
                      MUXI::KeyRoutedEventArgs const& args) {
          if (args.Key() != WS::VirtualKey::Enter) return;
          args.Handled(true);
          auto it = g_transfers.find(owner);
          if (it == g_transfers.end() || !it->second) return;
          auto& st = *it->second;
          auto box = sender.try_as<MUXC::TextBox>();
          if (!box) return;
          std::string raw = WideToUtf8(box.Text());
          // Trim whitespace.
          size_t a = 0;
          while (a < raw.size() && (raw[a] == ' ' || raw[a] == '\t')) ++a;
          size_t b = raw.size();
          while (b > a && (raw[b - 1] == ' ' || raw[b - 1] == '\t')) --b;
          std::string target = raw.substr(a, b - a);
          if (target.empty()) return;
          if (st.Pane(side).is_windows &&
              (target == st.Label("drives", "This PC") || target == "This PC")) {
            target = "/";
          }
          BrowsePane(st, side, target, "path");
        });
  }
  if (ui.select_all_box) {
    auto on_select_all = [owner, side](bool checked) {
      auto it = g_transfers.find(owner);
      if (it == g_transfers.end() || !it->second) return;
      auto& st = *it->second;
      auto& p = st.Pane(side);
      if (p.updating_ui || st.sending ||
          (side == FtSide::Remote && !st.allowed)) {
        return;
      }
      st.has_selected_side = true;
      st.selected_side = side;
      p.selection.clear();
      if (checked) {
        for (const auto& row : p.rows) {
          if (!row.IsDrive()) {
            p.selection.insert(row.name);
          }
        }
      }
      UpdateRowVisualSelection(st, side);
    };
    ui.select_all_checked = ui.select_all_box.Checked(
        winrt::auto_revoke,
        [on_select_all](winrt::Windows::Foundation::IInspectable const&,
                        MUX::RoutedEventArgs const&) { on_select_all(true); });
    ui.select_all_unchecked = ui.select_all_box.Unchecked(
        winrt::auto_revoke,
        [on_select_all](winrt::Windows::Foundation::IInspectable const&,
                        MUX::RoutedEventArgs const&) { on_select_all(false); });
  }
}

void BindControls(FileTransferInstance& inst, MUXC::Grid const& root) {
  inst.root_grid = root;
  inst.title_bar_grid = root.FindName(L"TitleBarGrid").try_as<MUXC::Grid>();
  inst.title_drag_area = root.FindName(L"TitleDragArea").try_as<MUXC::Grid>();
  inst.brand_icon_host =
      root.FindName(L"BrandIconHost").try_as<MUXC::Border>();
  inst.title_text = root.FindName(L"TitleText").try_as<MUXC::TextBlock>();
  inst.connection_badge =
      root.FindName(L"ConnectionBadge").try_as<MUXC::Border>();
  inst.connection_text =
      root.FindName(L"ConnectionText").try_as<MUXC::TextBlock>();
  inst.min_btn = root.FindName(L"MinimizeButton").try_as<MUXC::Button>();
  inst.max_btn = root.FindName(L"MaximizeButton").try_as<MUXC::Button>();
  inst.max_glyph = root.FindName(L"MaximizeGlyph").try_as<MUXC::FontIcon>();
  inst.close_btn = root.FindName(L"CloseButton").try_as<MUXC::Button>();
  inst.body_grid = root.FindName(L"BodyGrid").try_as<MUXC::Grid>();

  inst.queue_title_text =
      root.FindName(L"QueueTitleText").try_as<MUXC::TextBlock>();
  inst.resume_all_btn =
      root.FindName(L"ResumeAllButton").try_as<MUXC::Button>();
  inst.cancel_all_btn =
      root.FindName(L"CancelAllButton").try_as<MUXC::Button>();
  inst.clear_finished_btn =
      root.FindName(L"ClearFinishedButton").try_as<MUXC::Button>();
  inst.queue_header_name =
      root.FindName(L"QueueHeaderName").try_as<MUXC::TextBlock>();
  inst.queue_header_status =
      root.FindName(L"QueueHeaderStatus").try_as<MUXC::TextBlock>();
  inst.queue_header_size =
      root.FindName(L"QueueHeaderSize").try_as<MUXC::TextBlock>();
  inst.queue_header_source =
      root.FindName(L"QueueHeaderSource").try_as<MUXC::TextBlock>();
  inst.queue_header_dest =
      root.FindName(L"QueueHeaderDestination").try_as<MUXC::TextBlock>();
  inst.queue_header_action =
      root.FindName(L"QueueHeaderAction").try_as<MUXC::TextBlock>();
  inst.queue_rows_host =
      root.FindName(L"QueueRowsHost").try_as<MUXC::StackPanel>();
  inst.queue_empty_text =
      root.FindName(L"QueueEmptyText").try_as<MUXC::TextBlock>();

  ApplyBrandIcon(inst);
  if (inst.title_text) {
    inst.title_text.Text(Utf8ToWide(
        inst.title.empty()
            ? inst.Label("fileTransfer", "\xE6\x96\x87\xE4\xBB\xB6\xE4\xBC\xA0\xE8\xBE\x93")
            : inst.title));
  }
  StyleCaptionButtonFt(inst.min_btn, false);
  StyleCaptionButtonFt(inst.max_btn, false);
  StyleCaptionButtonFt(inst.close_btn, true);
  SetTooltipIfNonEmpty(inst.min_btn, inst.Label("minimize", "Minimize"));
  SetTooltipIfNonEmpty(inst.max_btn, inst.Label("maximize", "Maximize"));
  SetTooltipIfNonEmpty(inst.close_btn, inst.Label("close", "Close"));
  SetA11yName(inst.min_btn, inst.Label("minimize", "Minimize"));
  SetA11yName(inst.max_btn, inst.Label("maximize", "Maximize"));
  SetA11yName(inst.close_btn, inst.Label("close", "Close"));

  if (inst.queue_title_text) {
    inst.queue_title_text.Text(
        Utf8ToWide(inst.Label("jobs", "\xE4\xBC\xA0\xE8\xBE\x93\xE5\x88\x97\xE8\xA1\xA8")));
  }
  if (inst.resume_all_btn) {
    inst.resume_all_btn.Content(winrt::box_value(
        Utf8ToWide(inst.Label("resumeAll", "\xE5\x85\xA8\xE9\x83\xA8\xE5\xBC\x80\xE5\xA7\x8B"))));
    StyleQueueHeaderButton(inst.resume_all_btn);
  }
  if (inst.cancel_all_btn) {
    inst.cancel_all_btn.Content(winrt::box_value(
        Utf8ToWide(inst.Label("cancelAll", "\xE5\x85\xA8\xE9\x83\xA8\xE5\x8F\x96\xE6\xB6\x88"))));
    StyleQueueHeaderButton(inst.cancel_all_btn);
  }
  if (inst.clear_finished_btn) {
    inst.clear_finished_btn.Content(winrt::box_value(Utf8ToWide(
        inst.Label("clearFinished", "\xE6\xB8\x85\xE9\x99\xA4\xE5\xAE\x8C\xE7\xBB\x93\xE4\xBB\xBB\xE5\x8A\xA1"))));
    StyleQueueHeaderButton(inst.clear_finished_btn);
  }
  if (inst.queue_header_name) {
    inst.queue_header_name.Text(Utf8ToWide(inst.Label("name")));
  }
  if (inst.queue_header_status) {
    inst.queue_header_status.Text(Utf8ToWide(inst.Label("status")));
  }
  if (inst.queue_header_size) {
    inst.queue_header_size.Text(Utf8ToWide(inst.Label("size")));
  }
  if (inst.queue_header_source) {
    inst.queue_header_source.Text(Utf8ToWide(inst.Label("source")));
  }
  if (inst.queue_header_dest) {
    inst.queue_header_dest.Text(Utf8ToWide(inst.Label("destination")));
  }
  if (inst.queue_header_action) {
    inst.queue_header_action.Text(
        Utf8ToWide(inst.Label("action", "\xE6\x93\x8D\xE4\xBD\x9C")));
  }
  if (inst.queue_empty_text) {
    inst.queue_empty_text.Text(
        Utf8ToWide(inst.Label("emptyJobs", "\xE6\x9A\x82\xE6\x97\xA0\xE4\xBC\xA0\xE8\xBE\x93\xE4\xBB\xBB\xE5\x8A\xA1")));
  }

  HWND owner = inst.owner_hwnd;
  if (inst.title_drag_area) {
    inst.drag_pressed_revoker = inst.title_drag_area.PointerPressed(
        winrt::auto_revoke,
        [owner](winrt::Windows::Foundation::IInspectable const&,
                MUXI::PointerRoutedEventArgs const& args) {
          if (args.Handled()) return;
          auto it = g_transfers.find(owner);
          if (it == g_transfers.end() || !it->second) return;
          auto& st = *it->second;
          auto pt = args.GetCurrentPoint(nullptr);
          auto props = pt.Properties();
          if (props.IsRightButtonPressed()) {
            args.Handled(true);
            ShowOwnerSystemMenu(it->second);
            return;
          }
          if (!props.IsLeftButtonPressed()) return;
          args.Handled(true);

          uint64_t now = GetTickCount64();
          POINT cursor{};
          GetCursorPos(&cursor);
          UINT dbl_ms = GetDoubleClickTime();
          int cx_dbl = GetSystemMetrics(SM_CXDOUBLECLK);
          int cy_dbl = GetSystemMetrics(SM_CYDOUBLECLK);
          if (st.last_drag_click_ms != 0 &&
              (now - st.last_drag_click_ms) <= dbl_ms &&
              std::abs(cursor.x - st.last_drag_click_pt.x) <= cx_dbl &&
              std::abs(cursor.y - st.last_drag_click_pt.y) <= cy_dbl) {
            st.last_drag_click_ms = 0;
            PostMessageW(owner, WM_SYSCOMMAND,
                         IsZoomed(owner) ? SC_RESTORE : SC_MAXIMIZE, 0);
            return;
          }
          st.last_drag_click_ms = now;
          st.last_drag_click_pt = cursor;
          ReleaseCapture();
          PostMessageW(owner, WM_NCLBUTTONDOWN, HTCAPTION, 0);
        });
  }
  if (inst.min_btn) {
    inst.min_click_revoker = inst.min_btn.Click(
        winrt::auto_revoke,
        [owner](winrt::Windows::Foundation::IInspectable const&,
                MUX::RoutedEventArgs const&) {
          if (IsWindow(owner)) {
            PostMessageW(owner, WM_SYSCOMMAND, SC_MINIMIZE, 0);
          }
        });
  }
  if (inst.max_btn) {
    inst.max_click_revoker = inst.max_btn.Click(
        winrt::auto_revoke,
        [owner](winrt::Windows::Foundation::IInspectable const&,
                MUX::RoutedEventArgs const&) {
          if (IsWindow(owner)) {
            PostMessageW(owner, WM_SYSCOMMAND,
                         IsZoomed(owner) ? SC_RESTORE : SC_MAXIMIZE, 0);
          }
        });
  }
  if (inst.close_btn) {
    inst.close_click_revoker = inst.close_btn.Click(
        winrt::auto_revoke,
        [owner](winrt::Windows::Foundation::IInspectable const&,
                MUX::RoutedEventArgs const&) {
          if (IsWindow(owner)) {
            PostMessageW(owner, WM_CLOSE, 0, 0);
          }
        });
  }
  if (inst.resume_all_btn) {
    inst.resume_all_revoker = inst.resume_all_btn.Click(
        winrt::auto_revoke,
        [owner](winrt::Windows::Foundation::IInspectable const&,
                MUX::RoutedEventArgs const&) {
          auto it = g_transfers.find(owner);
          if (it == g_transfers.end() || !it->second || !it->second->allowed) {
            return;
          }
          auto& st = *it->second;
          for (const auto& j : st.jobs) {
            if (j.resume) {
              int64_t jid = j.id;
              EmitFileTransferJobAction(st.owner_hwnd, st.session_id, "resume",
                                        &jid);
            }
          }
        });
  }
  if (inst.cancel_all_btn) {
    inst.cancel_all_revoker = inst.cancel_all_btn.Click(
        winrt::auto_revoke,
        [owner](winrt::Windows::Foundation::IInspectable const&,
                MUX::RoutedEventArgs const&) {
          auto it = g_transfers.find(owner);
          if (it == g_transfers.end() || !it->second || !it->second->allowed) {
            return;
          }
          auto& st = *it->second;
          for (const auto& j : st.jobs) {
            if (j.cancel) {
              int64_t jid = j.id;
              EmitFileTransferJobAction(st.owner_hwnd, st.session_id, "cancel",
                                        &jid);
            }
          }
        });
  }
  if (inst.clear_finished_btn) {
    inst.clear_finished_revoker = inst.clear_finished_btn.Click(
        winrt::auto_revoke,
        [owner](winrt::Windows::Foundation::IInspectable const&,
                MUX::RoutedEventArgs const&) {
          auto it = g_transfers.find(owner);
          if (it == g_transfers.end() || !it->second) return;
          auto& st = *it->second;
          EmitFileTransferJobAction(st.owner_hwnd, st.session_id,
                                    "clearFinished", nullptr);
        });
  }

  BindPaneControls(inst, root, FtSide::Local);
  BindPaneControls(inst, root, FtSide::Remote);
}

}  // namespace

bool AttachFileTransfer(HWND owner_hwnd,
                        HWND view_hwnd,
                        const MdJsonValue& args,
                        HWND* out_island_hwnd) {
  if (out_island_hwnd) {
    *out_island_hwnd = nullptr;
  }
  if (!owner_hwnd || !IsWindow(owner_hwnd) || !args.IsObject()) {
    return false;
  }
  if (g_transfers.find(owner_hwnd) != g_transfers.end()) {
    DetachFileTransfer(owner_hwnd);
  }

  std::string session_id = args.GetString("sessionID");
  if (session_id.empty()) {
    return false;
  }

  EnsureContentPreTranslateResolved();

  auto inst = std::make_shared<FileTransferInstance>();
  inst->owner_hwnd = owner_hwnd;
  inst->view_hwnd = view_hwnd;
  inst->session_id = std::move(session_id);
  inst->title = args.GetString("title");
  inst->local_name = args.GetString("localName");
  inst->remote_name = args.GetString("remoteName");
  inst->locale = Utf8ToWide(args.GetString("locale"));
  if (const MdJsonValue* lbls = args.Find("labels"); lbls && lbls->IsObject()) {
    for (const auto& kv : lbls->object_val) {
      if (kv.second.IsString()) {
        inst->labels.emplace(kv.first, kv.second.string_val);
      }
    }
  }
  inst->connection = inst->Label("connecting", "Connecting...");
  inst->panes[0].is_windows = true;

  MUXH::DesktopWindowXamlSource source{nullptr};
  try {
    source = MUXH::DesktopWindowXamlSource();
    source.Initialize(winrt::Microsoft::UI::GetWindowIdFromWindow(owner_hwnd));

    MUXC::Grid root{nullptr};
    std::wstring xaml = LoadXamlResource(IDR_FILE_TRANSFER_XAML);
    if (!xaml.empty()) {
      try {
        root = LoadEmbeddedXaml(xaml).try_as<MUXC::Grid>();
      } catch (const winrt::hresult_error& e) {
        LogHresult("FileTransferWindow.xaml parse failed; using fallback",
                   e.code());
      }
    }
    if (!root) {
      root = BuildFallbackFileTransferTree();
    }

    source.Content(root);
    auto bridge = source.SiteBridge();
    HWND island_hwnd =
        bridge ? winrt::Microsoft::UI::GetWindowFromWindowId(bridge.WindowId())
               : nullptr;
    if (!IsWindow(island_hwnd)) {
      source.Close();
      return false;
    }

    inst->source = source;
    inst->island_hwnd = island_hwnd;
    BindControls(*inst, root);
    if (!inst->body_grid || !inst->min_btn || !inst->max_btn ||
        !inst->close_btn || !inst->queue_rows_host ||
        !inst->panes[0].ui.rows_host || !inst->panes[1].ui.rows_host) {
      source.Close();
      return false;
    }
    ApplyTitleBarColors(*inst);
    RefreshAllChrome(*inst);

    if (!inst->title.empty()) {
      SetWindowTextW(owner_hwnd, Utf8ToWide(inst->title).c_str());
    }

    if (!IsWindow(owner_hwnd) ||
        !SetWindowSubclass(island_hwnd, &FileTransferIslandSubclassProc, 0,
                           reinterpret_cast<DWORD_PTR>(inst.get()))) {
      source.Close();
      return false;
    }
    if (!g_transfers.emplace(owner_hwnd, inst).second) {
      RemoveWindowSubclass(island_hwnd, &FileTransferIslandSubclassProc, 0);
      source.Close();
      return false;
    }

    if (out_island_hwnd) {
      *out_island_hwnd = island_hwnd;
    }
    return true;
  } catch (const winrt::hresult_error& e) {
    LogHresult("AttachFileTransfer failed", e.code());
  } catch (...) {
    LogDebug("AttachFileTransfer failed with unknown exception.");
  }
  if (inst->island_hwnd) {
    RemoveWindowSubclass(inst->island_hwnd, &FileTransferIslandSubclassProc, 0);
  }
  if (source) {
    try {
      source.Close();
    } catch (...) {
    }
  }
  return false;
}

bool LayoutFileTransfer(HWND owner_hwnd,
                        int x,
                        int y,
                        int w,
                        int h,
                        bool title_only,
                        bool maximized) {
  auto it = g_transfers.find(owner_hwnd);
  if (it == g_transfers.end() || !it->second || !it->second->source) {
    return false;
  }
  auto transfer = it->second;
  auto& inst = *transfer;
  inst.title_only = title_only;
  if (inst.maximized != maximized && inst.max_btn) {
    auto label = inst.Label(maximized ? "restore" : "maximize",
                            inst.Label("maximize", "Maximize"));
    SetTooltipIfNonEmpty(inst.max_btn, label);
    SetA11yName(inst.max_btn, label);
  }
  inst.maximized = maximized;
  if (inst.body_grid) {
    inst.body_grid.Visibility(title_only ? MUX::Visibility::Collapsed
                                         : MUX::Visibility::Visible);
  }
  ApplyTitleBarColors(inst);
  if (!inst.island_hwnd) {
    return false;
  }
  try {
    auto bridge = inst.source.SiteBridge();
    if (!bridge) return false;
    if (w > 0 && h > 0) {
      bridge.MoveAndResize(winrt::Windows::Graphics::RectInt32{x, y, w, h});
      if (inst.island_hwnd) {
        bridge.Show();
      }
    } else {
      bridge.Hide();
    }
    return true;
  } catch (...) {
  }
  return false;
}

void FocusFileTransfer(HWND owner_hwnd) {
  auto it = g_transfers.find(owner_hwnd);
  if (it == g_transfers.end() || !it->second || !it->second->source ||
      it->second->title_only) {
    return;
  }
  try {
    MUXH::XamlSourceFocusNavigationRequest req(
        MUXH::XamlSourceFocusNavigationReason::First);
    it->second->source.NavigateFocus(req);
  } catch (...) {
  }
}

void OnFileTransferReady(HWND owner_hwnd, const MdJsonValue& args) {
  auto it = g_transfers.find(owner_hwnd);
  if (it == g_transfers.end() || !it->second) {
    return;
  }
  auto& inst = *it->second;
  inst.panes[0].is_windows = args.GetBool("localWindows", true);
  inst.panes[1].is_windows = args.GetBool("windows", false);
  std::string rname = args.GetString("remoteName");
  if (!rname.empty()) {
    inst.remote_name = rname;
    if (inst.panes[1].ui.name_text) {
      inst.panes[1].ui.name_text.Text(Utf8ToWide(rname));
    }
  }
  inst.connection.clear();
  inst.allowed = args.GetBool("allowed", false);
  RefreshAllChrome(inst);

  StartPane(inst, FtSide::Local, args.Find("local"));
  StartPane(inst, FtSide::Remote, args.Find("remote"));
}

void OnFileTransferState(HWND owner_hwnd, const MdJsonValue& args) {
  auto it = g_transfers.find(owner_hwnd);
  if (it == g_transfers.end() || !it->second) {
    return;
  }
  auto& inst = *it->second;
  bool was_allowed = inst.allowed;
  bool connected = args.GetBool("connected", false);
  inst.allowed = args.GetBool("allowed", false);
  inst.connection =
      connected ? std::string() : inst.Label("disconnected", "Disconnected");

  if (!inst.allowed) {
    auto& remote = inst.Pane(FtSide::Remote);
    remote.has_pending = false;
    remote.selection.clear();
    DismissActiveConflict(inst);
    UpdateRowVisualSelection(inst, FtSide::Remote);
  } else if (!was_allowed && !inst.Pane(FtSide::Remote).path.empty()) {
    BrowsePane(inst, FtSide::Remote, inst.Pane(FtSide::Remote).path, "path");
  }
  RefreshAllChrome(inst);
  RebuildJobsUi(inst);
}

void OnFileTransferJobs(HWND owner_hwnd, const MdJsonValue& args) {
  auto it = g_transfers.find(owner_hwnd);
  if (it == g_transfers.end() || !it->second) {
    return;
  }
  auto& inst = *it->second;
  inst.jobs.clear();
  if (const MdJsonValue* rows = args.Find("rows"); rows && rows->IsArray()) {
    inst.jobs.reserve(rows->array_val.size());
    for (const auto& item : rows->array_val) {
      if (!item.IsObject()) continue;
      const MdJsonValue* id_val = item.Find("actionID");
      if (!id_val || !id_val->IsNumber()) continue;
      FtJob job;
      job.id = id_val->AsInt(0);
      job.download = item.GetBool("download", false);
      job.name = item.GetString("name");
      job.status = item.GetString("status");
      job.state = item.GetString("state");
      job.percent = item.GetDouble("percent", 0.0);
      job.size = item.GetString("size");
      job.source = item.GetString("source");
      job.destination = item.GetString("destination");
      job.resume = item.GetBool("resume", false);
      job.cancel = item.GetBool("cancel", false);
      inst.jobs.push_back(std::move(job));
    }
  }
  RebuildJobsUi(inst);
}

void OnFileTransferRefresh(HWND owner_hwnd) {
  auto it = g_transfers.find(owner_hwnd);
  if (it == g_transfers.end() || !it->second) {
    return;
  }
  auto& inst = *it->second;
  for (FtSide side : {FtSide::Local, FtSide::Remote}) {
    auto& pane = inst.Pane(side);
    if (!pane.has_pending && !pane.path.empty()) {
      BrowsePane(inst, side, pane.path, "path");
    }
  }
}

void OnFileTransferDirResult(HWND owner_hwnd, const MdJsonValue& args) {
  auto it = g_transfers.find(owner_hwnd);
  if (it == g_transfers.end() || !it->second) {
    return;
  }
  auto transfer = it->second;
  auto& inst = *transfer;
  FtSide side = args.GetBool("local", false) ? FtSide::Local : FtSide::Remote;
  auto& pane = inst.Pane(side);
  std::string req_id = args.GetString("requestID");
  if (!pane.has_pending || pane.pending.id != req_id) {
    return;
  }

  FtPendingRequest req = pane.pending;
  std::string path = args.GetString("path");
  const MdJsonValue* entries = args.Find("entries");
  std::string err = args.GetString("error");

  if (!path.empty() && entries && entries->IsArray() && err.empty()) {
    if (pane.path != path) {
      if (req.back) {
        if (!pane.history.empty()) {
          pane.history.pop_back();
        }
      } else if (!pane.path.empty()) {
        pane.history.push_back(pane.path);
      }
      pane.selection.clear();
      pane.last_clicked_index = -1;
    }
    pane.path = path;
    pane.hidden = req.hidden;
    pane.error.clear();
    pane.rows.clear();
    pane.rows.reserve(entries->array_val.size());

    std::unordered_set<std::string> valid_names;
    for (const auto& ev : entries->array_val) {
      if (!ev.IsObject()) continue;
      FtRow r;
      r.name = ev.GetString("name");
      if (r.name.empty()) continue;
      r.wide_name = Utf8ToWide(r.name);
      r.entry_type = static_cast<int>(ev.GetInt("entry_type", 4));
      int64_t sz = ev.GetInt("size", 0);
      r.size = sz > 0 ? static_cast<uint64_t>(sz) : 0;
      int64_t mt = ev.GetInt("modified_time", 0);
      r.modified = mt > 0 ? static_cast<uint64_t>(mt) : 0;
      valid_names.insert(r.name);
      pane.rows.push_back(std::move(r));
    }
    std::sort(pane.rows.begin(), pane.rows.end(),
              [](const FtRow& a, const FtRow& b) {
                if (a.IsDirectory() != b.IsDirectory()) {
                  return a.IsDirectory();
                }
                int cmp = CompareStringOrdinal(a.wide_name.c_str(), -1,
                                               b.wide_name.c_str(), -1, TRUE);
                return cmp == CSTR_LESS_THAN;
              });
    for (auto sit = pane.selection.begin(); sit != pane.selection.end();) {
      if (valid_names.find(*sit) == valid_names.end()) {
        sit = pane.selection.erase(sit);
      } else {
        ++sit;
      }
    }
    pane.has_pending = false;
    if (pane.ui.rows_host) SetVirtualRowCount(pane.ui.rows_host, pane.rows.size());
    RefreshAllChrome(inst);
    if (inst.island_hwnd) {
      EmitFileTransferCommitDir(inst.owner_hwnd, inst.session_id,
                                side == FtSide::Local, pane.path, pane.hidden);
    }
  } else {
    pane.has_pending = false;
    if (req.has_fallback && !req.fallback.empty()) {
      std::string next_fallback;
      if (side == FtSide::Local && pane.is_windows && req.fallback != "/") {
        next_fallback = "/";
      }
      BrowsePane(inst, side, req.fallback, "path", &req.hidden,
                 next_fallback.empty() ? nullptr : &next_fallback);
    } else {
      const auto legacy = err.empty() ? inst.Label("error", "Error") : err;
      const bool channel_error = args.GetBool("channelError", false);
      if (channel_error && !err.empty()) LogDebug(err.c_str());
      pane.error = channel_error ? inst.Label("directoryReadError", legacy) : legacy;
      RefreshAllChrome(inst);
    }
  }
}

void OnFileTransferSendDone(HWND owner_hwnd, const MdJsonValue& args) {
  auto it = g_transfers.find(owner_hwnd);
  if (it == g_transfers.end() || !it->second) {
    return;
  }
  auto transfer = it->second;
  auto& inst = *transfer;
  FtSide side = args.GetBool("local", false) ? FtSide::Local : FtSide::Remote;
  inst.sending = false;
  if (args.GetBool("ok", false)) {
    inst.Pane(side).selection.clear();
    UpdateRowVisualSelection(inst, side);
  } else {
    std::string err = args.GetString("error");
    if (!err.empty()) LogDebug(err.c_str());
    inst.Pane(side).error = inst.Label(
        "sendError", err.empty() ? inst.Label("error", "Error") : err);
    RefreshAllChrome(inst);
  }
}

void OnFileTransferActionError(HWND owner_hwnd, const MdJsonValue& args) {
  auto it = g_transfers.find(owner_hwnd);
  if (it == g_transfers.end() || !it->second) {
    return;
  }
  auto transfer = it->second;
  auto& inst = *transfer;
  std::string msg = args.GetString("message");
  if (!msg.empty()) LogDebug(msg.c_str());
  inst.connection = inst.Label(
      "jobActionError", msg.empty() ? inst.Label("error", "Error") : msg);
  UpdateConnectionUi(inst);
}

bool ShowFileTransferOverwrite(HWND owner_hwnd, const MdJsonValue& args) {
  auto it = g_transfers.find(owner_hwnd);
  if (it == g_transfers.end() || !it->second) {
    return false;
  }
  auto transfer = it->second;
  auto& inst = *transfer;
  if (!inst.allowed || !inst.conflict_id.empty()) {
    return false;
  }
  int64_t req_id = args.GetInt("requestId", 0);
  if (req_id <= 0) {
    return false;
  }

  std::string action = args.GetString("actionID");
  if (action.empty()) {
    if (const MdJsonValue* av = args.Find("actionID"); av && av->IsNumber()) {
      action = std::to_string(av->AsInt(0));
    }
  }
  std::string file_index = args.GetString("fileIndex");
  if (file_index.empty()) {
    if (const MdJsonValue* fv = args.Find("fileIndex"); fv && fv->IsNumber()) {
      file_index = std::to_string(fv->AsInt(0));
    }
  }
  bool upload = args.GetBool("upload", false);

  std::string cid = inst.session_id + ":" + action + ":" + file_index + ":" +
                    (upload ? "true" : "false");
  inst.conflict_id = cid;
  inst.has_conflict_side = true;
  inst.conflict_side = upload ? FtSide::Local : FtSide::Remote;
  inst.has_selected_side = true;
  inst.selected_side = inst.conflict_side;
  RefreshAllChrome(inst);

  MdJsonValue alert = args;
  MdJsonValue id_v;
  id_v.type = MdJsonValue::Type::kString;
  id_v.string_val = cid;
  alert.object_val["id"] = std::move(id_v);
  MdJsonValue style_v;
  style_v.type = MdJsonValue::Type::kString;
  style_v.string_val = "warning";
  alert.object_val["style"] = std::move(style_v);
  MdJsonValue cancel_v;
  cancel_v.type = MdJsonValue::Type::kInt;
  cancel_v.int_val = 2;
  alert.object_val["cancel"] = std::move(cancel_v);

  if (!inst.island_hwnd) {
    return false;
  }
  if (!ShowNativeAlert(owner_hwnd, alert)) {
    inst.conflict_id.clear();
    inst.has_conflict_side = false;
    RefreshAllChrome(inst);
    return false;
  }
  return true;
}

void OnFileTransferConflictDone(HWND owner_hwnd) {
  auto it = g_transfers.find(owner_hwnd);
  if (it == g_transfers.end() || !it->second) {
    return;
  }
  auto transfer = it->second;
  auto& inst = *transfer;
  inst.conflict_id.clear();
  inst.has_conflict_side = false;
  RefreshAllChrome(inst);
}

void OnFileTransferWindowActivate(HWND owner_hwnd, bool active) {
  auto it = g_transfers.find(owner_hwnd);
  if (it == g_transfers.end() || !it->second) {
    return;
  }
  it->second->window_active = active;
  ApplyTitleBarColors(*it->second);
}

void OnFileTransferNcState(HWND owner_hwnd, bool max_hover, bool max_pressed) {
  auto it = g_transfers.find(owner_hwnd);
  if (it == g_transfers.end() || !it->second) {
    return;
  }
  it->second->max_nc_hover = max_hover;
  it->second->max_nc_pressed = max_pressed;
  ApplyTitleBarColors(*it->second);
}

void OnFileTransferBrandIconUpdated() {
  for (auto& kv : g_transfers) {
    if (kv.second) {
      ApplyBrandIcon(*kv.second);
    }
  }
}

void DetachFileTransfer(HWND owner_hwnd) {
  auto it = g_transfers.find(owner_hwnd);
  if (it == g_transfers.end()) {
    return;
  }
  auto inst = std::move(it->second);
  g_transfers.erase(it);
  if (!inst) {
    return;
  }

  if (inst->island_hwnd) {
    RemoveWindowSubclass(inst->island_hwnd, &FileTransferIslandSubclassProc, 0);
    inst->island_hwnd = nullptr;
  }
  DismissActiveConflict(*inst);

  inst->drag_pressed_revoker.revoke();
  inst->min_click_revoker.revoke();
  inst->max_click_revoker.revoke();
  inst->close_click_revoker.revoke();
  inst->resume_all_revoker.revoke();
  inst->cancel_all_revoker.revoke();
  inst->clear_finished_revoker.revoke();
  for (auto& p : inst->panes) {
    p.ui.send_click.revoke();
    p.ui.back_click.revoke();
    p.ui.up_click.revoke();
    p.ui.home_click.revoke();
    p.ui.drives_click.revoke();
    p.ui.refresh_click.revoke();
    p.ui.hidden_click.revoke();
    p.ui.path_key_down.revoke();
    p.ui.path_got_focus.revoke();
    p.ui.select_all_checked.revoke();
    p.ui.select_all_unchecked.revoke();
  }

  if (inst->source) {
    try {
      inst->source.Close();
    } catch (...) {
    }
    inst->source = nullptr;
  }
}

bool HasAnyFileTransfer() {
  return !g_transfers.empty();
}

size_t GetFileTransferCount() {
  return g_transfers.size();
}

bool IsFileTransferFlutterViewHwnd(HWND hwnd) {
  if (!hwnd) {
    return false;
  }
  for (const auto& kv : g_transfers) {
    if (!kv.second || !kv.second->title_only || !kv.second->view_hwnd) {
      continue;
    }
    if (hwnd == kv.second->view_hwnd || IsChild(kv.second->view_hwnd, hwnd)) {
      return true;
    }
  }
  return false;
}

void ShutdownFileTransfers() {
  std::vector<HWND> owners;
  owners.reserve(g_transfers.size());
  for (const auto& kv : g_transfers) {
    owners.push_back(kv.first);
  }
  for (HWND owner : owners) {
    DetachFileTransfer(owner);
  }
}

}  // namespace md_winui_internal
