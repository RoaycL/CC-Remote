#include "pch.h"

#include "md_session_palette.h"

#include "md_json.h"
#include "md_symbols.h"
#include "md_winui_internal.h"
#include "resource.h"

#include <commctrl.h>
#include <winrt/Windows.ApplicationModel.DataTransfer.h>
#include <winrt/Windows.Storage.h>

#include <ctime>
#include <limits>

#pragma comment(lib, "comctl32.lib")

namespace md_winui_internal {

namespace {

namespace MUC = winrt::Microsoft::UI::Content;
namespace MUXA = winrt::Microsoft::UI::Xaml::Automation;
namespace MUXH = winrt::Microsoft::UI::Xaml::Hosting;
namespace MUXM = winrt::Microsoft::UI::Xaml::Markup;
namespace WS = winrt::Windows::System;

constexpr SessionPaint kPageBg{{255, 0xF3, 0xF4, 0xF1}, session_night::page};
constexpr SessionPaint kTitleBgInactive{{255, 0xEE, 0xF0, 0xEC}, session_night::page};
constexpr SessionPaint kFileText{{255, 0x1C, 0x23, 0x20}, session_night::text};
constexpr SessionPaint kFileMeta{{255, 0x5C, 0x66, 0x60}, session_night::secondary};
constexpr SessionPaint kTableHeaderFg{{255, 0x6D, 0x77, 0x71}, session_night::muted};
constexpr SessionPaint kFtAccent{{255, 0x16, 0x82, 0x5D}, session_night::accent};
constexpr SessionPaint kFtAccentHover{{255, 0x12, 0x70, 0x50}, {255, 0x29, 0x91, 0x6A}};
constexpr SessionPaint kFtAccentPressed{{255, 0x0E, 0x5F, 0x43}, {255, 0x24, 0x81, 0x5E}};
constexpr SessionPaint kFtAccentSoft{{255, 0xDD, 0xF0, 0xE7}, session_night::accent_fill};
constexpr SessionPaint kNeutralFill{{255, 0xE6, 0xE8, 0xE3}, session_night::raised};
constexpr SessionPaint kCaptionFg{{0xE6, 0x00, 0x00, 0x00}, session_night::text};
constexpr SessionPaint kCaptionHoverBg{{0x14, 0x00, 0x00, 0x00}, session_night::raised};
constexpr SessionPaint kCaptionPressedBg{{0x24, 0x00, 0x00, 0x00}, session_night::outline};
constexpr SessionPaint kCaptionPressedFg{{0x99, 0x00, 0x00, 0x00}, session_night::secondary};
constexpr SessionPaint kCloseHoverBg{{0xCC, 0xE7, 0x10, 0x23}, session_night::danger_fill};
constexpr SessionPaint kClosePressedBg{{255, 0xF2, 0x71, 0x7B}, {255, 0x63, 0x33, 0x28}};

constexpr SessionPaint kPaneBorderNormal{{255, 0xE2, 0xE5, 0xE0}, session_night::border};
constexpr SessionPaint kPaneBorderActive{{255, 0xBF, 0xDA, 0xCE}, {255, 0x36, 0x5D, 0x4C}};
constexpr SessionPaint kTableHeaderBg{{255, 0xFA, 0xFA, 0xF8}, {255, 0x19, 0x1D, 0x1B}};
constexpr SessionPaint kToolDisabledGlyph{{255, 0x8A, 0x93, 0x8D}, session_night::muted};
constexpr SessionPaint kToolPressedBg{{255, 0xDA, 0xDD, 0xD7}, session_night::outline};
constexpr SessionPaint kRowSelectedBg{{255, 0xEE, 0xF7, 0xF2}, {255, 0x15, 0x29, 0x1F}};
constexpr SessionPaint kRowDivider{{255, 0xEE, 0xF0, 0xEC}, session_night::divider};
constexpr SessionPaint kFtCard{kColorWhite, session_night::card};
constexpr SessionPaint kFtAccentText{kFtAccentPressed.light, session_night::accent_text};
constexpr SessionPaint kFtAccentOnFill{kFtAccentPressed.light, session_night::accent_on_fill};
constexpr SessionPaint kFtError{kColorErrorText, session_night::danger};
constexpr SessionPaint kFtErrorFill{kColorDangerSoft, session_night::danger_fill};
constexpr SessionPaint kFtWarning{kColorWarnAccent, {255, 0xE0, 0xA8, 0x4A}};

constexpr double kTitleBarLogicalHeight = 64.0;
// Match SessionWindowState::ft_titlebar_logical_height until the host adopts 64.
constexpr int kHostCaptionHitHeight = 40;
constexpr int kCaptionButtonLogicalWidth = 46;
constexpr int kTopResizeLogicalPx = 5;
constexpr double kProgressTrackWidth = 180.0;

enum class FtSide { Local = 0, Remote = 1 };
enum class FtConnection { Connecting, Connected, Disconnected };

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
  int64_t size = -1;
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
  MUXC::Grid progress{nullptr};
  MUXC::Button action{nullptr};
};

struct FtPaneUi {
  MUXC::Border card{nullptr};
  MUXC::Button send_btn{nullptr};
  MUXC::TextBlock send_label{nullptr};
  MUXC::TextBlock name_text{nullptr};
  MUXC::TextBlock badge_text{nullptr};
  MUXC::TextBlock selected_text{nullptr};
  MUXC::TextBlock total_text{nullptr};
  MUXC::Button back_btn{nullptr};
  MUXC::Button up_btn{nullptr};
  MUXC::Button home_btn{nullptr};
  MUXC::Button path_menu_btn{nullptr};
  MUXC::MenuFlyoutItem drives_item{nullptr};
  MUXC::ToggleMenuFlyoutItem hidden_item{nullptr};
  MUXC::TextBox path_box{nullptr};
  MUXC::Button refresh_btn{nullptr};
  MUXC::Border error_banner{nullptr};
  MUXC::TextBlock error_text{nullptr};
  MUXC::CheckBox select_all_box{nullptr};
  MUXC::TextBlock header_name{nullptr};
  MUXC::TextBlock header_modified{nullptr};
  MUXC::TextBlock header_type{nullptr};
  MUXC::TextBlock header_size{nullptr};
  MUXC::ScrollViewer list_scroll{nullptr};
  MUXC::ItemsRepeater rows_host{nullptr};
  MUXC::TextBlock empty_text{nullptr};
  MUXC::ProgressRing loading_ring{nullptr};

  MUXC::Button::Click_revoker send_click;
  MUXC::Button::Click_revoker back_click;
  MUXC::Button::Click_revoker up_click;
  MUXC::Button::Click_revoker home_click;
  MUXC::MenuFlyoutItem::Click_revoker drives_click;
  MUXC::Button::Click_revoker refresh_click;
  MUXC::MenuFlyoutItem::Click_revoker hidden_click;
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

  FtConnection connection = FtConnection::Connecting;
  std::string job_action_error;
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
  SessionPalette palette;
  MUXC::Grid title_bar_grid{nullptr};
  MUXC::Grid title_drag_area{nullptr};
  MUXC::Button title_back_btn{nullptr};
  MUXC::TextBlock title_text{nullptr};
  MUXC::Border connection_badge{nullptr};
  MUXC::Border connection_mark{nullptr};
  MUXC::TextBlock connection_text{nullptr};
  MUXC::Button min_btn{nullptr};
  MUXC::Button max_btn{nullptr};
  MUXC::FontIcon max_glyph{nullptr};
  MUXC::Button close_btn{nullptr};
  MUXC::Grid body_grid{nullptr};

  MUXC::TextBlock queue_title_text{nullptr};
  MUXC::TextBlock queue_count_text{nullptr};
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
  MUXC::Button::Click_revoker title_back_revoker;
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

void StyleToolIconButton(const SessionPalette& paint, MUXC::Button const& btn, bool path_menu = false) {
  if (!btn) {
    return;
  }
  StyleSessionButton(btn, paint, path_menu ? SessionPaint{kColorTransparent} : kPageBg,
                  kNeutralFill, kToolPressedBg, kFileMeta, kFileText,
                  kFileText);
  auto res = btn.Resources();
  res.Insert(winrt::box_value(L"ButtonBackgroundDisabled"),
             paint(path_menu ? SessionPaint{kColorTransparent} : kPageBg));
  res.Insert(winrt::box_value(L"ButtonBorderBrushDisabled"),
             paint(kColorTransparent));
  res.Insert(winrt::box_value(L"ButtonForegroundDisabled"),
             paint(kToolDisabledGlyph));
}

void StylePrimarySendButton(const SessionPalette& paint, MUXC::Button const& btn, bool conflict_highlight) {
  if (!btn) {
    return;
  }
  StyleSessionButton(btn, paint, kFtAccent, kFtAccentHover, kFtAccentPressed,
                  kColorWhite, kColorWhite, kColorWhite);
  auto res = btn.Resources();
  res.Insert(winrt::box_value(L"ButtonBackgroundDisabled"),
             paint(kNeutralFill));
  res.Insert(winrt::box_value(L"ButtonForegroundDisabled"),
             paint(kTableHeaderFg));
  if (conflict_highlight) {
    btn.BorderBrush(paint(kFtWarning));
    btn.BorderThickness(MUX::Thickness{2, 2, 2, 2});
  } else {
    btn.BorderBrush(paint(kColorTransparent));
    btn.BorderThickness(MUX::Thickness{0, 0, 0, 0});
  }
}

void StyleCaptionButtonFt(const SessionPalette& paint, MUXC::Button const& btn, bool is_close) {
  if (!btn) {
    return;
  }
  btn.IsTabStop(false);
  btn.AllowFocusOnInteraction(false);
  if (is_close) {
    StyleSessionButton(btn, paint, kColorTransparent, kCloseHoverBg, kClosePressedBg,
                    kCaptionFg, kColorWhite, kColorWhite);
  } else {
    StyleSessionButton(btn, paint, kColorTransparent, kCaptionHoverBg, kCaptionPressedBg,
                    kCaptionFg, kCaptionFg, kCaptionPressedFg);
  }
}

void StyleQueueHeaderButton(const SessionPalette& paint, MUXC::Button const& btn) {
  if (!btn) {
    return;
  }
  StyleSessionButton(btn, paint, kPageBg, kNeutralFill, kToolPressedBg,
                  kFileMeta, kFileText, kFileText);
  auto res = btn.Resources();
  res.Insert(winrt::box_value(L"ButtonBackgroundDisabled"),
             paint(kPageBg));
  res.Insert(winrt::box_value(L"ButtonForegroundDisabled"),
             paint(kToolDisabledGlyph));
}

void StyleFileCheckBox(const SessionPalette& paint, MUXC::CheckBox const& box) {
  box.MinWidth(0.0);
  box.MinHeight(0.0);
  box.Width(20.0);
  box.Height(20.0);
  box.Padding(MUX::Thickness{});
  box.CornerRadius(UniformRadius(5.0));
  box.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  box.VerticalAlignment(MUX::VerticalAlignment::Center);
  MUXMedia::ScaleTransform scale;
  scale.ScaleX(0.8);
  scale.ScaleY(0.8);
  box.RenderTransformOrigin({0.5f, 0.5f});
  box.RenderTransform(scale);
  auto res = box.Resources();
  res.Insert(winrt::box_value(L"CheckBoxCheckBackgroundStrokeUnchecked"),
             paint({{255, 0xA8, 0xB1, 0xA9}, session_night::outline}));
  res.Insert(winrt::box_value(L"CheckBoxCheckBackgroundFillUnchecked"),
             paint(kFtCard));
  res.Insert(winrt::box_value(L"CheckBoxCheckBackgroundStrokeChecked"),
             paint(kFtAccent));
  res.Insert(winrt::box_value(L"CheckBoxCheckBackgroundFillChecked"),
             paint(kFtAccent));
}

MUX::GridLength FtPixel(double value) {
  return {value, MUX::GridUnitType::Pixel};
}

MUX::GridLength FtStar(double value = 1.0) {
  return {value, MUX::GridUnitType::Star};
}

void AddFtColumns(MUXC::Grid const& grid,
                  std::initializer_list<MUX::GridLength> sizes) {
  for (const auto size : sizes) {
    MUXC::ColumnDefinition column;
    column.Width(size);
    grid.ColumnDefinitions().Append(column);
  }
}

void SetFileColumns(MUXC::Grid const& grid) {
  grid.Padding({16, 0, 16, 0});
  grid.ColumnSpacing(12.0);
  AddFtColumns(grid, {FtPixel(16), FtStar(210), FtStar(120), FtStar(56),
                      FtStar(68)});
}

void SetQueueColumns(MUXC::Grid const& grid) {
  grid.Padding({16, 0, 16, 0});
  grid.ColumnSpacing(12.0);
  AddFtColumns(grid, {FtStar(200), FtStar(422), FtStar(76), FtStar(180),
                      FtStar(180), FtPixel(72)});
}

MUXC::TextBlock FtText(const SessionPalette& paint, double font_size, SessionPaint color) {
  MUXC::TextBlock text;
  text.FontFamily(UiFont());
  text.FontSize(font_size);
  text.Foreground(paint(color));
  text.VerticalAlignment(MUX::VerticalAlignment::Center);
  text.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  return text;
}

MUXC::FontIcon FtGlyph(const wchar_t* glyph, double size) {
  MUXC::FontIcon icon;
  icon.FontFamily(IconFont());
  icon.Glyph(glyph);
  icon.FontSize(size);
  return icon;
}

std::string_view LocalizedFt(const FileTransferInstance& inst,
                             std::string_view en, std::string_view cn,
                             std::string_view tw) {
  if (inst.locale == L"zh-CN") return cn;
  if (inst.locale == L"zh-TW") return tw;
  return en;
}

std::string FormatFtCount(std::string format, size_t count) {
  const auto pos = format.find("{0}");
  if (pos != std::string::npos) format.replace(pos, 3, std::to_string(count));
  return format;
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

std::string FileTypeForRow(const FileTransferInstance& inst,
                          const FtRow& row) {
  if (row.IsDrive()) {
    return inst.Label("drive", LocalizedFt(inst, "Drive", "驱动器", "磁碟機"));
  }
  if (row.IsDirectory()) {
    return inst.Label("folder", LocalizedFt(inst, "Folder", "文件夹", "資料夾"));
  }
  const auto dot = row.name.find_last_of('.');
  if (dot == std::string::npos || dot == 0 || dot + 1 == row.name.size()) {
    return inst.Label("file", LocalizedFt(inst, "File", "文件", "檔案"));
  }
  auto ext = row.name.substr(dot + 1);
  for (char& ch : ext) {
    if (ch >= 'a' && ch <= 'z') ch = static_cast<char>(ch - 'a' + 'A');
  }
  return ext;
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

void UpdateTitleText(FileTransferInstance& inst) {
  if (!inst.title_text) return;
  if (inst.remote_name.empty()) {
    inst.title_text.Text(Utf8ToWide(inst.title.empty()
        ? inst.Label("fileTransfer", "File transfer") : inst.title));
    return;
  }
  std::string title = inst.Label(
      "transferWith", LocalizedFt(inst, "Transfer files with {0}",
                                 "和{0}传文件", "與{0}傳送檔案"));
  const auto pos = title.find("{0}");
  if (pos != std::string::npos) title.replace(pos, 3, inst.remote_name);
  inst.title_text.Text(Utf8ToWide(title));
  SetTooltipIfNonEmpty(inst.title_text, title);
}

void ApplyTitleBarColors(FileTransferInstance& inst) {
  if (inst.title_bar_grid) {
    inst.title_bar_grid.Background(
        inst.palette(inst.window_active ? kPageBg : kTitleBgInactive));
  }
  if (inst.max_glyph) {
    inst.max_glyph.Glyph(inst.maximized ? L"\uE923" : L"\uE922");
  }
  if (inst.max_btn) {
    SessionPaint bg = kColorTransparent;
    SessionPaint fg = kCaptionFg;
    if (inst.max_nc_pressed) {
      bg = kCaptionPressedBg;
      fg = kCaptionPressedFg;
    } else if (inst.max_nc_hover) {
      bg = kCaptionHoverBg;
    }
    inst.max_btn.Background(inst.palette(bg));
    inst.max_btn.Foreground(inst.palette(fg));
  }
}

void UpdateConnectionUi(FileTransferInstance& inst) {
  if (!inst.connection_badge || !inst.connection_text) {
    return;
  }
  std::string label;
  auto bg = kNeutralFill;
  auto fg = kFileMeta;
  auto mark = kFileMeta;
  if (!inst.job_action_error.empty() ||
      inst.connection == FtConnection::Disconnected) {
    label = inst.job_action_error.empty()
        ? inst.Label("disconnected", "Disconnected") : inst.job_action_error;
    bg = kFtErrorFill;
    fg = kFtError;
    mark = {kColorDanger, session_night::danger};
  } else if (inst.connection == FtConnection::Connecting) {
    label = inst.Label("connecting", "Connecting...");
  } else if (inst.allowed) {
    label = inst.Label(
        "connected", LocalizedFt(inst, "Connected", "已连接", "已連線"));
    bg = kFtAccentSoft;
    fg = kFtAccentOnFill;
    mark = kFtAccent;
  } else {
    label = inst.Label("unavailable",
        LocalizedFt(inst, "File transfer unavailable", "文件传输不可用",
                    "檔案傳輸無法使用"));
  }
  inst.connection_text.Text(Utf8ToWide(label));
  inst.connection_text.Foreground(inst.palette(fg));
  inst.connection_badge.Background(inst.palette(bg));
  if (inst.connection_mark) inst.connection_mark.Background(inst.palette(mark));
  SetTooltipIfNonEmpty(inst.connection_badge, label);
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
    ui.card.BorderBrush(inst.palette(is_conflict ? kFtWarning
        : is_selected ? kPaneBorderActive : kPaneBorderNormal));
  }
  if (ui.send_btn) {
    const bool can_send = CanSendSide(inst, side);
    ui.send_btn.IsEnabled(can_send);
    StylePrimarySendButton(inst.palette, ui.send_btn, is_conflict);
    if (ui.send_label) {
      ui.send_label.Foreground(inst.palette(can_send ? SessionPaint{kColorWhite} : kTableHeaderFg));
    }
  }

  size_t selectable = 0;
  size_t selected = 0;
  uint64_t selected_bytes = 0;
  bool known_size = true;
  for (const auto& row : pane.rows) {
    if (row.IsDrive()) continue;
    ++selectable;
    if (pane.selection.count(row.name) == 0) continue;
    ++selected;
    if (row.IsDirectory() || row.size < 0 ||
        static_cast<uint64_t>(row.size) >
            (std::numeric_limits<uint64_t>::max)() - selected_bytes) {
      known_size = false;
    } else {
      selected_bytes += static_cast<uint64_t>(row.size);
    }
  }
  if (ui.selected_text) {
    std::string text = selected > 0
        ? FormatFtCount(inst.Label("selectedCount", "Selected {0}"), selected)
        : inst.Label("noSelection", LocalizedFt(
              inst, "No files selected", "没有选中文件", "未選取檔案"));
    if (selected > 0 && known_size) text += ", " + FormatFileSize(selected_bytes);
    ui.selected_text.Text(Utf8ToWide(text));
    ui.selected_text.Foreground(inst.palette(selected > 0 ? kFtAccentText
                                                   : kTableHeaderFg));
    SetTooltipIfNonEmpty(ui.selected_text, text);
  }
  if (ui.total_text) {
    auto total = FormatFtCount(inst.Label("totalCount", LocalizedFt(
        inst, "{0} total", "共 {0} 项", "共 {0} 項")), pane.rows.size());
    ui.total_text.Text(pane.path.empty() ? L"" : Utf8ToWide(total));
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
  if (ui.path_menu_btn) {
    ui.path_menu_btn.IsEnabled(!pane_disabled &&
                              (pane.is_windows || !pane.path.empty()));
    ui.drives_item.Visibility(pane.is_windows ? MUX::Visibility::Visible
                                             : MUX::Visibility::Collapsed);
    ui.hidden_item.IsEnabled(!pane.path.empty());
    ui.hidden_item.IsChecked(pane.has_pending ? pane.pending.hidden : pane.hidden);
  }
  if (ui.list_scroll) ui.list_scroll.IsEnabled(!pane_disabled);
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
      grid.Background(inst.palette(selected ? kRowSelectedBg : SessionPaint{kColorTransparent}));
      auto box = grid.Children().GetAt(0).as<MUXC::CheckBox>();
      auto checked = box.IsChecked();
      if (!checked || checked.Value() != selected) box.IsChecked(selected);
      auto name_cell = grid.Children().GetAt(1).as<MUXC::Grid>();
      name_cell.Children().GetAt(1).as<MUXC::TextBlock>().FontWeight(
          selected ? kWeightBold : kWeightNormal);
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
    row_grid.Height(40.0);
    row_grid.Background(inst.palette(selected ? kRowSelectedBg : SessionPaint{kColorTransparent}));
    row_grid.BorderBrush(inst.palette(kRowDivider));
    row_grid.BorderThickness(MUX::Thickness{0, 0, 0, 1});

    SetFileColumns(row_grid);

    if (!is_drive) {
      MUXC::CheckBox cb;
      StyleFileCheckBox(inst.palette, cb);
      SetA11yName(cb, row.name);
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

    MUXC::Grid name_cell;
    name_cell.ColumnSpacing(8.0);
    AddFtColumns(name_cell, {FtPixel(16), FtStar()});
    MUXC::Grid::SetColumn(name_cell, 1);
    auto icon = FtGlyph(is_drive ? L"\uEDA2" : is_dir ? L"\uE8B7" : L"\uE7C3",
                        16.0);
    icon.Foreground(inst.palette(is_dir && !is_drive ? kFtAccent : kTableHeaderFg));
    name_cell.Children().Append(icon);

    auto name_tb = FtText(inst.palette, 13.0, kFileText);
    name_tb.Text(row.wide_name);
    name_tb.FontWeight(selected ? kWeightBold : kWeightNormal);
    SetTooltipIfNonEmpty(name_tb, row.name);
    MUXC::Grid::SetColumn(name_tb, 1);
    name_cell.Children().Append(name_tb);
    row_grid.Children().Append(name_cell);

    auto add_text = [&](int col, std::string_view value) {
      auto text = FtText(inst.palette, 12.0, kFileMeta);
      text.Text(Utf8ToWide(value));
      SetTooltipIfNonEmpty(text, value);
      if (col == 4) text.TextAlignment(MUX::TextAlignment::Right);
      MUXC::Grid::SetColumn(text, col);
      row_grid.Children().Append(text);
    };
    add_text(2, FormatTimestamp(row.modified, inst.locale));
    add_text(3, FileTypeForRow(inst, row));
    add_text(4, is_dir || row.size < 0
                    ? "—" : FormatFileSize(static_cast<uint64_t>(row.size)));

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
            g.Background(it->second->palette(kPageBg));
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
            g.Background(it->second->palette(sel ? kRowSelectedBg : SessionPaint{kColorTransparent}));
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

void UpdateJobProgress(MUXC::Grid const& track, double percent) {
  const auto fill = std::clamp(percent, 0.0, 1.0);
  const auto columns = track.ColumnDefinitions();
  columns.GetAt(0).Width(FtStar(fill));
  columns.GetAt(1).Width(FtStar(1.0 - fill));
}

void RebuildJobsUi(FileTransferInstance& inst) {
  if (!inst.queue_rows_host) {
    return;
  }
  auto children = inst.queue_rows_host.Children();

  bool has_paused = false;
  bool has_cancelable = false;
  bool has_finished = false;
  for (const auto& job : inst.jobs) {
    if (job.resume) has_paused = true;
    if (job.cancel) has_cancelable = true;
    if (job.state == "done" || job.state == "error") has_finished = true;
  }
  if (inst.resume_all_btn) {
    inst.resume_all_btn.IsEnabled(inst.allowed && has_paused);
  }
  if (inst.cancel_all_btn) {
    inst.cancel_all_btn.IsEnabled(inst.allowed && has_cancelable);
  }
  if (inst.clear_finished_btn) {
    inst.clear_finished_btn.IsEnabled(has_finished);
  }
  if (inst.queue_count_text) {
    inst.queue_count_text.Text(std::to_wstring(inst.jobs.size()));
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
        UpdateJobProgress(visual.progress, job.percent);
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
    row.Height(44.0);
    row.BorderBrush(inst.palette(kRowDivider));
    row.BorderThickness({0, 0, 0, 1});
    SetQueueColumns(row);

    MUXC::Grid name_cell;
    name_cell.ColumnSpacing(8.0);
    AddFtColumns(name_cell, {FtPixel(16), FtStar()});
    auto dir_icon = FtGlyph(job.download ? L"\uE72B" : L"\uE72A", 14.0);
    dir_icon.Foreground(inst.palette(kFileMeta));
    SetTooltipIfNonEmpty(dir_icon, job.download
        ? inst.Label("download", LocalizedFt(inst, "Download", "下载", "下載"))
        : inst.Label("upload", LocalizedFt(inst, "Upload", "上传", "上傳")));
    name_cell.Children().Append(dir_icon);

    auto name = FtText(inst.palette, 13.0, kFileText);
    name.Text(Utf8ToWide(job.name));
    SetTooltipIfNonEmpty(name, job.name);
    MUXC::Grid::SetColumn(name, 1);
    name_cell.Children().Append(name);
    row.Children().Append(name_cell);

    auto status = FtText(inst.palette, 12.0, job.state == "error" ? kFtError
        : job.state == "done" ? SessionPaint{kFileMeta.light, session_night::accent_text}
                              : kFileMeta);
    status.Text(Utf8ToWide(job.status));
    SetTooltipIfNonEmpty(status, job.status);
    MUXC::Grid::SetColumn(status, 1);
    visual.status = status;
    if (job.state == "inProgress") {
      MUXC::Grid status_cell;
      status_cell.ColumnSpacing(10.0);
      AddFtColumns(status_cell, {FtStar(kProgressTrackWidth), FtStar(232)});
      status_cell.ColumnDefinitions().GetAt(0).MaxWidth(kProgressTrackWidth);

      MUXC::Grid track;
      track.Height(6.0);
      track.CornerRadius(UniformRadius(3.0));
      track.Background(inst.palette(kNeutralFill));
      track.VerticalAlignment(MUX::VerticalAlignment::Center);
      AddFtColumns(track, {FtStar(), FtStar()});
      MUXC::Border fill;
      fill.CornerRadius(UniformRadius(3.0));
      fill.Background(inst.palette(kFtAccent));
      track.Children().Append(fill);
      UpdateJobProgress(track, job.percent);
      visual.progress = track;
      status_cell.Children().Append(track);
      status_cell.Children().Append(status);
      MUXC::Grid::SetColumn(status_cell, 1);
      row.Children().Append(status_cell);
    } else {
      row.Children().Append(status);
    }

    auto add_cell_text = [&](int col, const std::string& value) {
      auto text = FtText(inst.palette, 12.0, kFileMeta);
      text.Text(Utf8ToWide(value.empty() ? "—" : value));
      if (col >= 3) {
        text.FontFamily(MUXMedia::FontFamily(L"Cascadia Mono, Consolas, Microsoft YaHei UI"));
      }
      SetTooltipIfNonEmpty(text, value);
      MUXC::Grid::SetColumn(text, col);
      row.Children().Append(text);
    };
    add_cell_text(2, job.size);
    add_cell_text(3, job.source);
    add_cell_text(4, job.destination);

    if (job.resume || job.cancel) {
      MUXC::Button action;
      visual.action = action;
      action.Width(28.0);
      action.Height(28.0);
      action.Padding({});
      action.CornerRadius(UniformRadius(8.0));
      action.HorizontalAlignment(MUX::HorizontalAlignment::Right);
      action.VerticalAlignment(MUX::VerticalAlignment::Center);
      action.Content(FtGlyph(job.resume ? L"\uE768" : L"\uE711", 14.0));
      action.IsEnabled(inst.allowed);
      StyleToolIconButton(inst.palette, action);
      auto label = job.resume ? inst.Label("resume", "Resume")
                              : inst.Label("cancel", "Cancel");
      SetTooltipIfNonEmpty(action, label);
      SetA11yName(action, label);

      int64_t job_id = job.id;
      bool is_resume = job.resume;
      action.Click([owner, job_id, is_resume](
                       winrt::Windows::Foundation::IInspectable const&,
                       MUX::RoutedEventArgs const&) {
        auto it = g_transfers.find(owner);
        if (it == g_transfers.end() || !it->second) return;
        auto& st = *it->second;
        if (!st.allowed) return;
        EmitFileTransferJobAction(st.owner_hwnd, st.session_id,
                                  is_resume ? "resume" : "cancel", &job_id);
      });
      MUXC::Grid::SetColumn(action, 5);
      row.Children().Append(action);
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
      int title_h = MulDiv(kHostCaptionHitHeight, static_cast<int>(dpi), 96);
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

// Keeps the transfer view usable when the embedded XAML cannot load.
using FtNamedControls = std::unordered_map<std::wstring, MUX::FrameworkElement>;

MUXC::Grid BuildFallbackFileTransferTree(FtNamedControls& names,
                                           const SessionPalette& paint) {
  auto add_name = [&](MUX::FrameworkElement const& element,
                      const std::wstring& name) {
    element.Name(name);
    names.emplace(name, element);
  };
  const auto auto_size = MUX::GridLengthHelper::Auto();
  auto add_rows = [](MUXC::Grid const& grid,
                     std::initializer_list<MUX::GridLength> sizes) {
    for (const auto size : sizes) {
      MUXC::RowDefinition row;
      row.Height(size);
      grid.RowDefinitions().Append(row);
    }
  };
  auto place = [](MUXC::Grid const& grid, MUX::FrameworkElement const& child,
                  int row = 0, int column = 0) {
    MUXC::Grid::SetRow(child, row);
    MUXC::Grid::SetColumn(child, column);
    grid.Children().Append(child);
  };
  auto label = [&](const std::wstring& name, double size = 12.0,
                  SessionPaint color = kFileText) {
    auto text = FtText(paint, size, color);
    add_name(text, name);
    return text;
  };
  auto tool = [&](const std::wstring& name, const wchar_t* glyph,
                 double size = 32.0) {
    MUXC::Button button;
    add_name(button, name);
    button.Width(size);
    button.Height(size);
    button.Padding({});
    button.CornerRadius(UniformRadius(8.0));
    button.Content(FtGlyph(glyph, 16.0));
    return button;
  };
  auto card = [&paint](MUXC::Grid const& content) {
    MUXC::Border border;
    border.Background(paint(kFtCard));
    border.BorderBrush(paint(kPaneBorderNormal));
    border.BorderThickness({1, 1, 1, 1});
    border.CornerRadius(UniformRadius(16.0));
    border.Child(content);
    return border;
  };
  auto pill = [&paint](MUXC::TextBlock const& text, SessionPaint bg, double height) {
    MUXC::Border border;
    border.Background(paint(bg));
    border.CornerRadius(UniformRadius(6.0));
    border.Padding({8, 0, 8, 0});
    border.Height(height);
    border.VerticalAlignment(MUX::VerticalAlignment::Center);
    border.Child(text);
    return border;
  };
  auto style_table_header = [&paint](MUXC::Grid const& header) {
    header.Background(paint(kTableHeaderBg));
    header.BorderBrush(paint(kRowDivider));
    header.BorderThickness({0, 1, 0, 1});
  };

  MUXC::Grid root;
  add_name(root, L"FileTransferRoot");
  root.Background(paint(kPageBg));
  add_rows(root, {FtPixel(kTitleBarLogicalHeight), FtStar()});

  MUXC::Grid title_bar;
  add_name(title_bar, L"TitleBarGrid");
  place(root, title_bar);
  MUXC::Grid drag;
  add_name(drag, L"TitleDragArea");
  drag.Background(Brush(kColorTransparent));
  AddFtColumns(drag, {auto_size, FtStar(), auto_size,
                      FtPixel(3 * kCaptionButtonLogicalWidth)});
  place(title_bar, drag);

  auto back = tool(L"TitleBackButton", L"\uE76B", 36.0);
  back.Margin({28, 0, 14, 0});
  back.VerticalAlignment(MUX::VerticalAlignment::Center);
  place(drag, back);
  auto title = label(L"TitleText", 20.0);
  title.FontWeight(kWeightBold);
  place(drag, title, 0, 1);

  MUXC::Border badge;
  add_name(badge, L"ConnectionBadge");
  badge.MinWidth(126.0);
  badge.MaxWidth(254.0);
  badge.Height(26.0);
  badge.CornerRadius(UniformRadius(13.0));
  badge.Padding({12, 0, 12, 0});
  badge.Margin({12, 0, 12, 0});
  badge.VerticalAlignment(MUX::VerticalAlignment::Center);
  MUXC::Grid status;
  status.ColumnSpacing(6.0);
  AddFtColumns(status, {FtPixel(8), FtStar()});
  MUXC::Border mark;
  add_name(mark, L"ConnectionMark");
  mark.Height(8.0);
  mark.CornerRadius(UniformRadius(4.0));
  mark.VerticalAlignment(MUX::VerticalAlignment::Center);
  place(status, mark);
  auto connection = label(L"ConnectionText");
  connection.FontWeight(kWeightSemiBold);
  place(status, connection, 0, 1);
  badge.Child(status);
  place(drag, badge, 0, 2);

  MUXC::Grid caption;
  AddFtColumns(caption, {FtStar(), FtStar(), FtStar()});
  auto add_caption = [&](int col, const wchar_t* name, const wchar_t* glyph) {
    MUXC::Button button;
    add_name(button, name);
    button.Padding({});
    button.CornerRadius(UniformRadius(0));
    button.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
    button.VerticalAlignment(MUX::VerticalAlignment::Stretch);
    auto icon = FtGlyph(glyph, 10.0);
    if (col == 1) add_name(icon, L"MaximizeGlyph");
    button.Content(icon);
    place(caption, button, 0, col);
  };
  add_caption(0, L"MinimizeButton", L"\uE921");
  add_caption(1, L"MaximizeButton", L"\uE922");
  add_caption(2, L"CloseButton", L"\uE8BB");
  place(drag, caption, 0, 3);

  MUXC::Grid body;
  add_name(body, L"BodyGrid");
  body.Padding({28, 0, 28, 24});
  body.RowSpacing(12.0);
  add_rows(body, {FtStar(), FtPixel(222)});
  place(root, body, 1);

  MUXC::Grid panes;
  panes.ColumnSpacing(12.0);
  AddFtColumns(panes, {FtStar(), FtPixel(96), FtStar()});
  place(body, panes);
  MUXC::StackPanel sends;
  sends.Spacing(10.0);
  sends.VerticalAlignment(MUX::VerticalAlignment::Center);
  place(panes, sends, 0, 1);

  auto build_pane = [&](bool local) {
    const std::wstring prefix = local ? L"Local" : L"Remote";
    MUXC::Grid content;
    add_rows(content, {FtPixel(44), FtPixel(44), auto_size, FtPixel(32),
                       FtStar(), FtPixel(35)});
    auto pane_card = card(content);
    add_name(pane_card, prefix + L"PaneCard");
    place(panes, pane_card, 0, local ? 0 : 2);

    MUXC::Button send;
    add_name(send, prefix + L"SendButton");
    send.Width(88.0);
    send.Height(34.0);
    send.Padding({});
    send.CornerRadius(UniformRadius(17.0));
    send.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    send.IsEnabled(false);
    MUXC::StackPanel send_content;
    send_content.Orientation(MUXC::Orientation::Horizontal);
    send_content.Spacing(5.0);
    MUXC::TextBlock send_label;
    add_name(send_label, prefix + L"SendLabel");
    send_label.FontFamily(UiFont());
    send_label.FontSize(13.0);
    send_label.FontWeight(kWeightSemiBold);
    auto arrow = FtGlyph(local ? L"\uE72A" : L"\uE72B", 12.0);
    if (!local) send_content.Children().Append(arrow);
    send_content.Children().Append(send_label);
    if (local) send_content.Children().Append(arrow);
    send.Content(send_content);
    sends.Children().Append(send);

    MUXC::Grid heading;
    heading.Padding({16, 0, 16, 0});
    heading.ColumnSpacing(8.0);
    AddFtColumns(heading, {auto_size, FtStar()});
    auto side = label(prefix + L"BadgeText", 12.0,
                      local ? kFileMeta : kFtAccentOnFill);
    side.FontWeight(kWeightSemiBold);
    place(heading, pill(side, local ? kNeutralFill : kFtAccentSoft, 20.0));
    auto name = label(prefix + L"NameText", 14.0);
    name.FontWeight(kWeightSemiBold);
    place(heading, name, 0, 1);
    place(content, heading);

    MUXC::Grid toolbar;
    toolbar.Padding({16, 0, 16, 0});
    toolbar.ColumnSpacing(6.0);
    toolbar.VerticalAlignment(MUX::VerticalAlignment::Top);
    AddFtColumns(toolbar, {auto_size, FtStar()});
    MUXC::StackPanel tools;
    tools.Orientation(MUXC::Orientation::Horizontal);
    tools.Spacing(6.0);
    tools.Children().Append(tool(prefix + L"BackButton", L"\uE76B"));
    tools.Children().Append(tool(prefix + L"UpButton", L"\uE74A"));
    tools.Children().Append(tool(prefix + L"RefreshButton", L"\uE72C"));
    tools.Children().Append(tool(prefix + L"HomeButton", L"\uE80F"));
    place(toolbar, tools);

    MUXC::Border path_border;
    path_border.Height(32.0);
    path_border.Background(paint(kPageBg));
    path_border.CornerRadius(UniformRadius(8.0));
    MUXC::Grid path_grid;
    AddFtColumns(path_grid, {FtPixel(32), FtStar(), FtPixel(32)});
    auto folder = FtGlyph(L"\uE8B7", 14.0);
    folder.Foreground(paint(kFileMeta));
    folder.IsHitTestVisible(false);
    place(path_grid, folder);
    MUXC::TextBox path;
    add_name(path, prefix + L"PathBox");
    path.FontFamily(MUXMedia::FontFamily(L"Cascadia Mono, Consolas, Microsoft YaHei UI"));
    path.FontSize(12.0);
    path.Foreground(paint(kFileText));
    path.Background(Brush(kColorTransparent));
    path.BorderThickness({});
    path.Padding({});
    path.MinHeight(0.0);
    path.MinWidth(0.0);
    path.Height(32.0);
    path.VerticalContentAlignment(MUX::VerticalAlignment::Center);
    place(path_grid, path, 0, 1);
    place(path_grid, tool(prefix + L"PathMenuButton", L"\uE70D"), 0, 2);
    path_border.Child(path_grid);
    place(toolbar, path_border, 0, 1);
    place(content, toolbar, 1);

    MUXC::Border error;
    add_name(error, prefix + L"ErrorBanner");
    error.Visibility(MUX::Visibility::Collapsed);
    error.Background(paint(kFtErrorFill));
    error.Padding({16, 4, 16, 4});
    auto error_text = label(prefix + L"ErrorText", 12.0, kFtError);
    error_text.TextWrapping(MUX::TextWrapping::Wrap);
    error.Child(error_text);
    place(content, error, 2);

    MUXC::Grid headers;
    SetFileColumns(headers);
    style_table_header(headers);
    MUXC::CheckBox select_all;
    add_name(select_all, prefix + L"SelectAllBox");
    place(headers, select_all);
    place(headers, label(prefix + L"HeaderName", 12.0, kTableHeaderFg), 0, 1);
    place(headers, label(prefix + L"HeaderModified", 12.0, kTableHeaderFg), 0, 2);
    place(headers, label(prefix + L"HeaderType", 12.0, kTableHeaderFg), 0, 3);
    auto size = label(prefix + L"HeaderSize", 12.0, kTableHeaderFg);
    size.HorizontalAlignment(MUX::HorizontalAlignment::Right);
    place(headers, size, 0, 4);
    place(content, headers, 3);

    MUXC::Grid list;
    MUXC::ScrollViewer scroll;
    add_name(scroll, prefix + L"ListScroll");
    scroll.VerticalScrollBarVisibility(MUXC::ScrollBarVisibility::Auto);
    scroll.HorizontalScrollBarVisibility(MUXC::ScrollBarVisibility::Disabled);
    place(list, scroll);
    auto empty = label(prefix + L"EmptyText", 13.0, kTableHeaderFg);
    empty.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    empty.Visibility(MUX::Visibility::Collapsed);
    place(list, empty);
    MUXC::ProgressRing ring;
    add_name(ring, prefix + L"LoadingRing");
    ring.Width(24.0);
    ring.Height(24.0);
    ring.IsActive(false);
    ring.Visibility(MUX::Visibility::Collapsed);
    ring.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    ring.VerticalAlignment(MUX::VerticalAlignment::Center);
    ring.Foreground(paint(kFtAccent));
    place(list, ring);
    place(content, list, 4);

    MUXC::Grid footer;
    footer.Padding({16, 0, 16, 0});
    footer.ColumnSpacing(8.0);
    footer.BorderBrush(paint(kRowDivider));
    footer.BorderThickness({0, 1, 0, 0});
    AddFtColumns(footer, {FtStar(), auto_size});
    place(footer, label(prefix + L"SelectedText", 12.0, kTableHeaderFg));
    place(footer, label(prefix + L"TotalText", 12.0, kTableHeaderFg), 0, 1);
    place(content, footer, 5);
  };
  build_pane(true);
  build_pane(false);
  auto hint = label(L"SendHintText", 11.0, kTableHeaderFg);
  hint.Height(26.0);
  hint.TextAlignment(MUX::TextAlignment::Center);
  sends.Children().Append(hint);

  MUXC::Grid queue;
  add_rows(queue, {FtPixel(46), FtPixel(30), FtStar()});
  auto queue_card = card(queue);
  add_name(queue_card, L"QueueCard");
  place(body, queue_card, 1);

  MUXC::Grid queue_title;
  queue_title.Padding({16, 0, 16, 0});
  queue_title.ColumnSpacing(8.0);
  AddFtColumns(queue_title, {FtStar(), auto_size});
  MUXC::StackPanel queue_info;
  queue_info.Orientation(MUXC::Orientation::Horizontal);
  queue_info.Spacing(8.0);
  queue_info.VerticalAlignment(MUX::VerticalAlignment::Center);
  auto queue_label = label(L"QueueTitleText", 15.0);
  queue_label.FontWeight(kWeightBold);
  queue_info.Children().Append(queue_label);
  auto count = label(L"QueueCountText", 12.0, kFtAccentOnFill);
  count.FontWeight(kWeightSemiBold);
  queue_info.Children().Append(pill(count, kFtAccentSoft, 22.0));
  place(queue_title, queue_info);

  MUXC::StackPanel queue_actions;
  queue_actions.Orientation(MUXC::Orientation::Horizontal);
  queue_actions.Spacing(8.0);
  queue_actions.VerticalAlignment(MUX::VerticalAlignment::Center);
  for (auto name : {L"ResumeAllButton", L"CancelAllButton", L"ClearFinishedButton"}) {
    MUXC::Button button;
    add_name(button, name);
    button.Height(24.0);
    button.CornerRadius(UniformRadius(8.0));
    button.Padding({10, 0, 10, 0});
    button.FontFamily(UiFont());
    button.FontSize(12.0);
    queue_actions.Children().Append(button);
  }
  place(queue_title, queue_actions, 0, 1);
  place(queue, queue_title);

  MUXC::Grid queue_headers;
  SetQueueColumns(queue_headers);
  style_table_header(queue_headers);
  const wchar_t* header_names[] = {
      L"QueueHeaderName", L"QueueHeaderStatus", L"QueueHeaderSize",
      L"QueueHeaderSource", L"QueueHeaderDestination", L"QueueHeaderAction"};
  for (int col = 0; col < static_cast<int>(std::size(header_names)); ++col) {
    auto text = label(header_names[col], 12.0, kTableHeaderFg);
    if (col == 5) text.HorizontalAlignment(MUX::HorizontalAlignment::Right);
    place(queue_headers, text, 0, col);
  }
  place(queue, queue_headers, 1);

  MUXC::Grid queue_body;
  MUXC::ScrollViewer queue_scroll;
  queue_scroll.VerticalScrollBarVisibility(MUXC::ScrollBarVisibility::Auto);
  queue_scroll.HorizontalScrollBarVisibility(MUXC::ScrollBarVisibility::Disabled);
  MUXC::StackPanel queue_rows;
  add_name(queue_rows, L"QueueRowsHost");
  queue_scroll.Content(queue_rows);
  place(queue_body, queue_scroll);
  auto empty_queue = label(L"QueueEmptyText", 12.0, kTableHeaderFg);
  empty_queue.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  place(queue_body, empty_queue);
  place(queue, queue_body, 2);
  return root;
}

winrt::Windows::Foundation::IInspectable FindFtControl(
    MUXC::Grid const& root, const FtNamedControls& fallback_names,
    const std::wstring& name) {
  if (fallback_names.empty()) return root.FindName(name);
  const auto it = fallback_names.find(name);
  return it == fallback_names.end() ? nullptr : it->second;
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
                      const FtNamedControls& fallback_names,
                      FtSide side) {
  auto& pane = inst.Pane(side);
  auto& ui = pane.ui;
  std::wstring pfx = (side == FtSide::Local) ? L"Local" : L"Remote";

  auto find = [&](const std::wstring& suffix) {
    return FindFtControl(root, fallback_names, pfx + suffix);
  };
  ui.card = find(L"PaneCard").try_as<MUXC::Border>();
  ui.send_btn = find(L"SendButton").try_as<MUXC::Button>();
  ui.send_label = find(L"SendLabel").try_as<MUXC::TextBlock>();
  ui.name_text = find(L"NameText").try_as<MUXC::TextBlock>();
  ui.badge_text = find(L"BadgeText").try_as<MUXC::TextBlock>();
  ui.selected_text = find(L"SelectedText").try_as<MUXC::TextBlock>();
  ui.total_text = find(L"TotalText").try_as<MUXC::TextBlock>();
  ui.back_btn = find(L"BackButton").try_as<MUXC::Button>();
  ui.up_btn = find(L"UpButton").try_as<MUXC::Button>();
  ui.home_btn = find(L"HomeButton").try_as<MUXC::Button>();
  ui.path_menu_btn = find(L"PathMenuButton").try_as<MUXC::Button>();
  ui.path_box = find(L"PathBox").try_as<MUXC::TextBox>();
  ui.refresh_btn = find(L"RefreshButton").try_as<MUXC::Button>();
  ui.error_banner = find(L"ErrorBanner").try_as<MUXC::Border>();
  ui.error_text = find(L"ErrorText").try_as<MUXC::TextBlock>();
  ui.select_all_box = find(L"SelectAllBox").try_as<MUXC::CheckBox>();
  ui.header_name = find(L"HeaderName").try_as<MUXC::TextBlock>();
  ui.header_modified = find(L"HeaderModified").try_as<MUXC::TextBlock>();
  ui.header_type = find(L"HeaderType").try_as<MUXC::TextBlock>();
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
    StylePrimarySendButton(inst.palette, ui.send_btn, false);
    SetTooltipIfNonEmpty(ui.send_btn, inst.Label("send"));
    SetA11yName(ui.send_btn, inst.Label("send"));
  }
  if (ui.header_name) {
    ui.header_name.Text(Utf8ToWide(inst.Label("name")));
  }
  if (ui.header_modified) {
    ui.header_modified.Text(Utf8ToWide(inst.Label("modified")));
  }
  if (ui.header_type) {
    ui.header_type.Text(Utf8ToWide(
        inst.Label("type", LocalizedFt(inst, "Type", "类型", "類型"))));
  }
  if (ui.header_size) {
    ui.header_size.Text(Utf8ToWide(inst.Label("size")));
  }
  if (ui.empty_text) {
    ui.empty_text.Text(
        Utf8ToWide(inst.Label("empty", "\xE6\x9A\x82\xE6\x97\xA0\xE6\x96\x87\xE4\xBB\xB6")));
  }

  StyleToolIconButton(inst.palette, ui.back_btn);
  StyleToolIconButton(inst.palette, ui.up_btn);
  StyleToolIconButton(inst.palette, ui.home_btn);
  StyleToolIconButton(inst.palette, ui.refresh_btn);
  StyleToolIconButton(inst.palette, ui.path_menu_btn, true);

  SetTooltipIfNonEmpty(ui.back_btn, inst.Label("back"));
  SetTooltipIfNonEmpty(ui.up_btn, inst.Label("up"));
  SetTooltipIfNonEmpty(ui.home_btn, inst.Label("home"));
  SetTooltipIfNonEmpty(ui.refresh_btn, inst.Label("refresh"));
  SetA11yName(ui.back_btn, inst.Label("back"));
  SetA11yName(ui.up_btn, inst.Label("up"));
  SetA11yName(ui.home_btn, inst.Label("home"));
  SetA11yName(ui.refresh_btn, inst.Label("refresh"));
  if (ui.select_all_box) {
    StyleFileCheckBox(inst.palette, ui.select_all_box);
    const auto label = inst.Label("selectAll", "Select all");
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
  if (ui.path_menu_btn) {
    const auto label = inst.Label("pathMenu", LocalizedFt(
        inst, "Folder options", "目录选项", "目錄選項"));
    SetTooltipIfNonEmpty(ui.path_menu_btn, label);
    SetA11yName(ui.path_menu_btn, label);
    MUXC::MenuFlyout menu;
    ui.drives_item = MUXC::MenuFlyoutItem();
    ui.drives_item.Text(Utf8ToWide(inst.Label("drives", "This PC")));
    ui.hidden_item = MUXC::ToggleMenuFlyoutItem();
    ui.hidden_item.Text(Utf8ToWide(inst.Label("hidden", "Show hidden files")));
    menu.Items().Append(ui.drives_item);
    menu.Items().Append(ui.hidden_item);
    ui.path_menu_btn.Flyout(menu);
    ui.drives_click = ui.drives_item.Click(
        winrt::auto_revoke,
        [owner, side](winrt::Windows::Foundation::IInspectable const&,
                      MUX::RoutedEventArgs const&) {
          auto it = g_transfers.find(owner);
          if (it != g_transfers.end() && it->second) {
            BrowsePane(*it->second, side, "/", "path");
          }
        });
    ui.hidden_click = ui.hidden_item.Click(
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

void BindControls(FileTransferInstance& inst,
                  MUXC::Grid const& root,
                  const FtNamedControls& fallback_names) {
  auto find = [&](const std::wstring& name) {
    return FindFtControl(root, fallback_names, name);
  };
  inst.root_grid = root;
  inst.title_bar_grid = find(L"TitleBarGrid").try_as<MUXC::Grid>();
  inst.title_drag_area = find(L"TitleDragArea").try_as<MUXC::Grid>();
  inst.title_back_btn = find(L"TitleBackButton").try_as<MUXC::Button>();
  inst.title_text = find(L"TitleText").try_as<MUXC::TextBlock>();
  inst.connection_badge =
      find(L"ConnectionBadge").try_as<MUXC::Border>();
  inst.connection_mark = find(L"ConnectionMark").try_as<MUXC::Border>();
  inst.connection_text =
      find(L"ConnectionText").try_as<MUXC::TextBlock>();
  inst.min_btn = find(L"MinimizeButton").try_as<MUXC::Button>();
  inst.max_btn = find(L"MaximizeButton").try_as<MUXC::Button>();
  inst.max_glyph = find(L"MaximizeGlyph").try_as<MUXC::FontIcon>();
  inst.close_btn = find(L"CloseButton").try_as<MUXC::Button>();
  inst.body_grid = find(L"BodyGrid").try_as<MUXC::Grid>();

  inst.queue_title_text =
      find(L"QueueTitleText").try_as<MUXC::TextBlock>();
  inst.queue_count_text =
      find(L"QueueCountText").try_as<MUXC::TextBlock>();
  inst.resume_all_btn =
      find(L"ResumeAllButton").try_as<MUXC::Button>();
  inst.cancel_all_btn =
      find(L"CancelAllButton").try_as<MUXC::Button>();
  inst.clear_finished_btn =
      find(L"ClearFinishedButton").try_as<MUXC::Button>();
  inst.queue_header_name =
      find(L"QueueHeaderName").try_as<MUXC::TextBlock>();
  inst.queue_header_status =
      find(L"QueueHeaderStatus").try_as<MUXC::TextBlock>();
  inst.queue_header_size =
      find(L"QueueHeaderSize").try_as<MUXC::TextBlock>();
  inst.queue_header_source =
      find(L"QueueHeaderSource").try_as<MUXC::TextBlock>();
  inst.queue_header_dest =
      find(L"QueueHeaderDestination").try_as<MUXC::TextBlock>();
  inst.queue_header_action =
      find(L"QueueHeaderAction").try_as<MUXC::TextBlock>();
  inst.queue_rows_host =
      find(L"QueueRowsHost").try_as<MUXC::StackPanel>();
  inst.queue_empty_text =
      find(L"QueueEmptyText").try_as<MUXC::TextBlock>();

  UpdateTitleText(inst);
  if (auto hint = find(L"SendHintText").try_as<MUXC::TextBlock>()) {
    hint.Text(Utf8ToWide(LocalizedFt(inst, "Select files\nto send",
                                       "选中文件后\n点发送", "選取檔案後\n點傳送")));
  }
  if (inst.title_back_btn) {
    auto back = inst.Label("back", "Back");
    StyleToolIconButton(inst.palette, inst.title_back_btn);
    inst.title_back_btn.Background(inst.palette(kNeutralFill));
    SetTooltipIfNonEmpty(inst.title_back_btn, back);
    SetA11yName(inst.title_back_btn, back);
  }
  StyleCaptionButtonFt(inst.palette, inst.min_btn, false);
  StyleCaptionButtonFt(inst.palette, inst.max_btn, false);
  StyleCaptionButtonFt(inst.palette, inst.close_btn, true);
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
    StyleQueueHeaderButton(inst.palette, inst.resume_all_btn);
  }
  if (inst.cancel_all_btn) {
    inst.cancel_all_btn.Content(winrt::box_value(
        Utf8ToWide(inst.Label("cancelAll", "\xE5\x85\xA8\xE9\x83\xA8\xE5\x8F\x96\xE6\xB6\x88"))));
    StyleQueueHeaderButton(inst.palette, inst.cancel_all_btn);
  }
  if (inst.clear_finished_btn) {
    inst.clear_finished_btn.Content(winrt::box_value(Utf8ToWide(
        inst.Label("clearFinished", "\xE6\xB8\x85\xE9\x99\xA4\xE5\xAE\x8C\xE7\xBB\x93\xE4\xBB\xBB\xE5\x8A\xA1"))));
    StyleQueueHeaderButton(inst.palette, inst.clear_finished_btn);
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
  auto close_owner = [owner](winrt::Windows::Foundation::IInspectable const&,
                             MUX::RoutedEventArgs const&) {
    if (IsWindow(owner)) PostMessageW(owner, WM_CLOSE, 0, 0);
  };
  if (inst.title_back_btn) {
    inst.title_back_revoker = inst.title_back_btn.Click(winrt::auto_revoke,
                                                       close_owner);
  }
  if (inst.close_btn) {
    inst.close_click_revoker = inst.close_btn.Click(winrt::auto_revoke,
                                                   close_owner);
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

  BindPaneControls(inst, root, fallback_names, FtSide::Local);
  BindPaneControls(inst, root, fallback_names, FtSide::Remote);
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
      } catch (...) {
        LogDebug("FileTransferWindow.xaml load failed; using fallback.");
      }
    }
    FtNamedControls fallback_names;
    if (!root) {
      root = BuildFallbackFileTransferTree(fallback_names, inst->palette);
    }

    inst->palette.Bind(root);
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
    BindControls(*inst, root, fallback_names);
    if (!inst->body_grid || !inst->title_back_btn || !inst->min_btn ||
        !inst->max_btn || !inst->close_btn || !inst->queue_rows_host ||
        !inst->panes[0].ui.rows_host || !inst->panes[1].ui.rows_host) {
      source.Close();
      return false;
    }
    ApplyTitleBarColors(*inst);
    RefreshAllChrome(*inst);
    RebuildJobsUi(*inst);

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
    // The host sets the available strip height while a Flutter dialog is open.
    const double title_height = title_only
        ? std::clamp(h * 96.0 / QueryHwndDpiFt(owner_hwnd), 0.0,
                     kTitleBarLogicalHeight)
        : kTitleBarLogicalHeight;
    auto title_row = inst.root_grid.RowDefinitions().GetAt(0);
    if (title_row.Height().Value != title_height) {
      title_row.Height(FtPixel(title_height));
    }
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
    UpdateTitleText(inst);
  }
  inst.connection = FtConnection::Connected;
  inst.job_action_error.clear();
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
  inst.connection = connected ? FtConnection::Connected
                              : FtConnection::Disconnected;
  inst.job_action_error.clear();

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
      r.size = ev.GetInt("size", -1);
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
  inst.job_action_error = inst.Label(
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

// Kept for the shared brand-icon refresh callback.
void OnFileTransferBrandIconUpdated() {}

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
  inst->title_back_revoker.revoke();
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
