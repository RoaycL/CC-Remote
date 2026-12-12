#include "pch.h"

#include "md_session_palette.h"
#include <winrt/Microsoft.UI.Xaml.Data.h>

#include "md_appearance.h"
#include "md_native_core.h"
#include "md_winui_internal.h"
#include "md_device_gallery.h"
#include "md_classic_palette.h"
#include "md_incoming_card.h"
#include "md_open_session_icon.h"
#include "md_status_dialogs.h"
#include "md_tray_menu.h"

namespace md_winui_internal {
namespace {

namespace MUXM = winrt::Microsoft::UI::Xaml::Markup;

struct ElapsedEntry {
  MUXC::TextBlock label{nullptr};
  int64_t since_ms = 0;
  std::string format;
};

struct IncomingDurationRef {
  std::string id;
  MUXC::TextBlock label{nullptr};
  std::string cached_text;
};

struct GalleryRequest {
  enum class Kind { Connect, Share, Tool };
  Kind kind;
  std::string peer_id;
  int64_t tool = -1;
};

struct PortForwardDraft {
  int64_t id = 0;
  std::string peer;
  std::string local;
  std::string remote;
  std::string name;
};

struct PageState {
  MUXC::Grid root{nullptr};
  MUXC::ScrollViewer scroll{nullptr};
  MUXC::Grid content_host{nullptr};
  MUXC::Grid incoming_host{nullptr};

  std::string current_kind;
  bool gallery_rendered = false;
  bool gallery_chinese = false;
  MUXC::Border gallery_sessions{nullptr};
  std::vector<GalleryOutgoingSession> gallery_outgoing;
  std::optional<GalleryRequest> gallery_request;
  PortForwardDraft port_forward_draft;
  MdJsonValue last_page;
  MdJsonValue last_device_bar;
  MUXC::StackPanel device_card{nullptr};
  winrt::weak_ref<MUXC::Image> device_blur_image;
  uint64_t generation = 0;

  // DevicePage local UI state.
  std::string device_id;
  bool device_sessions_open = false;
  MUD::DispatcherQueueTimer session_clock{nullptr};
  MUD::DispatcherQueueTimer::Tick_revoker session_clock_revoker;
  std::vector<ElapsedEntry> elapsed_entries;

  // Expanded incoming being-controlled overlay state (PageHost Layer 1).
  MUXC::Border incoming_panel{nullptr};
  MUXMedia::ScaleTransform incoming_scale{nullptr};
  MUXC::TextBlock incoming_title_text{nullptr};
  MUXC::TextBlock incoming_subtitle_text{nullptr};
  MUXC::Button incoming_collapse_btn{nullptr};
  MUXC::Button::Click_revoker incoming_collapse_revoker;
  MUXC::Button incoming_disconnect_all_btn{nullptr};
  MUXC::Button::Click_revoker incoming_disconnect_all_revoker;
  MUXC::ScrollViewer incoming_scroll{nullptr};
  MUXC::StackPanel incoming_list_host{nullptr};
  MUXA::Storyboard incoming_anim{nullptr};
  MUXA::Storyboard::Completed_revoker incoming_anim_revoker;
  uint64_t incoming_anim_token = 0;
  std::chrono::steady_clock::time_point incoming_anim_start{};
  double incoming_anim_from_opacity = 0.0;
  double incoming_anim_to_opacity = 0.0;
  double incoming_anim_from_scale = 0.96;
  double incoming_anim_to_scale = 0.96;
  bool incoming_anim_expanding = false;
  bool incoming_expanded = false;
  bool incoming_compact = false;
  std::string incoming_title_cached;
  std::string incoming_subtitle_cached;
  std::string incoming_collapse_tip_cached;
  std::string incoming_disconnect_all_cached;
  bool incoming_busy_cached = false;
  MdJsonValue incoming_last_structure;
  std::vector<IncomingDurationRef> incoming_duration_labels;
  std::unordered_map<std::string, std::string> incoming_timer_durations;

  // AssistPage local UI state (kept across rebuilds so typing/focus survive).
  bool assist_show_code = true;
  MUXC::TextBox assist_partner_box{nullptr};
  MUXC::TextBox::TextChanged_revoker assist_text_revoker;
  MUX::UIElement::KeyDown_revoker assist_key_revoker;
  MUXC::Button assist_connect_btn{nullptr};

  // Single-vs-double-tap debounce timer for AllDevices / Favorites rows.
  MUD::DispatcherQueueTimer click_timer{nullptr};
  MUD::DispatcherQueueTimer::Tick_revoker click_timer_revoker;
};

PageState g_pages;
constexpr double kPreviewScale = 1.05;

void EmitPageEvent(std::string_view id) {
  std::string owned(id);
  EmitShellEvent("page", &owned);
}

void EmitPageEventInt(std::string_view id, int64_t value) {
  std::string owned(id);
  EmitShellEvent("page", &owned, &value);
}

void EmitPageEventString(std::string_view id, std::string_view value) {
  EmitShellEventString("page", id, value);
}

struct DevicePageActions {
  int64_t revision;
  uint64_t generation = g_pages.generation;

  void Send(std::string_view id, std::optional<std::string_view> text = {},
            const int64_t* choice = nullptr) const {
    if (!revision) {
      if (text) EmitPageEventString(id, *text);
      else if (choice) EmitPageEventInt(id, *choice);
      else EmitPageEvent(id);
      return;
    }
    if (generation != g_pages.generation || g_pages.incoming_expanded ||
        IsShellBlocked() || !IsWindowVisible(GetHostHwnd())) return;
    MdJsonValue event;
    event.type = MdJsonValue::Type::kObject;
    auto& stamp = event.object_val["revision"];
    stamp.type = MdJsonValue::Type::kInt;
    stamp.int_val = revision;
    if (text) {
      auto& value = event.object_val["value"];
      value.type = MdJsonValue::Type::kString;
      value.string_val = *text;
    } else if (choice) {
      auto& value = event.object_val["value"];
      value.type = MdJsonValue::Type::kInt;
      value.int_val = *choice;
    }
    EmitShellEventRawValue("bootstrapDevice", id, MdJsonStringify(event));
  }
};

struct ListPageActions {
  NativeCoreSurface surface;
  int64_t revision;
  uint64_t generation = g_pages.generation;

  std::string_view DartEventType() const {
    if (!HasNativeCore()) return "page";
    if (generation != g_pages.generation || g_pages.incoming_expanded ||
        IsShellBlocked() || !IsWindow(GetHostHwnd())) {
      return {};
    }
    return surface == NativeCoreSurface::Favorites ? "nativeCoreFavoritesFallback"
                                                   : "nativeCoreAllDevicesFallback";
  }

  void Send(std::string_view id, std::optional<std::string_view> value = {},
            bool double_click = false) const {
    if (revision) {
      SendNativeCoreAction(surface, revision, id, value, double_click);
      return;
    }
    if (const auto type = DartEventType(); !type.empty()) {
      if (value) {
        EmitShellEventString(type, id, *value);
      } else {
        const std::string owned(id);
        EmitShellEvent(type, &owned);
      }
    }
  }
};

bool GalleryPageCanAct(uint64_t generation) {
  return generation == g_pages.generation && g_pages.gallery_rendered &&
         IsDeviceGalleryActive() &&
         !g_pages.incoming_expanded && !IsShellBlocked() &&
         IsWindowVisible(GetHostHwnd());
}

void StopClickTimer() {
  g_pages.click_timer_revoker.revoke();
  if (g_pages.click_timer) {
    try {
      g_pages.click_timer.Stop();
    } catch (...) {
    }
    g_pages.click_timer = nullptr;
  }
}

void StopSessionClock() {
  g_pages.session_clock_revoker.revoke();
  if (g_pages.session_clock) {
    try {
      g_pages.session_clock.Stop();
    } catch (...) {
    }
    g_pages.session_clock = nullptr;
  }
  g_pages.elapsed_entries.clear();
}

std::string FormatElapsedText(int64_t since_ms, std::string_view format_tpl) {
  using namespace std::chrono;
  int64_t now_ms =
      duration_cast<milliseconds>(system_clock::now().time_since_epoch())
          .count();
  int64_t diff_sec = (now_ms - since_ms) / 1000;
  if (diff_sec < 0) {
    diff_sec = 0;
  }
  int64_t hours = diff_sec / 3600;
  int64_t mins = (diff_sec / 60) % 60;
  int64_t secs = diff_sec % 60;
  char time_buf[32];
  std::snprintf(time_buf, sizeof(time_buf), "%02lld:%02lld:%02lld",
                static_cast<long long>(hours), static_cast<long long>(mins),
                static_cast<long long>(secs));
  std::string out(format_tpl);
  size_t pos = out.find("{0}");
  if (pos != std::string::npos) {
    out.replace(pos, 3, time_buf);
  } else if (out.empty()) {
    out = time_buf;
  }
  return out;
}

void StartSessionClockIfNeeded() {
  if (g_pages.elapsed_entries.empty()) {
    return;
  }
  auto dq = GetDispatcherQueue();
  auto alive = GetLifetime();
  if (!dq || !alive) {
    return;
  }
  uint64_t gen = g_pages.generation;
  auto timer = dq.CreateTimer();
  timer.Interval(std::chrono::milliseconds(1000));
  timer.IsRepeating(true);
  g_pages.session_clock_revoker = timer.Tick(
      winrt::auto_revoke,
      [alive, gen](MUD::DispatcherQueueTimer const&,
                   winrt::Windows::Foundation::IInspectable const&) {
        if (!alive->load() || g_pages.generation != gen) {
          return;
        }
        for (const auto& entry : g_pages.elapsed_entries) {
          if (entry.label) {
            entry.label.Text(
                Utf8ToWide(FormatElapsedText(entry.since_ms, entry.format)));
          }
        }
      });
  g_pages.session_clock = timer;
  timer.Start();
}

void ScheduleSingleClick(std::function<void()> action) {
  StopClickTimer();
  auto dq = GetDispatcherQueue();
  auto alive = GetLifetime();
  if (!dq || !alive) {
    action();
    return;
  }
  uint64_t gen = g_pages.generation;
  UINT dbl_ms = GetDoubleClickTime();
  auto timer = dq.CreateTimer();
  timer.Interval(std::chrono::milliseconds(dbl_ms > 0 ? dbl_ms : 500));
  timer.IsRepeating(false);
  g_pages.click_timer_revoker = timer.Tick(
      winrt::auto_revoke,
      [alive, gen, action = std::move(action)](
          MUD::DispatcherQueueTimer const& sender,
          winrt::Windows::Foundation::IInspectable const&) {
        if (!alive->load() || g_pages.generation != gen ||
            sender != g_pages.click_timer) {
          return;
        }
        StopClickTimer();
        if (!IsShellBlocked()) {
          action();
        }
      });
  g_pages.click_timer = timer;
  timer.Start();
}

void SuppressCardTapOnButton(MUXC::Button const& btn) {
  btn.Tapped([](winrt::Windows::Foundation::IInspectable const&,
                MUXI::TappedRoutedEventArgs const& e) { e.Handled(true); });
  btn.DoubleTapped([](winrt::Windows::Foundation::IInspectable const&,
                      MUXI::DoubleTappedRoutedEventArgs const& e) {
    e.Handled(true);
  });
}

void StyleBorderedButton(MUXC::Button const& btn,
                         WUI::Color normal_bg,
                         WUI::Color hover_bg,
                         WUI::Color pressed_bg,
                         WUI::Color disabled_bg,
                         WUI::Color normal_fg,
                         WUI::Color hover_fg,
                         WUI::Color pressed_fg,
                         WUI::Color disabled_fg,
                         WUI::Color normal_border,
                         WUI::Color hover_border,
                         WUI::Color pressed_border,
                         double border_thickness = 1.0) {
  btn.Background(Brush(normal_bg));
  btn.Foreground(Brush(normal_fg));
  btn.BorderBrush(Brush(normal_border));
  btn.BorderThickness(MUX::Thickness{border_thickness, border_thickness,
                                     border_thickness, border_thickness});
  auto res = btn.Resources();
  res.Insert(winrt::box_value(L"ButtonBackgroundPointerOver"), Brush(hover_bg));
  res.Insert(winrt::box_value(L"ButtonBackgroundPressed"), Brush(pressed_bg));
  res.Insert(winrt::box_value(L"ButtonBackgroundDisabled"), Brush(disabled_bg));
  res.Insert(winrt::box_value(L"ButtonForegroundPointerOver"), Brush(hover_fg));
  res.Insert(winrt::box_value(L"ButtonForegroundPressed"), Brush(pressed_fg));
  res.Insert(winrt::box_value(L"ButtonForegroundDisabled"), Brush(disabled_fg));
  res.Insert(winrt::box_value(L"ButtonBorderBrushPointerOver"),
             Brush(hover_border));
  res.Insert(winrt::box_value(L"ButtonBorderBrushPressed"),
             Brush(pressed_border));
  res.Insert(winrt::box_value(L"ButtonBorderBrushDisabled"),
             Brush(normal_border));
}

MUXC::TextBlock MakeText(std::string_view utf8,
                         double size,
                         WUIT::FontWeight weight,
                         WUI::Color color) {
  MUXC::TextBlock tb;
  tb.Text(Utf8ToWide(utf8));
  tb.FontFamily(UiFont());
  tb.FontSize(size);
  tb.FontWeight(weight);
  tb.Foreground(Brush(color));
  tb.VerticalAlignment(MUX::VerticalAlignment::Center);
  return tb;
}

MUXC::FontIcon MakeIcon(std::string_view symbol,
                        double size,
                        WUI::Color color,
                        std::string_view fallback = {}) {
  MUXC::FontIcon icon;
  icon.FontFamily(IconFont());
  icon.Glyph(MdMapSfSymbol(symbol, fallback));
  icon.FontSize(size);
  icon.Foreground(Brush(color));
  icon.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  icon.VerticalAlignment(MUX::VerticalAlignment::Center);
  return icon;
}

// The code in fixed, equal-width cells inside the 146px slot: each dot sits
// exactly where its character shows, one dot per character, and the buttons
// after the slot never move.
void FillCodeCells(MUXC::StackPanel const& cells, std::string const& code,
                   bool show) {
  cells.Children().Clear();
  std::vector<std::string> chars;
  for (size_t i = 0; i < code.size();) {
    unsigned char c = static_cast<unsigned char>(code[i]);
    size_t len = c < 0x80 ? 1 : c < 0xE0 ? 2 : c < 0xF0 ? 3 : 4;
    chars.push_back(code.substr(i, len));
    i += len;
  }
  size_t n = chars.empty() ? 6 : chars.size();
  double cell = std::min(20.0, 146.0 / static_cast<double>(n));
  double size = std::min(24.0, cell * 1.15);
  double dot = std::round(size * 0.34);
  for (size_t i = 0; i < n; ++i) {
    MUXC::Grid slot;
    slot.Width(cell);
    slot.Height(30.0);
    if (show && i < chars.size()) {
      auto tb = MakeText(chars[i], size, kWeightBold, Classic().textPrimary);
      tb.HorizontalAlignment(MUX::HorizontalAlignment::Center);
      tb.VerticalAlignment(MUX::VerticalAlignment::Center);
      tb.TextWrapping(MUX::TextWrapping::NoWrap);
      slot.Children().Append(tb);
    } else {
      MUXS::Ellipse e;
      e.Width(dot);
      e.Height(dot);
      e.Fill(Brush(Classic().textPrimary));
      e.HorizontalAlignment(MUX::HorizontalAlignment::Center);
      e.VerticalAlignment(MUX::VerticalAlignment::Center);
      slot.Children().Append(e);
    }
    cells.Children().Append(slot);
  }
}

MUXC::Border MakePlatformTile(std::string_view symbol,
                              double box_size,
                              double radius,
                              double glyph_size,
                              WUI::Color bg = kColorAccent,
                              WUI::Color fg = kColorWhite) {
  MUXC::Border tile;
  tile.Width(box_size);
  tile.Height(box_size);
  tile.CornerRadius(UniformRadius(radius));
  tile.Background(Brush(bg));
  tile.VerticalAlignment(MUX::VerticalAlignment::Center);
  tile.Child(MakeIcon(symbol, glyph_size, fg, "desktopcomputer"));
  return tile;
}

MUXC::Button MakeGreyButton(std::string_view label,
                            double height,
                            double min_width,
                            double font_size = 13.0,
                            double pad_x = 14.0,
                            bool soft_border = false) {
  MUXC::Button btn;
  btn.Height(height);
  if (min_width > 0.0) {
    btn.MinWidth(min_width);
  }
  btn.Padding(MUX::Thickness{pad_x, 0, pad_x, 0});
  btn.CornerRadius(UniformRadius(4.0));
  btn.VerticalAlignment(MUX::VerticalAlignment::Center);
  btn.FontFamily(UiFont());
  btn.FontSize(font_size);
  btn.FontWeight(soft_border ? kWeightMedium : kWeightNormal);
  if (soft_border) {
    StyleBorderedButton(btn, Classic().pillGrey, Classic().greyBtnHover, Classic().pressed,
                        Classic().offlineChipBg, Classic().textPrimary,
                        Classic().textPrimary, Classic().textPrimary,
                        Classic().actionDisabled, Classic().softBorder,
                        Classic().softBorder, Classic().softBorder, 1.0);
  } else {
    StyleFlatButton(btn, Classic().greyBtn, Classic().greyBtnHover, Classic().pressed,
                    Classic().textPrimary, Classic().textPrimary, Classic().textPrimary);
  }
  btn.Content(winrt::box_value(winrt::hstring(Utf8ToWide(label))));
  return btn;
}

MUXC::Button MakeFilledBlueButton(std::string_view label,
                                  double height,
                                  double min_width,
                                  double font_size = 14.0,
                                  WUIT::FontWeight weight = kWeightNormal,
                                  double pad_x = 16.0,
                                  double radius = 4.0) {
  MUXC::Button btn;
  btn.Height(height);
  if (min_width > 0.0) {
    btn.MinWidth(min_width);
  }
  btn.Padding(MUX::Thickness{pad_x, 0, pad_x, 0});
  btn.CornerRadius(UniformRadius(radius));
  btn.VerticalAlignment(MUX::VerticalAlignment::Center);
  btn.FontFamily(UiFont());
  btn.FontSize(font_size);
  btn.FontWeight(weight);
  StyleBorderedButton(btn, kColorAccent, kColorAccentHover, kColorAccentPressed,
                      Classic().pillGrey, kColorWhite, kColorWhite, kColorWhite,
                      Classic().textMuted, kColorTransparent, kColorTransparent,
                      kColorTransparent, 0.0);
  btn.Content(winrt::box_value(winrt::hstring(Utf8ToWide(label))));
  return btn;
}

MUXC::Button MakeOutlineButton(std::string_view label,
                               double height,
                               double min_width,
                               bool enabled) {
  MUXC::Button btn;
  btn.Height(height);
  if (min_width > 0.0) {
    btn.MinWidth(min_width);
  }
  double pad_x = height < 28.0 ? 8.0 : 12.0;
  btn.Padding(MUX::Thickness{pad_x, 0, pad_x, 0});
  btn.CornerRadius(UniformRadius(4.0));
  btn.VerticalAlignment(MUX::VerticalAlignment::Center);
  btn.FontFamily(UiFont());
  btn.FontSize(13.0);
  btn.FontWeight(kWeightNormal);
  btn.IsEnabled(enabled);
  StyleBorderedButton(btn, Classic().surface, Classic().outlineHoverBg, Classic().sessionsBar,
                      Classic().surface, Classic().textPrimary, Classic().textPrimary,
                      Classic().textPrimary, Classic().textMuted, Classic().outlineBorder,
                      Classic().sessionsBorder, Classic().sessionsBorder, 1.0);
  btn.Content(winrt::box_value(winrt::hstring(Utf8ToWide(label))));
  return btn;
}

MUXC::Border MakeDivider(double margin_v = 0.0,
                         double margin_l = 0.0,
                         WUI::Color color = Classic().cardBorder) {
  MUXC::Border line;
  line.Height(1.0);
  line.Background(Brush(color));
  line.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
  line.Margin(MUX::Thickness{margin_l, margin_v, 0, margin_v});
  return line;
}

void DetachAssistPartnerBox() {
  if (!g_pages.assist_partner_box) {
    return;
  }
  try {
    if (auto parent = g_pages.assist_partner_box.Parent().try_as<MUXC::Panel>()) {
      uint32_t idx = 0;
      if (parent.Children().IndexOf(g_pages.assist_partner_box, idx)) {
        parent.Children().RemoveAt(idx);
      }
    }
  } catch (...) {
  }
}

void ResetAssistPartnerBox() {
  g_pages.assist_text_revoker.revoke();
  g_pages.assist_key_revoker.revoke();
  DetachAssistPartnerBox();
  g_pages.assist_partner_box = nullptr;
  g_pages.assist_connect_btn = nullptr;
}

std::string TrimSpaces(std::string_view s) {
  size_t b = 0;
  while (b < s.size() && (s[b] == ' ' || s[b] == '\t' || s[b] == '\r' || s[b] == '\n')) {
    ++b;
  }
  size_t e = s.size();
  while (e > b && (s[e - 1] == ' ' || s[e - 1] == '\t' || s[e - 1] == '\r' || s[e - 1] == '\n')) {
    --e;
  }
  return std::string(s.substr(b, e - b));
}

std::string StripSpaces(std::string_view s) {
  std::string out;
  out.reserve(s.size());
  for (char c : s) {
    if (c != ' ' && c != '\t' && c != '\r' && c != '\n') {
      out.push_back(c);
    }
  }
  return out;
}

// Forward declaration for local toggle rebuilds.
void RebuildCurrentPage(bool reset_scroll);

// ---------------------------------------------------------------------------
// Page 1: AllDevices (全部设备)
// ---------------------------------------------------------------------------

MUXC::Grid BuildWakeWaitingIndicator(std::string_view status);

MUXC::Border GalleryCard(const MUX::UIElement& content) {
  const auto& colors = GalleryColors();
  MUXC::Border card;
  card.Padding(MUX::Thickness{9, 9, 9, 9});
  card.CornerRadius(UniformRadius(16));
  card.BorderThickness(MUX::Thickness{1, 1, 1, 1});
  card.BorderBrush(Brush(colors.card_border));
  card.Background(Brush(colors.card));
  card.VerticalAlignment(MUX::VerticalAlignment::Top);
  card.Child(content);
  return card;
}

MUXC::Button MakeGalleryPrimaryButton(std::string_view label, double height) {
  const auto& colors = GalleryColors();
  auto button = MakeGalleryButton(label, height, colors.accent, height / 2);
  button.FontWeight(kWeightSemiBold);
  StyleFlatButton(button, colors.accent,
                  IsDeviceGalleryDark() ? GalleryRgb(0x278e67) : kGalleryGreen,
                  IsDeviceGalleryDark() ? GalleryRgb(0x217656) : GalleryRgb(0x0a5139),
                  kColorWhite, kColorWhite, kColorWhite);
  auto resources = button.Resources();
  resources.Insert(winrt::box_value(L"ButtonBackgroundDisabled"), Brush(colors.surface));
  resources.Insert(winrt::box_value(L"ButtonForegroundDisabled"),
                   Brush(IsDeviceGalleryDark() ? colors.weak : colors.muted));
  return button;
}

#include "md_gallery_sessions.h"

MUXC::Grid GalleryFooter() {
  MUXC::Grid footer;
  footer.Height(38);
  footer.Padding(MUX::Thickness{6, 2, 6, 4});
  footer.ColumnSpacing(10);
  for (auto unit : {MUX::GridUnitType::Auto, MUX::GridUnitType::Star,
                    MUX::GridUnitType::Auto}) {
    MUXC::ColumnDefinition col;
    col.Width({1, unit});
    footer.ColumnDefinitions().Append(col);
  }
  return footer;
}

void SendGalleryDeviceMenuAction(int64_t revision, std::string_view id,
                                 std::string_view action) {
  const auto value = "{\"revision\":" + std::to_string(revision) +
                     ",\"peer\":\"" + MdJsonEscape(id) +
                     "\",\"action\":\"" + MdJsonEscape(action) + "\"}";
  EmitShellEventRawValue("windowsDeviceMenu", "run", value);
}

bool ShowGalleryToolMenu(const MUX::FrameworkElement& anchor, const std::string& id,
                         bool mobile, const ListPageActions& actions, bool chinese,
                         const MdJsonValue* nodes = nullptr, int64_t revision = 0) {
  if (!GalleryPageCanAct(actions.generation)) return false;
  const auto& colors = GalleryColors();
  MUXC::MenuFlyout menu;
  menu.ShouldConstrainToRootBounds(false);
  menu.Placement(MUXCP::FlyoutPlacementMode::BottomEdgeAlignedRight);
  auto presenter = MUXM::XamlReader::Load(LR"(
    <Style xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
           TargetType="MenuFlyoutPresenter">
      <Setter Property="Width" Value="202"/>
      <Setter Property="Padding" Value="6"/>
      <Setter Property="CornerRadius" Value="12"/>
      <Setter Property="BorderThickness" Value="0"/>
    </Style>)").as<MUX::Style>();
  presenter.Setters().Append(MUX::Setter(MUXC::Control::BackgroundProperty(), Brush(colors.card)));
  presenter.Setters().Append(MUX::Setter(MUX::FrameworkElement::RequestedThemeProperty(),
      winrt::box_value(IsDeviceGalleryDark() ? MUX::ElementTheme::Dark : MUX::ElementTheme::Light)));
  menu.MenuFlyoutPresenterStyle(presenter);
  std::wstring item_xaml = LR"(
    <ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
                     xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
                     TargetType="MenuFlyoutItem">
      <Grid x:Name="Root" Background="Transparent" Padding="{TemplateBinding Padding}"
            CornerRadius="{TemplateBinding CornerRadius}">
        <VisualStateManager.VisualStateGroups>
          <VisualStateGroup x:Name="CommonStates">
            <VisualState x:Name="Normal"/>
            <VisualState x:Name="PointerOver">
              <VisualState.Setters>
                <Setter Target="Root.Background" Value="#FFF3F4F1"/>
              </VisualState.Setters>
            </VisualState>
            <VisualState x:Name="Pressed">
              <VisualState.Setters>
                <Setter Target="Root.Background" Value="#FFE6E8E3"/>
              </VisualState.Setters>
            </VisualState>
          </VisualStateGroup>
        </VisualStateManager.VisualStateGroups>
        <TextBlock Text="{TemplateBinding Text}" FontFamily="{TemplateBinding FontFamily}"
                   FontSize="{TemplateBinding FontSize}" Foreground="{TemplateBinding Foreground}"
                   VerticalAlignment="Center"/>
      </Grid>
    </ControlTemplate>)";
  if (IsDeviceGalleryDark()) {
    item_xaml.replace(item_xaml.find(L"#FFF3F4F1"), 9, L"#FF2A302D");
    item_xaml.replace(item_xaml.find(L"#FFE6E8E3"), 9, L"#FF343B37");
  }
  const auto item_template = MUXM::XamlReader::Load(item_xaml).as<MUXC::ControlTemplate>();

  // The existing device-detail moreMenu uses the indices of Dart's MdTool.
  const std::pair<const char*, const char*> labels[] = {
      {"文件传输", "File transfer"}, {"观看模式", "View only"},
      {"远程终端", "Remote terminal"}, {"端口映射", "Port forwarding"}};
  constexpr const char* ids[] = {"fileTransfer", "viewOnly", "terminal", "portForward"};
  const int64_t count = !nodes && mobile ? 3 : 4;
  for (int64_t tool = 0; tool < count; ++tool) {
    const MdJsonValue* node = nullptr;
    if (nodes) {
      const auto found = std::find_if(nodes->array_val.begin(), nodes->array_val.end(),
          [&](const auto& value) { return value.GetString("id") == ids[tool]; });
      if (found == nodes->array_val.end()) continue;
      node = &*found;
    }
    const bool enabled = !node || node->GetBool("enabled", true);
    MUXC::MenuFlyoutItem item;
    item.Text(Utf8ToWide(chinese ? labels[tool].first : labels[tool].second));
    item.FontFamily(UiFont());
    item.FontSize(14);
    item.Foreground(Brush(enabled ? colors.ink : colors.weak));
    item.Template(item_template);
    item.IsEnabled(enabled);
    if (node) SetTooltipIfNonEmpty(item, node->GetString("subtitle"));
    item.Width(190);
    item.Height(36);
    item.Margin(MUX::Thickness{0, 0, 0, 0});
    item.Padding(MUX::Thickness{12, 0, 12, 0});
    item.CornerRadius(UniformRadius(8));
    item.Click([actions, id, tool, revision, action = ids[tool]](auto const&, auto const&) {
      if (!GalleryPageCanAct(actions.generation)) return;
      if (revision) {
        SendGalleryDeviceMenuAction(revision, id, action);
        return;
      }
      g_pages.gallery_request = GalleryRequest{GalleryRequest::Kind::Tool, id, tool};
      actions.Send("open", id);
    });
    menu.Items().Append(item);
  }
  if (!menu.Items().Size()) return false;
  menu.ShowAt(anchor);
  return true;
}

void ShowGalleryDeviceMenu(const MUX::FrameworkElement& anchor, const std::string& id,
                           const MdJsonValue& nodes, int64_t revision,
                           const ListPageActions& actions) {
  if (!GalleryPageCanAct(actions.generation)) return;

  try {
    const auto& colors = GalleryColors();
    MUXC::MenuFlyout menu;
    menu.Placement(MUXCP::FlyoutPlacementMode::RightEdgeAlignedTop);
    menu.ShouldConstrainToRootBounds(false);
    auto presenter = MUXM::XamlReader::Load(LR"(
      <Style xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
             TargetType="MenuFlyoutPresenter">
        <Setter Property="Width" Value="240"/>
        <Setter Property="Padding" Value="6"/>
        <Setter Property="UseLayoutRounding" Value="False"/>
        <Setter Property="CornerRadius" Value="12"/>
        <Setter Property="BorderThickness" Value="0"/>
      </Style>)").as<MUX::Style>();
    presenter.Setters().Append(MUX::Setter(MUXC::Control::BackgroundProperty(), Brush(colors.card)));
    std::wstring item_xaml = LR"(
      <ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
                       xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
                       TargetType="MenuFlyoutItem">
        <Grid x:Name="Root" Background="Transparent" Padding="{TemplateBinding Padding}"
              CornerRadius="{TemplateBinding CornerRadius}">
          <VisualStateManager.VisualStateGroups>
            <VisualStateGroup x:Name="CommonStates">
              <VisualState x:Name="Normal"/>
              <VisualState x:Name="PointerOver">
                <VisualState.Setters>
                  <Setter Target="Root.Background" Value="#FFDDF0E7"/>
                </VisualState.Setters>
              </VisualState>
              <VisualState x:Name="Pressed">
                <VisualState.Setters>
                  <Setter Target="Root.Background" Value="#FFCDE8DB"/>
                </VisualState.Setters>
              </VisualState>
              <VisualState x:Name="Disabled"/>
            </VisualStateGroup>
          </VisualStateManager.VisualStateGroups>
          <TextBlock Text="{TemplateBinding Text}" FontFamily="{TemplateBinding FontFamily}"
                     FontSize="{TemplateBinding FontSize}" FontWeight="{TemplateBinding FontWeight}"
                     Foreground="{TemplateBinding Foreground}" TextTrimming="CharacterEllipsis"
                     VerticalAlignment="Center"/>
        </Grid>
      </ControlTemplate>)";
    if (IsDeviceGalleryDark()) {
      item_xaml.replace(item_xaml.find(L"#FFDDF0E7"), 9, L"#FF173A2C");
      item_xaml.replace(item_xaml.find(L"#FFCDE8DB"), 9, L"#FF2A302D");
    }
    const auto item_template = MUXM::XamlReader::Load(item_xaml).as<MUXC::ControlTemplate>();
    std::wstring separator_xaml = LR"(
      <ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
                       TargetType="MenuFlyoutSeparator">
        <Border Background="#FFE2E5E0"/>
      </ControlTemplate>)";
    if (IsDeviceGalleryDark()) {
      separator_xaml.replace(separator_xaml.find(L"#FFE2E5E0"), 9, L"#FF262C29");
    }
    const auto separator_template = MUXM::XamlReader::Load(separator_xaml).as<MUXC::ControlTemplate>();

    for (const auto& node : nodes.array_val) {
      const auto type = node.GetString("t");
      if (type == "sep") {
        MUXC::MenuFlyoutSeparator line;
        line.Template(separator_template);
        line.UseLayoutRounding(false);
        line.MinHeight(0);
        line.Width(228);
        line.Height(1);
        line.Margin(MUX::Thickness{0, 0, 0, 1});
        menu.Items().Append(line);
        continue;
      }
      const bool heading = type == "heading";
      const auto action = node.GetString("id");
      const bool enabled = !heading && !action.empty() && node.GetBool("enabled", true);
      MUXC::MenuFlyoutItem item;
      item.Template(item_template);
      item.UseLayoutRounding(false);
      item.MinHeight(0);
      item.Width(228);
      item.Height(heading ? 23 : 28);
      item.Margin(MUX::Thickness{0, 0, 0, &node == &nodes.array_val.back() ? 0.0 : 1.0});
      item.Padding(MUX::Thickness{12, heading ? 5.0 : 0.0, 12, 0});
      item.CornerRadius(UniformRadius(6));
      item.Text(Utf8ToWide(node.GetString("label")));
      item.FontFamily(UiFont());
      item.FontSize(heading ? 11 : 13);
      item.FontWeight(heading ? kWeightSemiBold : kWeightNormal);
      item.Foreground(Brush(!enabled ? colors.weak : node.GetBool("danger") ? colors.danger : colors.ink));
      item.IsEnabled(enabled);
      SetTooltipIfNonEmpty(item, node.GetString("subtitle"));
      if (enabled) {
        item.Click([actions, id, revision, action](auto const&, auto const&) {
          if (!GalleryPageCanAct(actions.generation)) return;
          SendGalleryDeviceMenuAction(revision, id, action);
        });
      }
      menu.Items().Append(item);
    }
    menu.ShowAt(anchor);
  } catch (const winrt::hresult_error& error) {
    LogHresult("Showing the gallery device menu", error.code());
  }
}

MUX::UIElement BuildGalleryDevicePreview(bool mobile, bool online, bool desktop) {
  if (mobile) {
    MUXC::Border phone;
    phone.Width(50);
    phone.Height(88);
    phone.CornerRadius(UniformRadius(10));
    phone.BorderThickness({2, 2, 2, 2});
    phone.BorderBrush(Brush(GalleryRgb(0xb5bbb5)));
    phone.Background(Brush(GalleryRgb(0x5e86b0)));
    phone.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    phone.VerticalAlignment(MUX::VerticalAlignment::Center);
    return phone;
  }

  const bool terminal = online && desktop;
  const double width = terminal ? 250 : online ? 210 : 183;
  const double height = terminal ? 140 : online ? 126 : 110;
  MUXC::Border panel;
  panel.Width(width);
  panel.Height(height);
  panel.CornerRadius(UniformRadius(4));
  panel.Background(Brush(terminal ? GalleryRgb(0x1e1e1e) :
                         online ? kColorWhite : GalleryRgb(0x828884)));
  MUXC::Canvas drawing;
  auto rectangle = [&](double x, double y, double w, double h, WUI::Color color) {
    MUXS::Rectangle shape;
    shape.Width(w);
    shape.Height(h);
    shape.Fill(Brush(color));
    MUXC::Canvas::SetLeft(shape, x);
    MUXC::Canvas::SetTop(shape, y);
    drawing.Children().Append(shape);
  };
  if (terminal) {
    rectangle(0, 0, width, 12, GalleryRgb(0x2d2d2d));
    rectangle(10, 22, 126.5, 4, GalleryRgb(0x569cd6));
    rectangle(10, 33, 172.5, 4, GalleryRgb(0x9cdcfe));
    rectangle(10, 44, 103.5, 4, GalleryRgb(0xce9178));
    rectangle(10, 55, 149.5, 4, GalleryRgb(0xdcdcaa));
    rectangle(10, 66, 87.4, 4, GalleryRgb(0x6a9955));
  } else if (online) {
    rectangle(0, 0, width, 12, GalleryRgb(0xe8eaed));
    rectangle(10, 22, 133, 6, GalleryRgb(0xc9ced6));
    rectangle(10, 34, 171, 34, GalleryRgb(0xeef1f4));
    rectangle(10, 74, 95, 6, GalleryRgb(0xc9ced6));
  } else {
    rectangle(10, 22, 110, 6, GalleryRgb(0x737975));
    rectangle(10, 34, 146, 6, GalleryRgb(0x7b817d));
    rectangle(10, 46, 82, 6, GalleryRgb(0x737975));
  }
  panel.Child(drawing);
  MUXC::Viewbox art;
  art.Child(panel);
  art.MaxWidth(width);
  art.MaxHeight(height);
  art.StretchDirection(MUXC::StretchDirection::DownOnly);
  art.VerticalAlignment(MUX::VerticalAlignment::Top);
  art.HorizontalAlignment(terminal ? MUX::HorizontalAlignment::Left
                                   : MUX::HorizontalAlignment::Center);
  art.Margin({terminal ? 34.0 : 0.0, terminal ? 24.0 : online ? 30.0 : 40.0,
              online ? 36.0 : 0.0, 0.0});
  return art;
}

MUX::FrameworkElement BuildGalleryPeerCard(const MdJsonValue& peer, bool mobile,
                                           bool can_wake, bool waking,
                                           const ListPageActions& actions, bool chinese,
                                           const MdJsonValue* menu, int64_t menu_revision) {
  const auto id = peer.GetString("id");
  const auto name = peer.GetString("name", id);
  const auto symbol = peer.GetString("symbol", "desktopcomputer");
  const bool connect = peer.GetBool("canConnect");
  const bool waiting = !connect && waking;
  const auto& colors = GalleryColors();
  const auto* status = waiting ? (chinese ? "正在开机" : "Starting up")
      : connect ? (chinese ? "在线" : "Online") : (chinese ? "离线" : "Offline");

  MUXC::StackPanel content;
  content.Spacing(8);
  auto card = GalleryCard(content);
  const bool desktop = symbol == "pc" || symbol == "desktopcomputer";
  auto preview_color = IsDeviceGalleryDark() ? GalleryRgb(0x303632) : GalleryRgb(0x7e8480);
  if (connect) {
    preview_color = desktop ? WUI::Color{255, 0x2b, 0x5f, 0x8a}
                            : WUI::Color{255, 0x6e, 0x8f, 0x72};
  } else if (!mobile) {
    preview_color = GalleryRgb(0x4d4c50);
  }
  auto preview = MakeGalleryButton("", mobile ? 120 : 200, preview_color, 10);
  auto hover = preview_color;
  hover.R -= 12;
  hover.G -= 12;
  hover.B -= 12;
  StyleFlatButton(preview, preview_color, hover, hover, kColorWhite, kColorWhite,
                  kColorWhite);
  preview.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
  preview.HorizontalContentAlignment(MUX::HorizontalAlignment::Stretch);
  preview.VerticalContentAlignment(MUX::VerticalAlignment::Stretch);
  preview.Padding({});
  preview.Content(BuildGalleryDevicePreview(mobile, connect, desktop));
  const auto open_label = connect ? (chinese ? "连接" : "Connect to ")
                                  : (chinese ? "打开" : "Open ");
  SetGalleryButtonLabel(preview, open_label + name);
  preview.Click([actions, id, connect](auto const&, auto const&) {
    if (GalleryPageCanAct(actions.generation)) {
      g_pages.gallery_request.reset();
      actions.Send(connect ? "connect" : "open", id);
    }
  });
  if (waiting) {
    MUXC::Grid preview_host;
    preview_host.Children().Append(preview);
    preview_host.Children().Append(BuildWakeWaitingIndicator(status));
    content.Children().Append(preview_host);
  } else if (!connect && can_wake && !waking) {
    auto wake = MakeGalleryButton("", 52, kColorWhite, 26);
    wake.Width(52);
    wake.Padding(MUX::Thickness{0, 0, 0, 0});
    wake.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    wake.VerticalAlignment(MUX::VerticalAlignment::Center);
    wake.Content(MakeIcon("power", 24, kGalleryGreen));
    SetGalleryButtonLabel(wake, (chinese ? "远程开机 · " : "Wake up · ") + name);
    wake.Click([actions, id](auto const&, auto const&) {
      if (GalleryPageCanAct(actions.generation)) EmitPageEventString("wakeDevice", id);
    });
    MUXC::Grid preview_host;
    preview_host.Children().Append(preview);
    preview_host.Children().Append(wake);
    content.Children().Append(preview_host);
  } else {
    content.Children().Append(preview);
  }

  auto footer = GalleryFooter();
  MUXS::Ellipse dot;
  dot.Width(8);
  dot.Height(8);
  dot.Fill(Brush(connect ? colors.accent : colors.offline));
  footer.Children().Append(dot);

  auto label = MakeText(name, 14, kWeightSemiBold, mobile && !connect ? colors.muted : colors.ink);
  label.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  auto open = MakeGalleryButton("", 32, kColorTransparent);
  open.Padding(MUX::Thickness{0, 0, 0, 0});
  open.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
  open.HorizontalContentAlignment(MUX::HorizontalAlignment::Left);
  open.Content(label);
  SetTooltipIfNonEmpty(open, (chinese ? "打开" : "Open ") + name);
  open.Click([actions, id](auto const&, auto const&) {
    if (GalleryPageCanAct(actions.generation)) {
      g_pages.gallery_request.reset();
      actions.Send("open", id);
    }
  });
  MUXC::Grid::SetColumn(open, 1);
  footer.Children().Append(open);

  MUXC::StackPanel end;
  end.Orientation(MUXC::Orientation::Horizontal);
  end.Spacing(10);
  end.Children().Append(MakeText(status, 13, kWeightNormal, colors.muted));
  const bool has_menu = menu_revision > 0 && menu && menu->IsArray() && !menu->array_val.empty();
  if (connect || has_menu) {
    auto more = MakeGalleryButton("", 32, colors.background);
    more.Width(32);
    more.Padding(MUX::Thickness{0, 0, 0, 0});
    more.Content(MakeGalleryIcon(16,
        L"M2.133 8a1.2 1.2 0 1 0 2.4 0a1.2 1.2 0 1 0 -2.4 0z"
        L"M6.8 8a1.2 1.2 0 1 0 2.4 0a1.2 1.2 0 1 0 -2.4 0z"
        L"M11.467 8a1.2 1.2 0 1 0 2.4 0a1.2 1.2 0 1 0 -2.4 0z",
        colors.muted));
    SetGalleryButtonLabel(more, chinese ? "更多工具" : "More tools");
    if (has_menu) {
      const auto nodes = std::make_shared<const MdJsonValue>(*menu);
      more.Click([actions, id, nodes, menu_revision, mobile, chinese,
                  anchor = winrt::make_weak(content)](auto const& sender, auto const&) {
        const auto button = sender.template as<MUXC::Button>();
        try {
          if (auto target = anchor.get()) {
            if (ShowGalleryToolMenu(target, id, mobile, actions, chinese,
                                    nodes.get(), menu_revision)) return;
          }
        } catch (const winrt::hresult_error& error) {
          LogHresult("Showing device tools", error.code());
        }
        ShowGalleryDeviceMenu(button, id, *nodes, menu_revision, actions);
      });
      card.ContextRequested([actions, id, nodes, menu_revision, anchor = winrt::make_weak(more)](
                                auto const&, const MUXI::ContextRequestedEventArgs& args) {
        if (auto button = anchor.get()) {
          args.Handled(true);
          ShowGalleryDeviceMenu(button, id, *nodes, menu_revision, actions);
        }
      });
    } else {
      more.Click([actions, id, mobile, chinese, anchor = winrt::make_weak(content)]
                     (auto const&, auto const&) {
        try {
          if (auto target = anchor.get()) {
            ShowGalleryToolMenu(target, id, mobile, actions, chinese);
          }
        } catch (const winrt::hresult_error& error) {
          LogHresult("Showing device tools", error.code());
        }
      });
    }
    end.Children().Append(more);
  }
  MUXC::Grid::SetColumn(end, 2);
  footer.Children().Append(end);
  content.Children().Append(footer);
  return card;
}

std::string GalleryDeviceId(std::string_view id) {
  if (id.find_first_not_of("0123456789") != std::string_view::npos) {
    return std::string(id);
  }
  std::string grouped;
  for (size_t index = 0; index < id.size(); ++index) {
    if (index && (id.size() - index) % 3 == 0) grouped += ' ';
    grouped += id[index];
  }
  return grouped;
}

MUX::FrameworkElement BuildGalleryLocalCard(const MdJsonValue& peer,
                                            const MdJsonValue& local,
                                            const ListPageActions& actions, bool chinese) {
  const auto& colors = GalleryColors();
  const auto peer_id = peer.GetString("id");
  const auto id_without_spaces = StripSpaces(peer_id);
  const bool local_matches = !id_without_spaces.empty() &&
                             StripSpaces(local.GetString("id")) == id_without_spaces;
  const bool has_code = local_matches && local.GetBool("hasTemporaryCode");
  const bool copy_id =
      local_matches && local.GetString("verificationMethod") == "use-permanent-password";
  MUXC::StackPanel content;
  content.Spacing(8);
  MUXC::Border panel;
  panel.Height(120);
  panel.CornerRadius(UniformRadius(10));
  panel.Background(Brush(colors.mint));
  panel.Padding(MUX::Thickness{18, 16, 18, 16});

  MUXC::Grid labels;
  auto subtitle = MakeText(chinese ? "本机，别人可以用这些连你"
                                   : "Others can use these details to connect",
                           13, kWeightBold, colors.green);
  subtitle.VerticalAlignment(MUX::VerticalAlignment::Top);
  subtitle.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  labels.Children().Append(subtitle);
  MUXC::StackPanel device_id;
  device_id.VerticalAlignment(MUX::VerticalAlignment::Bottom);
  device_id.Children().Append(MakeText(chinese ? "设备 ID" : "Device ID",
                                       12, kWeightNormal, GalleryRgb(0x3e5a4d)));
  auto id = MakeText(GalleryDeviceId(peer_id), 20, kWeightBold, colors.ink);
  id.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  device_id.Children().Append(id);
  labels.Children().Append(device_id);
  if (has_code) {
    MUXC::ColumnDefinition id_column;
    id_column.Width({1.0, MUX::GridUnitType::Star});
    id_column.MaxWidth(124);
    labels.ColumnDefinitions().Append(id_column);
    labels.ColumnDefinitions().Append(MUXC::ColumnDefinition());
    labels.ColumnSpacing(16);
    MUXC::Grid::SetColumnSpan(subtitle, 2);
    MUXC::StackPanel code;
    code.VerticalAlignment(MUX::VerticalAlignment::Bottom);
    auto code_label = MakeText(chinese ? "验证码" : "Verification code",
                               12, kWeightNormal, GalleryRgb(0x3e5a4d));
    code_label.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
    code.Children().Append(code_label);
    auto mask = MakeText("••••••", 20, kWeightBold, colors.ink);
    mask.CharacterSpacing(200);
    MUX::Automation::AutomationProperties::SetName(
        mask, Utf8ToWide(chinese ? "验证码已隐藏" : "Verification code hidden"));
    code.Children().Append(mask);
    MUXC::Grid::SetColumn(code, 1);
    labels.Children().Append(code);
  }
  panel.Child(labels);
  content.Children().Append(panel);

  auto footer = GalleryFooter();
  auto name = MakeGalleryButton(peer.GetString("name"), 32, kColorTransparent);
  name.Padding(MUX::Thickness{0, 0, 0, 0});
  name.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
  name.HorizontalContentAlignment(MUX::HorizontalAlignment::Left);
  SetTooltipIfNonEmpty(name, peer.GetString("tooltip"));
  name.Click([actions, peer_id](auto const&, auto const&) {
    if (GalleryPageCanAct(actions.generation)) actions.Send("info", peer_id);
  });
  MUXC::Grid::SetColumnSpan(name, 2);
  footer.Children().Append(name);
  const auto* copy_label = copy_id ? (chinese ? "复制 ID" : "Copy ID")
                                   : (chinese ? "复制并分享" : "Copy and share");
  auto share = MakeGalleryButton(copy_label, 30, colors.background);
  share.IsEnabled(copy_id || has_code);
  share.Click([actions](auto const&, auto const&) {
    if (GalleryPageCanAct(actions.generation)) BeginDeviceGalleryAssist();
  });
  MUXC::Grid::SetColumn(share, 2);
  footer.Children().Append(share);
  content.Children().Append(footer);
  return GalleryCard(content);
}

MUX::FrameworkElement BuildGalleryAddCard(const MdJsonValue& tip,
                                          const ListPageActions& actions, bool chinese) {
  const auto& colors = GalleryColors();
  auto text = MakeText(chinese ? "在另一台电脑上登录同一账号"
                               : "Sign in to the same account on another device",
                       14, kWeightNormal, colors.muted);
  text.TextWrapping(MUX::TextWrapping::Wrap);
  text.TextAlignment(MUX::TextAlignment::Center);
  MUXC::StackPanel content;
  content.Spacing(8);
  content.Children().Append(MakeGalleryIcon(
      22, L"M11 4.58333V17.4167M4.58333 11H17.4167", colors.muted, 1.83333));
  content.Children().Append(text);

  auto button = MakeGalleryButton("", 172, kColorTransparent, 16);
  button.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
  button.VerticalAlignment(MUX::VerticalAlignment::Top);
  button.HorizontalContentAlignment(MUX::HorizontalAlignment::Stretch);
  button.Content(content);
  SetGalleryButtonLabel(button, tip.GetString("title"));
  button.Click([actions, body = tip.GetString("body")](auto const& sender, auto const&) {
    if (!GalleryPageCanAct(actions.generation)) return;
    auto explanation = MakeText(body, 14, kWeightNormal, GalleryColors().ink);
    explanation.TextWrapping(MUX::TextWrapping::Wrap);
    explanation.MaxWidth(300);
    MUXC::Flyout flyout;
    flyout.Content(explanation);
    flyout.ShowAt(sender.template as<MUXC::Button>());
  });
  MUXC::MenuFlyout menu;
  MUXC::MenuFlyoutItem dismiss;
  dismiss.Text(Utf8ToWide(tip.GetString("close")));
  dismiss.Click([actions](auto const&, auto const&) {
    if (GalleryPageCanAct(actions.generation)) actions.Send("tip");
  });
  menu.Items().Append(dismiss);
  button.ContextFlyout(menu);

  MUXS::Rectangle outline;
  outline.RadiusX(16);
  outline.RadiusY(16);
  outline.Stroke(Brush(colors.outline));
  outline.StrokeThickness(1.5);
  MUXMedia::DoubleCollection dashes;
  dashes.Append(2);
  dashes.Append(2);
  outline.StrokeDashArray(dashes);
  outline.IsHitTestVisible(false);
  MUXC::Grid card;
  card.Height(172);
  card.VerticalAlignment(MUX::VerticalAlignment::Top);
  card.Children().Append(button);
  card.Children().Append(outline);
  return card;
}

MUX::UIElement BuildAllDevicesGallery(const MdJsonValue& page) {
  const ListPageActions actions{NativeCoreSurface::AllDevices,
      HasNativeCore() ? page.GetInt("nativeCoreRevision") : 0};
  const bool chinese = IsDeviceGalleryChinese();
  const auto& colors = GalleryColors();
  MUXC::StackPanel body;
  body.Padding(MUX::Thickness{40, 12, 40, 11});
  body.Spacing(18);

  MUXC::StackPanel heading;
  heading.Orientation(MUXC::Orientation::Horizontal);
  heading.Height(29);
  heading.Spacing(12);
  heading.Children().Append(MakeText(chinese ? "我的设备" : "My devices", 24,
                                     kWeightBold, colors.ink));
  auto hint = MakeText(chinese ? "点画面直接进入，右下角是更多工具"
                                : "Select a device to enter its desktop or open more tools",
                       14, kWeightNormal, colors.muted);
  hint.Margin(MUX::Thickness{0, 0, 0, 1});
  hint.VerticalAlignment(MUX::VerticalAlignment::Bottom);
  heading.Children().Append(hint);
  body.Children().Append(heading);
  g_pages.gallery_sessions = MUXC::Border();
  g_pages.gallery_outgoing = GetGalleryOutgoingSessions();
  PaintGallerySessions();
  body.Children().Append(g_pages.gallery_sessions);

  struct Card {
    MdJsonValue data;
    bool mobile;
    bool can_wake = false;
    bool waking = false;
  };
  std::vector<Card> cards;
  std::optional<MdJsonValue> local;
  size_t computers = 0;
  const auto* wakes = page.Find("deviceGridWakes");
  const auto* local_state = page.Find("deviceGridLocal");
  const auto* device_menu = page.Find("deviceGridMenu");
  const auto* menus = device_menu ? device_menu->Find("peers") : nullptr;
  const auto menu_revision = device_menu ? device_menu->GetInt("revision") : 0;
  if (const auto* groups = page.Find("groups"); groups && groups->IsArray()) {
    MUXC::MenuFlyout groups_menu;
    for (const auto& group : groups->array_val) {
      const auto group_id = group.GetString("id");
      const bool open = group.GetBool("open", true);
      const auto label = group.GetString("label");
      MUXC::ToggleMenuFlyoutItem toggle;
      toggle.Text(Utf8ToWide(label));
      toggle.IsChecked(open);
      toggle.Click([actions, group_id](auto const&, auto const&) {
        if (GalleryPageCanAct(actions.generation)) actions.Send("group", group_id);
      });
      groups_menu.Items().Append(toggle);
      if (!open) {
        auto expand = MakeGalleryButton(label, 32, colors.surface);
        expand.Click([actions, group_id](auto const&, auto const&) {
          if (GalleryPageCanAct(actions.generation)) actions.Send("group", group_id);
        });
        body.Children().Append(expand);
        continue;
      }
      const bool mobile = group_id == "mobile";
      if (const auto* rows = group.Find("rows"); rows && rows->IsArray()) {
        for (const auto& row : rows->array_val) {
          const auto id = row.GetString("id");
          if (id.empty()) continue;
          if (row.GetBool("self")) {
            local = row;
          } else {
            const auto* wake = wakes ? wakes->Find(id) : nullptr;
            cards.push_back({row, mobile, wake && wake->GetBool("canWake"),
                             wake && wake->GetBool("waking")});
            if (!mobile) ++computers;
          }
        }
      }
    }
    if (groups_menu.Items().Size()) heading.ContextFlyout(groups_menu);
  }
  if (local) {
    cards.insert(cards.begin() + std::min<size_t>(computers, 3),
                 {std::move(*local), false});
  }
  if (const auto* tip = page.Find("tip"); tip && tip->IsObject()) {
    cards.push_back({*tip, false});
  }
  if (cards.empty()) {
    if (const auto* empty = page.Find("empty")) {
      body.Children().Append(MakeText(empty->GetString("title"), 16,
                                      kWeightSemiBold, colors.ink));
      auto empty_hint = MakeText(empty->GetString("hint"), 14, kWeightNormal,
                           colors.muted);
      empty_hint.TextWrapping(MUX::TextWrapping::Wrap);
      body.Children().Append(empty_hint);
    }
    return body;
  }

  const auto count = cards.size();
  auto columns = std::make_shared<size_t>(3);
  auto rows = MakeVirtualRows(
      [cards = std::move(cards), columns, actions, chinese, menu_revision,
       menus = menus ? *menus : MdJsonValue{},
       local_state = local_state ? *local_state : MdJsonValue{}](size_t row_index) {
        MUXC::Grid row;
        row.ColumnSpacing(20);
        row.Padding(MUX::Thickness{0, 0, 0,
            (row_index + 1) * *columns < cards.size() ? 20.0 : 0.0});
        for (size_t col = 0; col < *columns; ++col) {
          MUXC::ColumnDefinition definition;
          definition.Width({1, MUX::GridUnitType::Star});
          row.ColumnDefinitions().Append(definition);
          const size_t index = row_index * *columns + col;
          if (index >= cards.size()) continue;
          const auto& card = cards[index];
          MUX::FrameworkElement view{nullptr};
          if (card.data.GetBool("self")) {
            view = BuildGalleryLocalCard(card.data, local_state, actions, chinese);
          } else if (card.data.Find("id")) {
            view = BuildGalleryPeerCard(card.data, card.mobile, card.can_wake,
                                       card.waking, actions, chinese,
                                       menus.Find(card.data.GetString("id")), menu_revision);
          } else {
            view = BuildGalleryAddCard(card.data, actions, chinese);
          }
          MUXC::Grid::SetColumn(view, static_cast<int>(col));
          row.Children().Append(view);
        }
        return row;
      });
  SetVirtualRowCount(rows, (count + *columns - 1) / *columns);
  rows.SizeChanged([columns, count](auto const& sender, auto const& args) {
    const double width = args.NewSize().Width;
    const size_t next = width < 540 ? 1 : width < 820 ? 2 : 3;
    if (width <= 0 || next == *columns) return;
    *columns = next;
    SetVirtualRowCount(sender.template as<MUXC::ItemsRepeater>(),
                       (count + next - 1) / next);
  });
  body.Children().Append(rows);
  return body;
}

MUX::UIElement BuildAllDevicesPage(const MdJsonValue& page) {
  const ListPageActions actions{
      NativeCoreSurface::AllDevices,
      HasNativeCore() ? page.GetInt("nativeCoreRevision") : 0};
  MUXC::StackPanel outer;
  outer.Padding(MUX::Thickness{40, 24, 40, 28});
  outer.MaxWidth(1080.0 + 80.0);
  outer.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);

  if (const MdJsonValue* tip = page.Find("tip"); tip && tip->IsObject()) {
    MUXC::Border card;
    card.Background(Brush(Classic().cardBg));
    card.BorderBrush(Brush(Classic().cardBorder));
    card.BorderThickness(MUX::Thickness{1, 1, 1, 1});
    card.CornerRadius(UniformRadius(6.0));
    card.Padding(MUX::Thickness{16, 14, 12, 14});
    card.Margin(MUX::Thickness{0, 0, 0, 20});

    MUXC::Grid row;
    MUXC::ColumnDefinition c0;
    c0.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
    MUXC::ColumnDefinition c1;
    c1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
    MUXC::ColumnDefinition c2;
    c2.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
    row.ColumnDefinitions().Append(c0);
    row.ColumnDefinitions().Append(c1);
    row.ColumnDefinitions().Append(c2);

    auto info_icon = MakeIcon("info.circle.fill", 16.0, kColorAccent);
    info_icon.VerticalAlignment(MUX::VerticalAlignment::Top);
    info_icon.Margin(MUX::Thickness{0, 2, 10, 0});
    MUXC::Grid::SetColumn(info_icon, 0);

    MUXC::StackPanel text_col;
    text_col.Spacing(5.0);
    auto title = MakeText(tip->GetString("title"), 14.0, kWeightSemiBold,
                          Classic().textPrimary);
    auto body = MakeText(tip->GetString("body"), 12.5, kWeightNormal,
                         Classic().textSecondary);
    body.TextWrapping(MUX::TextWrapping::Wrap);
    text_col.Children().Append(title);
    text_col.Children().Append(body);
    MUXC::Grid::SetColumn(text_col, 1);

    MUXC::Button close_btn;
    close_btn.Width(30.0);
    close_btn.Height(24.0);
    close_btn.Padding(MUX::Thickness{0, 0, 0, 0});
    close_btn.CornerRadius(UniformRadius(6.0));
    close_btn.VerticalAlignment(MUX::VerticalAlignment::Top);
    close_btn.Margin(MUX::Thickness{8, 0, 0, 0});
    StyleFlatButton(close_btn, kColorTransparent, Classic().hover, Classic().pressed,
                    Classic().textMuted, Classic().textPrimary, Classic().textPrimary);
    SetTooltipIfNonEmpty(close_btn, tip->GetString("close"));
    close_btn.Content(MakeIcon("xmark", 11.0, Classic().textMuted));
    close_btn.Click([actions](winrt::Windows::Foundation::IInspectable const&,
                              MUX::RoutedEventArgs const&) { actions.Send("tip"); });
    MUXC::Grid::SetColumn(close_btn, 2);

    row.Children().Append(info_icon);
    row.Children().Append(text_col);
    row.Children().Append(close_btn);
    card.Child(row);
    outer.Children().Append(card);
  }

  const MdJsonValue* groups = page.Find("groups");
  bool has_groups = groups && groups->IsArray() && !groups->array_val.empty();
  if (!has_groups) {
    if (const MdJsonValue* empty = page.Find("empty");
        empty && empty->IsObject()) {
      MUXC::StackPanel box;
      box.HorizontalAlignment(MUX::HorizontalAlignment::Center);
      box.Margin(MUX::Thickness{0, 56, 0, 0});
      box.Spacing(8.0);

      MUXC::Border circle;
      circle.Width(52.0);
      circle.Height(52.0);
      circle.CornerRadius(UniformRadius(26.0));
      circle.Background(Brush(Classic().chrome));
      circle.HorizontalAlignment(MUX::HorizontalAlignment::Center);
      circle.Child(MakeIcon(empty->GetString("symbol", "macbook.and.iphone"),
                            24.0, Classic().textMuted, "desktopcomputer"));

      auto title = MakeText(empty->GetString("title"), 16.0, kWeightSemiBold,
                            Classic().textPrimary);
      title.HorizontalAlignment(MUX::HorizontalAlignment::Center);
      title.Margin(MUX::Thickness{0, 6, 0, 0});

      auto hint = MakeText(empty->GetString("hint"), 12.5, kWeightNormal,
                           Classic().textSecondary);
      hint.MaxWidth(360.0);
      hint.TextWrapping(MUX::TextWrapping::Wrap);
      hint.TextAlignment(MUX::TextAlignment::Center);
      hint.HorizontalAlignment(MUX::HorizontalAlignment::Center);

      box.Children().Append(circle);
      box.Children().Append(title);
      box.Children().Append(hint);
      outer.Children().Append(box);
    }
    return outer;
  }

  for (const auto& group : groups->array_val) {
    if (!group.IsObject()) {
      continue;
    }
    std::string group_id = group.GetString("id");
    bool open = group.GetBool("open", true);
    int64_t count = group.GetInt("count", 0);

    MUXC::Button hdr_btn;
    hdr_btn.Height(32.0);
    hdr_btn.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
    hdr_btn.HorizontalContentAlignment(MUX::HorizontalAlignment::Left);
    hdr_btn.Padding(MUX::Thickness{4, 0, 8, 0});
    hdr_btn.CornerRadius(UniformRadius(6.0));
    StyleFlatButton(hdr_btn, kColorTransparent, Classic().hover, Classic().pressed,
                    Classic().textPrimary, Classic().textPrimary, Classic().textPrimary);

    MUXC::StackPanel hdr_row;
    hdr_row.Orientation(MUXC::Orientation::Horizontal);
    hdr_row.Spacing(6.0);
    hdr_row.VerticalAlignment(MUX::VerticalAlignment::Center);
    hdr_row.Children().Append(
        MakeIcon(open ? "chevron.down" : "chevron.right", 11.0,
                 Classic().textSecondary));
    hdr_row.Children().Append(MakeText(group.GetString("label"), 14.0,
                                       kWeightMedium, Classic().textPrimary));
    hdr_row.Children().Append(
        MakeText(std::to_string(count), 14.0, kWeightNormal, Classic().textMuted));
    hdr_btn.Content(hdr_row);
    hdr_btn.Click([group_id, actions](winrt::Windows::Foundation::IInspectable const&,
                                      MUX::RoutedEventArgs const&) {
      actions.Send("group", group_id);
    });
    outer.Children().Append(hdr_btn);

    if (open) {
      if (const MdJsonValue* rows = group.Find("rows");
          rows && rows->IsArray()) {
        std::vector<MdJsonValue> data;
        for (const auto& row : rows->array_val) {
          if (row.IsObject()) data.push_back(row);
        }
        const auto count = data.size();
        auto rows_col = MakeVirtualRows([data = std::move(data), actions](size_t index) {
          const auto& row_val = data[index];
          std::string peer_id = row_val.GetString("id");
          bool is_self = row_val.GetBool("self", false);
          bool can_connect = row_val.GetBool("canConnect", false);

          // UU: 56-high cards every 64 (8px bottom margin).
          MUXC::Border card;
          card.Height(56.0);
          card.Margin(MUX::Thickness{0, 0, 0, 8});
          card.Padding(MUX::Thickness{16, 0, 12, 0});
          card.Background(Brush(Classic().cardBg));
          card.BorderBrush(Brush(Classic().cardBorder));
          card.BorderThickness(MUX::Thickness{1, 1, 1, 1});
          card.CornerRadius(UniformRadius(6.0));

          card.PointerEntered([](winrt::Windows::Foundation::IInspectable const& sender,
                                 MUXI::PointerRoutedEventArgs const&) {
            if (auto b = sender.try_as<MUXC::Border>()) {
              b.Background(Brush(Classic().cardHover));
            }
          });
          card.PointerExited([](winrt::Windows::Foundation::IInspectable const& sender,
                                MUXI::PointerRoutedEventArgs const&) {
            if (auto b = sender.try_as<MUXC::Border>()) {
              b.Background(Brush(Classic().cardBg));
            }
          });

          if (can_connect && !is_self) {
            card.Tapped([peer_id, actions](
                            winrt::Windows::Foundation::IInspectable const&,
                            MUXI::TappedRoutedEventArgs const& e) {
              if (e.Handled()) return;
              ScheduleSingleClick(
                  [peer_id, actions]() { actions.Send("open", peer_id); });
            });
            card.DoubleTapped(
                [peer_id, actions](winrt::Windows::Foundation::IInspectable const&,
                                   MUXI::DoubleTappedRoutedEventArgs const& e) {
                  if (e.Handled()) return;
                  StopClickTimer();
                  actions.Send("connect", peer_id, /*double_click=*/true);
                });
          } else {
            card.Tapped([peer_id, is_self, actions](
                            winrt::Windows::Foundation::IInspectable const&,
                            MUXI::TappedRoutedEventArgs const& e) {
              if (e.Handled()) return;
              actions.Send(is_self ? "info" : "open", peer_id);
            });
          }

          MUXC::Grid grid;
          MUXC::ColumnDefinition gc0;
          gc0.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
          MUXC::ColumnDefinition gc1;
          gc1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
          MUXC::ColumnDefinition gc2;
          gc2.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
          MUXC::ColumnDefinition gc3;
          gc3.Width(MUX::GridLength{26.0, MUX::GridUnitType::Pixel});
          grid.ColumnDefinitions().Append(gc0);
          grid.ColumnDefinitions().Append(gc1);
          grid.ColumnDefinitions().Append(gc2);
          grid.ColumnDefinitions().Append(gc3);

          MUXC::Border tile;
          tile.Width(22.0);
          tile.Height(22.0);
          tile.CornerRadius(UniformRadius(5.0));
          tile.Background(Brush(row_val.GetBool("online", false) ?
                                kColorAccent : kColorOfflineTile));
          tile.VerticalAlignment(MUX::VerticalAlignment::Center);
          tile.Child(MakePlatformGlyph(
              row_val.GetString("symbol", "desktopcomputer"), 14.0, kColorWhite));
          MUXC::Grid::SetColumn(tile, 0);

          MUXC::Grid name_row;
          name_row.HorizontalAlignment(MUX::HorizontalAlignment::Left);
          name_row.VerticalAlignment(MUX::VerticalAlignment::Center);
          name_row.Margin(MUX::Thickness{10, 0, 10, 0});
          MUXC::ColumnDefinition nc0;
          nc0.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
          MUXC::ColumnDefinition nc1;
          nc1.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
          name_row.ColumnDefinitions().Append(nc0);
          name_row.ColumnDefinitions().Append(nc1);
          auto name_txt = MakeText(row_val.GetString("name"), 14.0,
                                   kWeightMedium, Classic().textPrimary);
          name_txt.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
          name_txt.MaxLines(1);
          MUXC::Grid::SetColumn(name_txt, 0);
          name_row.Children().Append(name_txt);

          std::string tag = row_val.GetString("tag");
          if (!tag.empty()) {
            MUXC::Border tag_box;
            tag_box.CornerRadius(UniformRadius(4.0));
            tag_box.Background(Brush(Classic().accentSoft));
            tag_box.Padding(MUX::Thickness{6, 2, 6, 2});
            tag_box.Margin(MUX::Thickness{8, 0, 0, 0});
            tag_box.VerticalAlignment(MUX::VerticalAlignment::Center);
            tag_box.Child(MakeText(tag, 11.0, kWeightMedium, kColorAccent));
            MUXC::Grid::SetColumn(tag_box, 1);
            name_row.Children().Append(tag_box);
          }
          MUXC::Grid::SetColumn(name_row, 1);

          // UU: 26x26 row info button.
          MUXC::Button info_btn;
          info_btn.Width(26.0);
          info_btn.Height(26.0);
          info_btn.Padding(MUX::Thickness{0, 0, 0, 0});
          info_btn.CornerRadius(UniformRadius(13.0));
          info_btn.VerticalAlignment(MUX::VerticalAlignment::Center);
          info_btn.Margin(MUX::Thickness{0, 0, 6, 0});
          StyleFlatButton(info_btn, kColorTransparent, Classic().selected,
                          Classic().pressed, Classic().textSecondary, Classic().textPrimary,
                          Classic().textPrimary);
          SetTooltipIfNonEmpty(info_btn, row_val.GetString("tooltip"));
          info_btn.Content(MakeIcon("info.circle", 15.0, Classic().textSecondary));
          SuppressCardTapOnButton(info_btn);
          info_btn.Click([peer_id, actions](
                             winrt::Windows::Foundation::IInspectable const&,
                             MUX::RoutedEventArgs const&) {
            StopClickTimer();
            actions.Send("info", peer_id);
          });
          MUXC::Grid::SetColumn(info_btn, 2);

          grid.Children().Append(tile);
          grid.Children().Append(name_row);
          grid.Children().Append(info_btn);

          if (!is_self) {
            auto chev = MakeIcon("chevron.right", 12.0, Classic().textMuted);
            MUXC::Grid::SetColumn(chev, 3);
            grid.Children().Append(chev);
          }

          card.Child(grid);
          return card;
        });
        rows_col.Margin(MUX::Thickness{0, 8, 0, 0});
        SetVirtualRowCount(rows_col, count);
        outer.Children().Append(rows_col);
      }
    }

    MUXC::Border spacer;
    spacer.Height(10.0);
    outer.Children().Append(spacer);
  }

  return outer;
}

// ---------------------------------------------------------------------------
// Page 2: Favorites (收藏设备)
// ---------------------------------------------------------------------------

MUX::UIElement BuildGalleryFavoriteRow(const MdJsonValue& peer, const MdJsonValue& menu,
                                       std::string_view connect_label,
                                       const ListPageActions& actions) {
  const auto id = peer.GetString("id");
  MUXC::Grid row;
  row.Height(64);
  row.Padding(MUX::Thickness{12, 0, 12, 0});
  row.ColumnSpacing(14);
  row.Background(Brush(kColorTransparent));
  for (auto unit : {MUX::GridUnitType::Auto, MUX::GridUnitType::Star,
                    MUX::GridUnitType::Auto}) {
    MUXC::ColumnDefinition column;
    column.Width({1, unit});
    row.ColumnDefinitions().Append(column);
  }

  const auto& colors = GalleryColors();
  auto symbol = peer.GetString("symbol", "desktopcomputer");
  MUXC::Border tile;
  tile.Width(64);
  tile.Height(40);
  tile.CornerRadius(UniformRadius(6));
  const bool desktop = symbol == "pc" || symbol == "desktopcomputer";
  tile.Background(Brush(GalleryRgb(desktop ? 0x4e6e8a : 0x8a6f4e)));
  row.Children().Append(tile);

  MUXC::StackPanel text;
  text.VerticalAlignment(MUX::VerticalAlignment::Center);
  auto name = MakeText(peer.GetString("name", id), 14, kWeightSemiBold, colors.ink);
  name.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  text.Children().Append(name);
  auto device_id = MakeText("ID " + GalleryDeviceId(id), 13, kWeightNormal, colors.muted);
  device_id.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  text.Children().Append(device_id);
  MUXC::Grid::SetColumn(text, 1);
  row.Children().Append(text);

  auto connect = MakeGalleryPrimaryButton(connect_label, 36);
  connect.MinWidth(64);
  SuppressCardTapOnButton(connect);
  connect.Click([actions, id](auto const&, auto const&) {
    if (!GalleryPageCanAct(actions.generation)) return;
    StopClickTimer();
    actions.Send("connect", id);
  });
  MUXC::Grid::SetColumn(connect, 2);
  row.Children().Append(connect);

  row.Tapped([actions, id](auto const&, const MUXI::TappedRoutedEventArgs& args) {
    if (args.Handled() || !GalleryPageCanAct(actions.generation)) return;
    ScheduleSingleClick([actions, id] {
      if (GalleryPageCanAct(actions.generation)) actions.Send("open", id);
    });
  });
  row.DoubleTapped([actions, id](auto const&, const MUXI::DoubleTappedRoutedEventArgs& args) {
    if (args.Handled() || !GalleryPageCanAct(actions.generation)) return;
    StopClickTimer();
    actions.Send("connect", id, /*double_click=*/true);
  });

  MUXC::MenuFlyout context;
  PopulateMenuItems(context.Items(), menu, [actions, id](int64_t choice) {
    if (!GalleryPageCanAct(actions.generation)) return;
    StopClickTimer();
    if (actions.revision) {
      SendNativeCoreFavoriteMenu(actions.revision, id, choice);
    } else if (const auto type = actions.DartEventType(); !type.empty()) {
      const auto payload = "{\"peer\":\"" + MdJsonEscape(id) +
                           "\",\"choice\":" + std::to_string(choice) + "}";
      EmitShellEventRawValue(type, "menu", payload);
    }
  });
  if (context.Items().Size()) {
    row.ContextFlyout(context);
    connect.ContextFlyout(context);
  }
  return row;
}

MUX::UIElement BuildGalleryFavoritesPage(const MdJsonValue& page) {
  const ListPageActions actions{
      NativeCoreSurface::Favorites,
      HasNativeCore() ? page.GetInt("nativeCoreRevision") : 0};
  const bool chinese = IsDeviceGalleryChinese();
  const auto& colors = GalleryColors();
  MUXC::StackPanel body;
  body.Padding(MUX::Thickness{40, 12, 40, 28});
  body.Spacing(18);

  MUXC::Grid header;
  header.Height(29);
  MUXC::ColumnDefinition heading_column;
  heading_column.Width({1, MUX::GridUnitType::Star});
  header.ColumnDefinitions().Append(heading_column);
  MUXC::ColumnDefinition action_column;
  action_column.Width({1, MUX::GridUnitType::Auto});
  header.ColumnDefinitions().Append(action_column);
  MUXC::StackPanel heading;
  heading.Orientation(MUXC::Orientation::Horizontal);
  heading.Spacing(12);
  heading.Children().Append(MakeText(chinese ? "收藏的设备" : "Favorite devices",
                                     24, kWeightBold, colors.ink));
  auto hint = MakeText(chinese ? "别人的电脑，连过一次就能收藏"
                                : "Save devices you connect to for quick access",
                       14, kWeightNormal, colors.muted);
  hint.VerticalAlignment(MUX::VerticalAlignment::Bottom);
  hint.Margin(MUX::Thickness{0, 0, 0, 1});
  heading.Children().Append(hint);
  header.Children().Append(heading);

  auto add = MakeGalleryButton("", 29, colors.surface);
  add.Width(30);
  add.Padding(MUX::Thickness{});
  add.Content(MakeGalleryIcon(16, L"M8 3V13M3 8H13", colors.ink, 1.5));
  SetGalleryButtonLabel(add, page.GetString("add"));
  add.Click([actions](auto const&, auto const&) {
    if (GalleryPageCanAct(actions.generation)) actions.Send("add");
  });
  MUXC::Grid::SetColumn(add, 1);
  header.Children().Append(add);
  body.Children().Append(header);

  const auto* rows = page.Find("rows");
  if (rows && rows->IsArray() && !rows->array_val.empty()) {
    const auto* menu = page.Find("menu");
    auto list = MakeVirtualRows(
        [peers = rows->array_val, choices = menu ? *menu : MdJsonValue{},
         connect = page.GetString("connect"), actions](size_t index) {
          MUXC::StackPanel item;
          if (index != 0) {
            MUXC::Border divider;
            divider.Height(1);
            divider.Margin(MUX::Thickness{12, 0, 12, 0});
            divider.Background(Brush(GalleryColors().rule));
            item.Children().Append(divider);
          }
          item.Children().Append(BuildGalleryFavoriteRow(peers[index], choices, connect, actions));
          return item;
        });
    SetVirtualRowCount(list, rows->array_val.size());
    body.Children().Append(GalleryCard(list));
  } else if (const auto* empty = page.Find("empty"); empty && empty->IsObject()) {
    MUXC::StackPanel message;
    message.Padding(MUX::Thickness{12, 8, 12, 8});
    message.Spacing(4);
    message.Children().Append(MakeText(empty->GetString("title"), 16,
                                        kWeightSemiBold, colors.ink));
    auto explanation = MakeText(empty->GetString("hint"), 14, kWeightNormal, colors.muted);
    explanation.TextWrapping(MUX::TextWrapping::Wrap);
    message.Children().Append(explanation);
    body.Children().Append(GalleryCard(message));
  }
  return body;
}

MUX::UIElement BuildFavoritesPage(const MdJsonValue& page) {
  const ListPageActions actions{
      NativeCoreSurface::Favorites,
      HasNativeCore() ? page.GetInt("nativeCoreRevision") : 0};
  MUXC::StackPanel outer;
  outer.Padding(MUX::Thickness{40, 15, 40, 28});
  outer.MaxWidth(1080.0 + 80.0);
  outer.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);

  // UU Windows add_favorite asset: 122x32, right-aligned.
  auto add_btn = MakeGreyButton(page.GetString("add"), 32.0, 122.0);
  add_btn.HorizontalAlignment(MUX::HorizontalAlignment::Right);
  add_btn.Margin(MUX::Thickness{0, 0, 0, 10});
  add_btn.Click([actions](winrt::Windows::Foundation::IInspectable const&,
                          MUX::RoutedEventArgs const&) { actions.Send("add"); });
  outer.Children().Append(add_btn);

  const MdJsonValue* rows = page.Find("rows");
  bool has_rows = rows && rows->IsArray() && !rows->array_val.empty();
  if (!has_rows) {
    if (const MdJsonValue* empty = page.Find("empty");
        empty && empty->IsObject()) {
      MUXC::StackPanel box;
      box.HorizontalAlignment(MUX::HorizontalAlignment::Center);
      box.Margin(MUX::Thickness{0, 80, 0, 0});
      box.Spacing(8.0);

      auto icon = MakeIcon("bookmark", 34.0, Classic().textMuted);
      auto title = MakeText(empty->GetString("title"), 14.0, kWeightMedium,
                            Classic().textPrimary);
      title.HorizontalAlignment(MUX::HorizontalAlignment::Center);
      title.Margin(MUX::Thickness{0, 4, 0, 0});
      auto hint = MakeText(empty->GetString("hint"), 12.5, kWeightNormal,
                           Classic().textMuted);
      hint.HorizontalAlignment(MUX::HorizontalAlignment::Center);
      hint.TextWrapping(MUX::TextWrapping::Wrap);
      hint.TextAlignment(MUX::TextAlignment::Center);

      box.Children().Append(icon);
      box.Children().Append(title);
      box.Children().Append(hint);
      outer.Children().Append(box);
    }
    return outer;
  }

  std::string connect_label = page.GetString("connect");
  const MdJsonValue* menu_ptr = page.Find("menu");
  MdJsonValue menu_copy =
      (menu_ptr && menu_ptr->IsArray()) ? *menu_ptr : MdJsonValue{};

  for (const auto& row_val : rows->array_val) {
    if (!row_val.IsObject()) {
      continue;
    }
    std::string peer_id = row_val.GetString("id");

    MUXC::Border card;
    card.Height(56.0);
    card.Margin(MUX::Thickness{0, 0, 0, 8});
    card.Padding(MUX::Thickness{15, 0, 14, 0});
    card.Background(Brush(Classic().favRowBg));
    card.BorderBrush(Brush(Classic().favRowBorder));
    card.BorderThickness(MUX::Thickness{1, 1, 1, 1});
    card.CornerRadius(UniformRadius(6.0));

    card.PointerEntered([](winrt::Windows::Foundation::IInspectable const& sender,
                           MUXI::PointerRoutedEventArgs const&) {
      if (auto b = sender.try_as<MUXC::Border>()) {
        b.Background(Brush(Classic().favRowHover));
      }
    });
    card.PointerExited([](winrt::Windows::Foundation::IInspectable const& sender,
                          MUXI::PointerRoutedEventArgs const&) {
      if (auto b = sender.try_as<MUXC::Border>()) {
        b.Background(Brush(Classic().favRowBg));
      }
    });
    card.Tapped([peer_id, actions](winrt::Windows::Foundation::IInspectable const&,
                                   MUXI::TappedRoutedEventArgs const& e) {
      if (e.Handled()) return;
      ScheduleSingleClick([peer_id, actions]() { actions.Send("open", peer_id); });
    });
    card.DoubleTapped([peer_id, actions](
                          winrt::Windows::Foundation::IInspectable const&,
                          MUXI::DoubleTappedRoutedEventArgs const& e) {
      if (e.Handled()) return;
      StopClickTimer();
      actions.Send("connect", peer_id, /*double_click=*/true);
    });

    MUXC::Grid grid;
    MUXC::ColumnDefinition gc0;
    gc0.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
    MUXC::ColumnDefinition gc1;
    gc1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
    MUXC::ColumnDefinition gc2;
    gc2.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
    MUXC::ColumnDefinition gc3;
    gc3.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
    grid.ColumnDefinitions().Append(gc0);
    grid.ColumnDefinitions().Append(gc1);
    grid.ColumnDefinitions().Append(gc2);
    grid.ColumnDefinitions().Append(gc3);

    auto tile = MakePlatformTile(
        row_val.GetString("symbol", "desktopcomputer"), 32.0, 6.0, 16.0,
        row_val.GetBool("online", true) ? kColorAccent : kColorOfflineTile);
    MUXC::Grid::SetColumn(tile, 0);

    auto name = MakeText(row_val.GetString("name"), 14.0, kWeightNormal,
                         Classic().textPrimary);
    name.Margin(MUX::Thickness{10, 0, 12, 0});
    name.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
    MUXC::Grid::SetColumn(name, 1);

    auto conn_btn = MakeGreyButton(connect_label, 24.0, 72.0);
    SuppressCardTapOnButton(conn_btn);
    conn_btn.Click([peer_id, actions](winrt::Windows::Foundation::IInspectable const&,
                                      MUX::RoutedEventArgs const&) {
      StopClickTimer();
      actions.Send("connect", peer_id);
    });
    MUXC::Grid::SetColumn(conn_btn, 2);

    MUXC::Button more_btn;
    more_btn.Width(24.0);
    more_btn.Height(24.0);
    more_btn.Padding(MUX::Thickness{0, 0, 0, 0});
    more_btn.Margin(MUX::Thickness{6, 0, 0, 0});
    more_btn.CornerRadius(UniformRadius(4.0));
    more_btn.VerticalAlignment(MUX::VerticalAlignment::Center);
    StyleFlatButton(more_btn, kColorTransparent, WUI::Color{0x0F, 0, 0, 0},
                    WUI::Color{0x1A, 0, 0, 0}, Classic().textMuted,
                    Classic().textPrimary, Classic().textPrimary);
    more_btn.Content(MakeIcon("ellipsis", 14.0, Classic().textMuted));
    SuppressCardTapOnButton(more_btn);
    more_btn.Click([peer_id, menu_copy, actions](
                       winrt::Windows::Foundation::IInspectable const& sender,
                       MUX::RoutedEventArgs const&) {
      StopClickTimer();
      if (auto anchor = sender.try_as<MUX::FrameworkElement>()) {
        ShowMenuFlyoutAt(
            anchor, menu_copy, MUXCP::FlyoutPlacementMode::BottomEdgeAlignedRight,
            [peer_id, actions](int64_t choice) {
              if (actions.revision) {
                SendNativeCoreFavoriteMenu(actions.revision, peer_id, choice);
                return;
              }
              const auto type = actions.DartEventType();
              if (type.empty()) return;
              std::string payload = "{\"peer\":\"";
              payload += MdJsonEscape(peer_id);
              payload += "\",\"choice\":";
              payload += std::to_string(choice);
              payload += "}";
              EmitShellEventRawValue(type, "menu", payload);
            });
      }
    });
    MUXC::Grid::SetColumn(more_btn, 3);

    grid.Children().Append(tile);
    grid.Children().Append(name);
    grid.Children().Append(conn_btn);
    grid.Children().Append(more_btn);

    card.Child(grid);
    outer.Children().Append(card);
  }

  return outer;
}

// ---------------------------------------------------------------------------
// Page 3: Device (设备详情)
// ---------------------------------------------------------------------------

MUXMedia::LinearGradientBrush MakeHeroGradient(std::string_view platform) {
  MUXMedia::LinearGradientBrush grad;
  auto add_stop = [&](double offset, WUI::Color color) {
    MUXMedia::GradientStop s;
    s.Offset(offset);
    s.Color(color);
    grad.GradientStops().Append(s);
  };
  if (platform == "mac") {
    grad.StartPoint(winrt::Windows::Foundation::Point{0.0f, 0.0f});
    grad.EndPoint(winrt::Windows::Foundation::Point{1.0f, 1.0f});
    add_stop(0.0, WUI::Color{255, 0x2B, 0x5D, 0xD9});
    add_stop(0.35, WUI::Color{255, 0x5F, 0x8B, 0xF0});
    add_stop(0.62, WUI::Color{255, 0xF2, 0xA6, 0x5A});
    add_stop(0.80, WUI::Color{255, 0xF7, 0xC9, 0x8C});
    add_stop(1.0, WUI::Color{255, 0x3A, 0x66, 0xD8});
  } else if (platform == "mobile") {
    grad.StartPoint(winrt::Windows::Foundation::Point{0.5f, 0.0f});
    grad.EndPoint(winrt::Windows::Foundation::Point{0.5f, 1.0f});
    add_stop(0.0, WUI::Color{255, 0xCF, 0xE0, 0xFA});
    add_stop(1.0, WUI::Color{255, 0xA9, 0xC4, 0xF0});
  } else if (platform == "linux") {
    grad.StartPoint(winrt::Windows::Foundation::Point{0.0f, 0.0f});
    grad.EndPoint(winrt::Windows::Foundation::Point{1.0f, 1.0f});
    add_stop(0.0, WUI::Color{255, 0x12, 0x34, 0x3B});
    add_stop(0.5, WUI::Color{255, 0x1F, 0x6F, 0x78});
    add_stop(1.0, WUI::Color{255, 0x4F, 0xB3, 0xA9});
  } else {
    grad.StartPoint(winrt::Windows::Foundation::Point{0.7f, 0.15f});
    grad.EndPoint(winrt::Windows::Foundation::Point{0.0f, 1.0f});
    add_stop(0.0, WUI::Color{255, 0x3D, 0x7B, 0xFF});
    add_stop(0.35, WUI::Color{255, 0x1C, 0x3F, 0xBF});
    add_stop(0.75, WUI::Color{255, 0x0B, 0x16, 0x40});
    add_stop(1.0, WUI::Color{255, 0x07, 0x0B, 0x1E});
  }
  return grad;
}

std::string HeroPlatformSymbol(std::string_view platform) {
  if (platform == "mac") return "laptopcomputer";
  if (platform == "mobile") return "iphone";
  if (platform == "linux") return "terminal";
  return "pc";
}

MUXC::PathIcon MakeVerticalMoreGlyph() {
  // UU Windows 4.50 device_title_more_normal.svg (32x32 viewBox):
  // 3 circular dots of 3.0px diameter (r=1.5), centers at y=9.5, 16.0, 22.5
  // (3.5px gap, 16.0px total vertical span, centered in 32x32).
  MUXMedia::GeometryGroup group;
  group.FillRule(MUXMedia::FillRule::EvenOdd);
  const float centers_y[3] = {1.5f, 8.0f, 14.5f};
  for (float cy : centers_y) {
    MUXMedia::EllipseGeometry dot;
    dot.Center(winrt::Windows::Foundation::Point{1.5f, cy});
    dot.RadiusX(1.5);
    dot.RadiusY(1.5);
    group.Children().Append(dot);
  }
  MUXC::PathIcon icon;
  icon.Width(3.0);
  icon.Height(16.0);
  icon.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  icon.VerticalAlignment(MUX::VerticalAlignment::Center);
  icon.Data(group);
  return icon;
}

void ShowDevicePeerMenu(MUX::FrameworkElement const& anchor,
                        const MdJsonValue& nodes, int64_t revision,
                        const DevicePageActions& actions) {
  if (!anchor || !nodes.IsArray() || nodes.array_val.empty() ||
      IsShellBlocked()) {
    return;
  }
  try {
    MUXC::MenuFlyout flyout;
    flyout.Placement(MUXCP::FlyoutPlacementMode::BottomEdgeAlignedLeft);
    flyout.ShouldConstrainToRootBounds(false);

    // UU Windows 4.50 QMenu QSS: almost-white alpha 250 bg, 1px black alpha 15
    // border, 7px radius, 2px vertical padding.
    try {
      MUX::Style presenter_style;
      presenter_style.TargetType(
          winrt::xaml_typename<MUXC::MenuFlyoutPresenter>());
      auto add_setter = [&](MUX::DependencyProperty const& prop,
                            winrt::Windows::Foundation::IInspectable const& val) {
        MUX::Setter s;
        s.Property(prop);
        s.Value(val);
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
                 winrt::box_value(156.0));
      flyout.MenuFlyoutPresenterStyle(presenter_style);
    } catch (...) {
    }

    PopulateMenuItems(flyout.Items(), nodes, [revision, actions](int64_t choice) {
      if (revision || !actions.revision) {
        DispatchTopBarAction(revision, "peerMenu", &choice);
      } else {
        actions.Send("peerMenu", {}, &choice);
      }
    });

    // UU Windows 4.50 QMenu::item QSS: 14px Microsoft YaHei UI, #E6000000 fg,
    // 3px corner radius, 3px 5px margin, 9px left padding, #0D000000 hover.
    auto item_fg = Brush(WUI::Color{0xE6, 0, 0, 0});
    auto item_hover = Brush(WUI::Color{0x0D, 0, 0, 0});
    for (auto const& base_item : flyout.Items()) {
      if (auto item = base_item.try_as<MUXC::MenuFlyoutItem>()) {
        item.FontFamily(UiFont());
        item.FontSize(14.0);
        item.Foreground(item_fg);
        item.CornerRadius(UniformRadius(3.0));
        item.Margin(MUX::Thickness{5, 2, 5, 2});
        item.Padding(MUX::Thickness{9, 4, 12, 4});
        auto res = item.Resources();
        res.Insert(winrt::box_value(L"MenuFlyoutItemBackgroundPointerOver"),
                   item_hover);
        res.Insert(winrt::box_value(L"MenuFlyoutItemBackgroundPressed"),
                   item_hover);
        res.Insert(winrt::box_value(L"MenuFlyoutItemForegroundPointerOver"),
                   item_fg);
        res.Insert(winrt::box_value(L"MenuFlyoutItemForegroundPressed"),
                   item_fg);
      }
    }

    flyout.ShowAt(anchor);
  } catch (const winrt::hresult_error& e) {
    LogHresult("ShowDevicePeerMenu failed", e.code());
  } catch (...) {
  }
}

MUX::UIElement BuildDevicePeerHeader(const MdJsonValue& bar,
                                     const DevicePageActions& actions) {
  // UU Windows 4.50 DeviceInfoTitle: 24px status pill, 26px bold name (36px
  // row), 4px gap, 32x32 ⋮ button (rx=4 hover #14000000, dots #E6000000).
  MUXC::Grid row;
  row.MinHeight(36.0);
  row.HorizontalAlignment(MUX::HorizontalAlignment::Left);
  row.Margin(MUX::Thickness{0, 0, 0, 24});
  MUXC::ColumnDefinition c0;
  c0.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
  MUXC::ColumnDefinition c1;
  c1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  MUXC::ColumnDefinition c2;
  c2.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
  row.ColumnDefinitions().Append(c0);
  row.ColumnDefinitions().Append(c1);
  row.ColumnDefinitions().Append(c2);

  std::string status = bar.GetString("status");
  if (!status.empty()) {
    bool online = (status == "online");
    MUXC::Border pill;
    pill.Height(24.0);
    pill.CornerRadius(UniformRadius(12.0));
    pill.Padding(MUX::Thickness{online ? 9.0 : 10.0, 0, online ? 9.0 : 10.0, 0});
    pill.Background(Brush(online ? kColorPillDark : Classic().pillGrey));
    pill.VerticalAlignment(MUX::VerticalAlignment::Center);
    pill.Margin(MUX::Thickness{0, 0, 11, 0});

    MUXC::StackPanel pill_row;
    pill_row.Orientation(MUXC::Orientation::Horizontal);
    pill_row.VerticalAlignment(MUX::VerticalAlignment::Center);
    pill_row.Spacing(5.0);
    if (online) {
      MUXS::Ellipse dot;
      dot.Width(6.0);
      dot.Height(6.0);
      dot.Fill(Brush(kColorOnline));
      dot.VerticalAlignment(MUX::VerticalAlignment::Center);
      pill_row.Children().Append(dot);
    }
    pill_row.Children().Append(
        MakeText(bar.GetString("statusText"), 12.0, kWeightMedium,
                 online ? kColorWhite : Classic().textMuted));
    pill.Child(pill_row);
    MUXC::Grid::SetColumn(pill, 0);
    row.Children().Append(pill);
  }

  bool dimmed = bar.GetBool("dim", false);
  auto title = MakeText(bar.GetString("title"), 26.0, kWeightBold,
                        dimmed ? Classic().textSecondary : Classic().textPrimary);
  title.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  title.MaxLines(1);
  MUXC::Grid::SetColumn(title, 1);
  row.Children().Append(title);

  const MdJsonValue* peer_menu = bar.Find("peerMenu");
  if (peer_menu && peer_menu->IsArray() && !peer_menu->array_val.empty()) {
    MdJsonValue menu_copy = *peer_menu;
    MUXC::Button more_btn;
    more_btn.Width(32.0);
    more_btn.Height(32.0);
    more_btn.Padding(MUX::Thickness{0, 0, 0, 0});
    more_btn.CornerRadius(UniformRadius(4.0));
    more_btn.VerticalAlignment(MUX::VerticalAlignment::Center);
    // 4px gap from title (DeviceInfoTitle: x = title_x + title_w + 4);
    // +1px top offset aligns the 16px dot span with Microsoft YaHei UI cap/baseline.
    more_btn.Margin(MUX::Thickness{4, 1, 0, 0});
    StyleFlatButton(more_btn, kColorTransparent, WUI::Color{0x14, 0, 0, 0},
                    WUI::Color{0x08, 0, 0, 0}, WUI::Color{0xE6, 0, 0, 0},
                    WUI::Color{0xE6, 0, 0, 0}, WUI::Color{0x73, 0, 0, 0});
    more_btn.Resources().Insert(winrt::box_value(L"ButtonForegroundDisabled"),
                                Brush(WUI::Color{0x59, 0, 0, 0}));
    SetTooltipIfNonEmpty(more_btn, bar.GetString("peerMenuTooltip"));
    more_btn.Content(MakeVerticalMoreGlyph());

    more_btn.Click([menu_copy, actions, revision = bar.GetInt("nativeCoreRevision")](
                       winrt::Windows::Foundation::IInspectable const& sender,
                       MUX::RoutedEventArgs const&) {
      if (auto anchor = sender.try_as<MUX::FrameworkElement>()) {
        ShowDevicePeerMenu(anchor, menu_copy, revision, actions);
      }
    });
    MUXC::Grid::SetColumn(more_btn, 2);
    row.Children().Append(more_btn);
  }

  return row;
}

MUXC::Border MakeSmallTag(std::string_view text, bool filled) {
  MUXC::Border box;
  box.Height(18.0);
  box.CornerRadius(UniformRadius(2.0));
  box.Padding(MUX::Thickness{4, 0, 4, 0});
  box.VerticalAlignment(MUX::VerticalAlignment::Center);
  if (filled) {
    box.Background(Brush(Classic().accentSoft));
  } else {
    box.BorderBrush(Brush(kColorTagOutline));
    box.BorderThickness(MUX::Thickness{1, 1, 1, 1});
  }
  box.Child(MakeText(text, 11.0, kWeightNormal,
                     filled ? kColorAccent : Classic().textSecondary));
  return box;
}

MUX::UIElement BuildSessionsPanel(const MdJsonValue& sessions,
                                  const DevicePageActions& actions) {
  // UU Windows: #DEF0FF bar (56px high), #D6EDFF border, radius 4.
  MUXC::Border panel;
  panel.Background(Brush(Classic().surface));
  panel.BorderBrush(Brush(Classic().sessionsBorder));
  panel.BorderThickness(MUX::Thickness{1, 1, 1, 1});
  panel.CornerRadius(UniformRadius(4.0));
  panel.Margin(MUX::Thickness{0, 0, 0, 16});

  MUXC::StackPanel col;

  MUXC::Border bar;
  bar.Height(56.0);
  bar.Background(Brush(Classic().sessionsBar));
  bar.Padding(MUX::Thickness{16, 0, 12, 0});
  bar.Tapped([](winrt::Windows::Foundation::IInspectable const&,
                MUXI::TappedRoutedEventArgs const& e) {
    if (e.Handled() || IsShellBlocked()) return;
    g_pages.device_sessions_open = !g_pages.device_sessions_open;
    auto dq = GetDispatcherQueue();
    auto alive = GetLifetime();
    uint64_t gen = g_pages.generation;
    if (dq && alive) {
      dq.TryEnqueue([alive, gen]() {
        if (!alive->load() || g_pages.generation != gen) return;
        RebuildCurrentPage(false);
      });
    } else {
      RebuildCurrentPage(false);
    }
  });

  MUXC::Grid bar_grid;
  MUXC::ColumnDefinition bc0;
  bc0.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
  MUXC::ColumnDefinition bc1;
  bc1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  MUXC::ColumnDefinition bc2;
  bc2.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
  MUXC::ColumnDefinition bc3;
  bc3.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
  bar_grid.ColumnDefinitions().Append(bc0);
  bar_grid.ColumnDefinitions().Append(bc1);
  bar_grid.ColumnDefinitions().Append(bc2);
  bar_grid.ColumnDefinitions().Append(bc3);

  MUXC::StackPanel lead;
  lead.Orientation(MUXC::Orientation::Horizontal);
  lead.VerticalAlignment(MUX::VerticalAlignment::Center);
  lead.Children().Append(MakeIcon("display", 18.0, kColorAccent));
  auto title =
      MakeText(sessions.GetString("title"), 16.0, kWeightBold, kColorAccent);
  title.Margin(MUX::Thickness{10, 0, 12, 0});
  lead.Children().Append(title);
  MUXC::Border sep;
  sep.Width(1.0);
  sep.Height(14.0);
  sep.Background(Brush(WUI::Color{0x4D, 0x3A, 0x7B, 0xFC}));
  sep.VerticalAlignment(MUX::VerticalAlignment::Center);
  sep.Margin(MUX::Thickness{0, 0, 12, 0});
  lead.Children().Append(sep);
  MUXC::Grid::SetColumn(lead, 0);

  auto headline = MakeText(sessions.GetString("headline"), 14.0, kWeightNormal,
                           kColorAccent);
  headline.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  headline.MaxLines(1);
  headline.Margin(MUX::Thickness{0, 0, 10, 0});
  MUXC::Grid::SetColumn(headline, 1);

  bool all_busy = sessions.GetBool("allBusy", false);
  auto all_btn = MakeOutlineButton(sessions.GetString("all"), 24.0, 0.0, !all_busy);
  SuppressCardTapOnButton(all_btn);
  if (!all_busy) {
    all_btn.Click([actions](winrt::Windows::Foundation::IInspectable const&,
                     MUX::RoutedEventArgs const&) {
      actions.Send("disconnectAll");
    });
  }
  MUXC::Grid::SetColumn(all_btn, 2);

  auto chev = MakeIcon(
      g_pages.device_sessions_open ? "chevron.up" : "chevron.down", 12.0,
      kColorAccent);
  chev.Margin(MUX::Thickness{10, 0, 4, 0});
  MUXC::Grid::SetColumn(chev, 3);

  bar_grid.Children().Append(lead);
  bar_grid.Children().Append(headline);
  bar_grid.Children().Append(all_btn);
  bar_grid.Children().Append(chev);
  bar.Child(bar_grid);
  col.Children().Append(bar);

  if (g_pages.device_sessions_open) {
    std::string elapsed_tpl = sessions.GetString("elapsed", "{0}");
    MUXC::StackPanel body;
    body.Padding(MUX::Thickness{16, 6, 12, 8});

    if (const MdJsonValue* groups = sessions.Find("groups");
        groups && groups->IsArray()) {
      for (const auto& grp : groups->array_val) {
        if (!grp.IsObject()) {
          continue;
        }
        auto glabel = MakeText(grp.GetString("label"), 12.0, kWeightMedium,
                               Classic().textMuted);
        glabel.Margin(MUX::Thickness{0, 6, 0, 2});
        body.Children().Append(glabel);

        if (const MdJsonValue* rows = grp.Find("rows");
            rows && rows->IsArray()) {
          for (const auto& r : rows->array_val) {
            if (!r.IsObject()) {
              continue;
            }
            MUXC::Grid srow;
            srow.Height(58.0);
            MUXC::ColumnDefinition sc0;
            sc0.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
            MUXC::ColumnDefinition sc1;
            sc1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
            MUXC::ColumnDefinition sc2;
            sc2.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
            srow.ColumnDefinitions().Append(sc0);
            srow.ColumnDefinitions().Append(sc1);
            srow.ColumnDefinitions().Append(sc2);

            auto tile = MakePlatformTile(r.GetString("symbol", "pc"), 40.0, 4.0,
                                         20.0);
            MUXC::Grid::SetColumn(tile, 0);

            MUXC::StackPanel info_col;
            info_col.VerticalAlignment(MUX::VerticalAlignment::Center);
            info_col.Margin(MUX::Thickness{12, 0, 12, 0});
            info_col.Spacing(4.0);

            MUXC::Grid line1;
            line1.HorizontalAlignment(MUX::HorizontalAlignment::Left);
            MUXC::ColumnDefinition l1c0;
            l1c0.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
            MUXC::ColumnDefinition l1c1;
            l1c1.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
            line1.ColumnDefinitions().Append(l1c0);
            line1.ColumnDefinitions().Append(l1c1);
            auto rname = MakeText(r.GetString("name"), 15.0, kWeightNormal,
                                  Classic().textPrimary);
            rname.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
            rname.MaxLines(1);
            MUXC::Grid::SetColumn(rname, 0);
            line1.Children().Append(rname);
            std::string me = r.GetString("me");
            if (!me.empty()) {
              auto me_tag = MakeSmallTag(me, true);
              me_tag.Margin(MUX::Thickness{6, 0, 0, 0});
              MUXC::Grid::SetColumn(me_tag, 1);
              line1.Children().Append(me_tag);
            }

            MUXC::StackPanel line2;
            line2.Orientation(MUXC::Orientation::Horizontal);
            line2.Spacing(6.0);
            line2.Children().Append(MakeSmallTag(r.GetString("type"), false));
            int64_t since_ms = r.GetInt("since", 0);
            auto elapsed_tb = MakeText(FormatElapsedText(since_ms, elapsed_tpl),
                                       12.0, kWeightNormal,
                                       Classic().textSecondary);
            line2.Children().Append(elapsed_tb);
            g_pages.elapsed_entries.push_back(
                ElapsedEntry{elapsed_tb, since_ms, elapsed_tpl});

            info_col.Children().Append(line1);
            info_col.Children().Append(line2);
            MUXC::Grid::SetColumn(info_col, 1);

            bool busy = r.GetBool("busy", false);
            std::string session_id = r.GetString("id");
            // UU Windows disconnect_btn_normal: 80x28.
            auto disc_btn =
                MakeOutlineButton(r.GetString("disconnect"), 28.0, 80.0, !busy);
            if (!busy) {
              disc_btn.Click(
                  [session_id, actions](winrt::Windows::Foundation::IInspectable const&,
                               MUX::RoutedEventArgs const&) {
                    actions.Send("disconnect", session_id);
                  });
            }
            MUXC::Grid::SetColumn(disc_btn, 2);

            srow.Children().Append(tile);
            srow.Children().Append(info_col);
            srow.Children().Append(disc_btn);
            body.Children().Append(srow);
          }
        }
      }
    }
    col.Children().Append(body);
  }

  panel.Child(col);
  return panel;
}

bool ClientAnimationsEnabled();

MUXC::Grid BuildWakeWaitingIndicator(std::string_view status) {
  MUXC::Grid indicator;
  indicator.Name(L"DeviceWakeWaiting");
  indicator.Width(64);
  indicator.Height(64);
  indicator.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  indicator.VerticalAlignment(MUX::VerticalAlignment::Center);
  indicator.IsHitTestVisible(false);
  MUX::Automation::AutomationProperties::SetName(indicator, Utf8ToWide(status));

  MUXS::Ellipse track;
  track.Width(60.8);
  track.Height(60.8);
  track.Stroke(Brush(WUI::Color{64, 255, 255, 255}));
  track.StrokeThickness(3.2);
  indicator.Children().Append(track);

  // Figma 29:71 arc, translated from its SVG origin to the center of the ring.
  auto arc = MakeGalleryIcon(64,
      L"M32 0C37.05 0 42.028 1.195 46.528 3.488"
      L"C51.027 5.780 54.920 9.105 57.889 13.191"
      L"C60.857 17.276 62.816 22.006 63.606 26.994"
      L"C64.396 31.982 63.994 37.086 62.434 41.889"
      L"L59.390 40.900C60.795 36.577 61.157 31.984 60.445 27.495"
      L"C59.734 23.006 57.971 18.749 55.300 15.072"
      L"C52.628 11.395 49.125 8.402 45.075 6.339"
      L"C41.025 4.276 36.545 3.2 32 3.2Z", kColorWhite);
  MUXMedia::RotateTransform rotation;
  arc.RenderTransformOrigin({0.5f, 0.5f});
  arc.RenderTransform(rotation);
  indicator.Children().Append(arc);

  MUXC::Border button;
  button.Width(52);
  button.Height(52);
  button.CornerRadius(UniformRadius(26));
  button.Background(Brush(WUI::Color{255, 0x16, 0x82, 0x5d}));
  button.Child(MakeGalleryIcon(24,
      L"M12 3V11M6.4 6.6A8 8 0 1 0 17.6 6.6", kColorWhite, 2.2));
  indicator.Children().Append(button);

  if (ClientAnimationsEnabled()) {
    MUXA::DoubleAnimation spin;
    spin.From(winrt::Windows::Foundation::IReference<double>(0.0));
    spin.To(winrt::Windows::Foundation::IReference<double>(360.0));
    spin.Duration({std::chrono::milliseconds(800), MUX::DurationType::TimeSpan});
    spin.RepeatBehavior(MUXA::RepeatBehaviorHelper::Forever());
    MUXA::Storyboard::SetTarget(spin, rotation);
    MUXA::Storyboard::SetTargetProperty(spin, L"Angle");
    MUXA::Storyboard animation;
    animation.Children().Append(spin);
    indicator.Loaded([animation](auto const&, auto const&) { animation.Begin(); });
    indicator.Unloaded([animation](auto const&, auto const&) { animation.Stop(); });
  }
  return indicator;
}

MUX::UIElement BuildHeroView(const MdJsonValue& hero,
                            const DevicePageActions& actions) {
  bool online = hero.GetBool("online", false);
  bool is_self = hero.GetBool("self", false);
  bool connected = hero.GetBool("connected", false);
  bool can_wake = hero.GetBool("canWake", false);
  const bool waking = !online && !is_self && hero.GetBool("waking");
  std::string platform = hero.GetString("platform", "windows");
  std::string wp_key = hero.GetString("wallpaper");
  auto wp_bmp = FindCachedImage(wp_key);

  MUXC::Border clip_box;
  clip_box.Height(240.0);
  clip_box.CornerRadius(MUX::CornerRadius{3, 3, 0, 0});

  MUXC::Grid stack;
  stack.Height(240.0);
  MUXMedia::ScaleTransform zoom{nullptr};
  MUXC::Image blur_img{nullptr};
  g_pages.device_blur_image = winrt::weak_ref<MUXC::Image>{};
  if (wp_bmp) {
    auto make_image = [](MUXImaging::BitmapImage const& bitmap) {
      MUXC::Image img;
      img.Source(bitmap);
      img.Height(240.0);
      img.Stretch(MUXMedia::Stretch::UniformToFill);
      return img;
    };
    MUXC::Grid wallpaper_viewport;
    wallpaper_viewport.IsHitTestVisible(false);
    MUXMedia::RectangleGeometry clip;
    wallpaper_viewport.Clip(clip);
    wallpaper_viewport.SizeChanged(
        [clip](auto const&, MUX::SizeChangedEventArgs const& args) {
          auto size = args.NewSize();
          clip.Rect(winrt::Windows::Foundation::Rect{0, 0, size.Width, size.Height});
        });

    MUXC::Grid wallpaper_layers;
    wallpaper_layers.Children().Append(make_image(wp_bmp));
    if (online) {
      blur_img = make_image(FindCachedImage(hero.GetString("wallpaperPreview")));
      blur_img.Opacity(connected ? 1.0 : 0.0);
      wallpaper_layers.Children().Append(blur_img);
      g_pages.device_blur_image = winrt::make_weak(blur_img);

      zoom = MUXMedia::ScaleTransform();
      zoom.ScaleX(connected ? kPreviewScale : 1.0);
      zoom.ScaleY(connected ? kPreviewScale : 1.0);
      wallpaper_layers.RenderTransformOrigin(
          winrt::Windows::Foundation::Point{0.5f, 0.5f});
      wallpaper_layers.RenderTransform(zoom);
    }
    wallpaper_viewport.Children().Append(wallpaper_layers);
    stack.Children().Append(wallpaper_viewport);
    stack.Background(Brush(WUI::Color{0, 0, 0, 0})); // Keep the full hero hittable.
  } else {
    stack.Background(MakeHeroGradient(platform));
  }

  if (!online) {
    MUXC::Border scrim;
    scrim.Background(Brush(WUI::Color{0x38, 0xFF, 0xFF, 0xFF}));
    stack.Children().Append(scrim);
  }

  if (!can_wake && !waking && !wp_bmp) {
    auto glyph = MakeIcon(HeroPlatformSymbol(platform), 56.0,
                          WUI::Color{0x73, 0xFF, 0xFF, 0xFF}, "desktopcomputer");
    stack.Children().Append(glyph);
  }

  if (online && !connected) {
    MUXC::Grid hover_layer;
    hover_layer.Opacity(0.0);

    MUXC::StackPanel enter_row;
    enter_row.Orientation(MUXC::Orientation::Horizontal);
    enter_row.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    // Like UU: the label sits near the bottom of the preview, not centered.
    enter_row.VerticalAlignment(MUX::VerticalAlignment::Bottom);
    enter_row.Margin(MUX::Thickness{0, 0, 0, 30});
    enter_row.Spacing(8.0);
    enter_row.Children().Append(
        MakeText(hero.GetString("enter"), 16.0, kWeightSemiBold, kColorWhite));
    enter_row.Children().Append(MakeIcon("arrow.right", 16.0, kColorWhite));
    hover_layer.Children().Append(enter_row);
    stack.Children().Append(hover_layer);

    auto set_hover = [weak_hover = winrt::make_weak(hover_layer),
                      weak_blur = g_pages.device_blur_image, zoom](bool hot) {
      const double alpha = hot ? 1.0 : 0.0;
      if (auto h = weak_hover.get()) h.Opacity(alpha);
      if (auto blur = weak_blur.get()) blur.Opacity(alpha);
      if (zoom) {
        const double scale = hot ? kPreviewScale : 1.0;
        zoom.ScaleX(scale);
        zoom.ScaleY(scale);
      }
    };
    stack.PointerEntered([set_hover](auto const&, auto const&) { set_hover(true); });
    stack.PointerExited([set_hover](auto const&, auto const&) { set_hover(false); });
    stack.PointerCanceled([set_hover](auto const&, auto const&) { set_hover(false); });
    stack.Tapped([actions](winrt::Windows::Foundation::IInspectable const&,
                    MUXI::TappedRoutedEventArgs const& e) {
      if (e.Handled()) return;
      actions.Send("enter");
    });
  }

  if (connected) {
    MUXC::StackPanel col;
    col.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    col.VerticalAlignment(MUX::VerticalAlignment::Center);

    // UU desktop_connected.svg (80x80): wifi arcs above outlined 68x40 monitor.
    MUXC::Grid icon_box;
    icon_box.Width(80.0);
    icon_box.Height(76.0);
    icon_box.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    auto wifi = MakeIcon("wifi", 26.0, WUI::Color{0xD1, 0xFF, 0xFF, 0xFF});
    wifi.VerticalAlignment(MUX::VerticalAlignment::Top);
    wifi.Margin(MUX::Thickness{0, 2, 0, 0});
    MUXC::Border monitor;
    monitor.Width(68.0);
    monitor.Height(40.0);
    monitor.CornerRadius(UniformRadius(7.0));
    monitor.BorderBrush(Brush(WUI::Color{0xD1, 0xFF, 0xFF, 0xFF}));
    monitor.BorderThickness(MUX::Thickness{3, 3, 3, 3});
    monitor.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    monitor.VerticalAlignment(MUX::VerticalAlignment::Bottom);
    icon_box.Children().Append(wifi);
    icon_box.Children().Append(monitor);

    auto cap = MakeText(hero.GetString("connectedText"), 13.0, kWeightNormal,
                        WUI::Color{0xC7, 0xFF, 0xFF, 0xFF});
    cap.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    cap.Margin(MUX::Thickness{0, 10, 0, 20});

    auto show_btn = MakeFilledBlueButton(hero.GetString("showWindow"), 30.0,
                                         124.0, 14.0, kWeightNormal, 16.0, 4.0);
    show_btn.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    SuppressCardTapOnButton(show_btn);
    show_btn.Click([actions](winrt::Windows::Foundation::IInspectable const&,
                      MUX::RoutedEventArgs const&) {
      actions.Send("showWindow");
    });

    col.Children().Append(icon_box);
    col.Children().Append(cap);
    col.Children().Append(show_btn);
    stack.Children().Append(col);
  }

  if (waking) {
    stack.Children().Append(BuildWakeWaitingIndicator(hero.GetString("powerTip")));
  } else if (can_wake) {
    MUXC::Button power_btn;
    power_btn.Width(72.0);
    power_btn.Height(72.0);
    power_btn.Padding(MUX::Thickness{0, 0, 0, 0});
    power_btn.CornerRadius(UniformRadius(36.0));
    power_btn.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    power_btn.VerticalAlignment(MUX::VerticalAlignment::Center);
    StyleBorderedButton(power_btn, WUI::Color{0xEB, 0xFF, 0xFF, 0xFF},
                        kColorWhite, Classic().chrome,
                        WUI::Color{0xEB, 0xFF, 0xFF, 0xFF}, kColorAccent,
                        kColorAccentHover, kColorAccentPressed, kColorAccent,
                        kColorWhite, kColorWhite, kColorWhite, 1.5);
    SetTooltipIfNonEmpty(power_btn, hero.GetString("powerTip"));

    power_btn.Content(MakeIcon("power", 28.0, kColorAccent));
    SuppressCardTapOnButton(power_btn);
    power_btn.Click([actions](winrt::Windows::Foundation::IInspectable const&,
                              MUX::RoutedEventArgs const&) { actions.Send("wake"); });
    stack.Children().Append(power_btn);
  }

  if (can_wake || waking) {
    bool is_err = hero.GetBool("captionError", false);
    auto cap = MakeText(hero.GetString("caption"), 12.0, kWeightNormal,
                        is_err ? kColorErrorText : Classic().textSecondary);
    cap.TextWrapping(MUX::TextWrapping::Wrap);
    cap.TextAlignment(MUX::TextAlignment::Center);
    cap.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    cap.VerticalAlignment(MUX::VerticalAlignment::Bottom);
    cap.Margin(MUX::Thickness{32, 0, 32, 16});
    stack.Children().Append(cap);
  }

  if (is_self) {
    auto self_txt = MakeText(hero.GetString("selfText"), 12.0, kWeightNormal,
                             Classic().textMuted);
    self_txt.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    self_txt.VerticalAlignment(MUX::VerticalAlignment::Bottom);
    self_txt.Margin(MUX::Thickness{16, 0, 16, 30});
    stack.Children().Append(self_txt);
  }

  clip_box.Child(stack);
  return clip_box;
}

MUX::UIElement BuildDeviceToolRow(const MdJsonValue& page,
                                 const DevicePageActions& actions) {
  // UU Windows: 50px high tool strip, gradient #F5F4F4 -> #FFFFFF.
  MUXMedia::LinearGradientBrush bg_grad;
  bg_grad.StartPoint(winrt::Windows::Foundation::Point{0.5f, 0.0f});
  bg_grad.EndPoint(winrt::Windows::Foundation::Point{0.5f, 1.0f});
  MUXMedia::GradientStop gs0;
  gs0.Offset(0.0);
  gs0.Color(WUI::Color{255, 0xF5, 0xF4, 0xF4});
  MUXMedia::GradientStop gs1;
  gs1.Offset(1.0);
  gs1.Color(kColorWhite);
  bg_grad.GradientStops().Append(gs0);
  bg_grad.GradientStops().Append(gs1);

  MUXC::Border strip;
  strip.Height(50.0);
  strip.Background(bg_grad);

  MUXC::Grid grid;
  const MdJsonValue* tools = page.Find("tools");
  size_t tool_count = (tools && tools->IsArray()) ? tools->array_val.size() : 0;

  int col_idx = 0;
  auto add_sep = [&]() {
    MUXC::ColumnDefinition cs;
    cs.Width(MUX::GridLength{1.0, MUX::GridUnitType::Pixel});
    grid.ColumnDefinitions().Append(cs);
    MUXC::Border sep;
    sep.Width(1.0);
    sep.Height(18.0);
    sep.Background(Brush(Classic().toolSep));
    sep.VerticalAlignment(MUX::VerticalAlignment::Center);
    MUXC::Grid::SetColumn(sep, col_idx);
    grid.Children().Append(sep);
    ++col_idx;
  };

  if (tool_count > 0) {
    for (size_t i = 0; i < tool_count; ++i) {
      if (i > 0) {
        add_sep();
      }
      const auto& t = tools->array_val[i];
      MUXC::ColumnDefinition ct;
      ct.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
      grid.ColumnDefinitions().Append(ct);

      bool enabled = t.GetBool("enabled", false);
      std::string tool_id = t.GetString("id");
      WUI::Color fg = enabled ? Classic().textSecondary : Classic().actionDisabled;

      MUXC::Button btn;
      btn.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
      btn.VerticalAlignment(MUX::VerticalAlignment::Stretch);
      btn.Padding(MUX::Thickness{4, 0, 4, 0});
      btn.CornerRadius(UniformRadius(0.0));
      btn.IsEnabled(enabled);
      StyleBorderedButton(btn, kColorTransparent, Classic().chrome, Classic().hover,
                          kColorTransparent, fg, Classic().textPrimary,
                          Classic().textPrimary, Classic().actionDisabled,
                          kColorTransparent, kColorTransparent,
                          kColorTransparent, 0.0);

      MUXC::StackPanel inner;
      inner.Orientation(MUXC::Orientation::Horizontal);
      inner.HorizontalAlignment(MUX::HorizontalAlignment::Center);
      inner.VerticalAlignment(MUX::VerticalAlignment::Center);
      inner.Spacing(10.0);
      auto t_icon = MakeIcon(t.GetString("symbol"), 16.0, fg);
      auto lbl = MakeText(t.GetString("label"), 14.0, kWeightNormal, fg);
      lbl.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
      inner.Children().Append(t_icon);
      inner.Children().Append(lbl);
      btn.Content(inner);

      if (enabled) {
        auto weak_icon = winrt::make_weak(t_icon);
        auto weak_lbl = winrt::make_weak(lbl);
        btn.PointerEntered([weak_icon, weak_lbl](
                               winrt::Windows::Foundation::IInspectable const&,
                               MUXI::PointerRoutedEventArgs const&) {
          if (auto ic = weak_icon.get()) ic.Foreground(Brush(Classic().textPrimary));
          if (auto lb = weak_lbl.get()) lb.Foreground(Brush(Classic().textPrimary));
        });
        btn.PointerExited([weak_icon, weak_lbl](
                              winrt::Windows::Foundation::IInspectable const&,
                              MUXI::PointerRoutedEventArgs const&) {
          if (auto ic = weak_icon.get()) ic.Foreground(Brush(Classic().textSecondary));
          if (auto lb = weak_lbl.get()) lb.Foreground(Brush(Classic().textSecondary));
        });
        btn.Click([tool_id, actions](winrt::Windows::Foundation::IInspectable const&,
                            MUX::RoutedEventArgs const&) {
          actions.Send("tool", tool_id);
        });
      }
      MUXC::Grid::SetColumn(btn, col_idx);
      grid.Children().Append(btn);
      ++col_idx;
    }
  } else {
    MUXC::ColumnDefinition sp;
    sp.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
    grid.ColumnDefinitions().Append(sp);
    ++col_idx;
  }

  add_sep();

  MUXC::ColumnDefinition cm;
  cm.Width(MUX::GridLength{52.0, MUX::GridUnitType::Pixel});
  grid.ColumnDefinitions().Append(cm);

  MUXC::Button more_btn;
  more_btn.Width(52.0);
  more_btn.VerticalAlignment(MUX::VerticalAlignment::Stretch);
  more_btn.Padding(MUX::Thickness{0, 0, 0, 0});
  more_btn.CornerRadius(UniformRadius(0.0));
  StyleFlatButton(more_btn, kColorTransparent, Classic().chrome, Classic().hover,
                  Classic().textSecondary, Classic().textPrimary, Classic().textPrimary);
  SetTooltipIfNonEmpty(more_btn, page.GetString("more"));
  more_btn.Content(MakeIcon("square.grid.2x2", 16.0, Classic().textSecondary));

  const MdJsonValue* more_menu = page.Find("moreMenu");
  MdJsonValue more_menu_copy =
      (more_menu && more_menu->IsArray()) ? *more_menu : MdJsonValue{};
  more_btn.Click([more_menu_copy, actions](
                     winrt::Windows::Foundation::IInspectable const& sender,
                     MUX::RoutedEventArgs const&) {
    if (more_menu_copy.IsArray() && !more_menu_copy.array_val.empty()) {
      if (auto anchor = sender.try_as<MUX::FrameworkElement>()) {
        ShowMenuFlyoutAt(
            anchor, more_menu_copy,
            MUXCP::FlyoutPlacementMode::BottomEdgeAlignedRight,
            [actions](int64_t choice) { actions.Send("moreMenu", {}, &choice); });
        return;
      }
    }
    actions.Send("more");
  });
  MUXC::Grid::SetColumn(more_btn, col_idx);
  grid.Children().Append(more_btn);

  strip.Child(grid);
  return strip;
}

MUX::UIElement BuildDevicePage(const MdJsonValue& page,
                               const MdJsonValue* bar) {
  const DevicePageActions actions{page.GetInt("bootstrapDeviceRevision")};
  std::string id = page.GetString("id");
  if (id != g_pages.device_id) {
    g_pages.device_id = id;
    g_pages.device_sessions_open = false;
  }

  MUXC::Grid wrapper;
  wrapper.Padding(MUX::Thickness{40, 23, 40, 28});

  MUXC::StackPanel col;
  col.MaxWidth(600.0);
  col.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);

  if (bar && bar->IsObject() && !bar->GetString("title").empty()) {
    col.Children().Append(BuildDevicePeerHeader(*bar, actions));
  }

  if (const MdJsonValue* sessions = page.Find("sessions");
      sessions && sessions->IsObject()) {
    col.Children().Append(BuildSessionsPanel(*sessions, actions));
  } else {
    g_pages.device_sessions_open = false;
  }

  // UU Windows preview card: flat white card, radius 4, 1px #E4E4E4 border.
  MUXC::Border card;
  card.Background(Brush(Classic().surface));
  card.BorderBrush(Brush(Classic().winCardBorder));
  card.BorderThickness(MUX::Thickness{1, 1, 1, 1});
  card.CornerRadius(UniformRadius(4.0));

  MUXC::StackPanel card_col;
  if (const MdJsonValue* hero = page.Find("hero"); hero && hero->IsObject()) {
    card_col.Children().Append(BuildHeroView(*hero, actions));
  }
  card_col.Children().Append(MakeDivider(0.0, 0.0, Classic().cardBorder));
  card_col.Children().Append(BuildDeviceToolRow(page, actions));

  g_pages.device_card = card_col;
  card.Child(card_col);
  col.Children().Append(card);
  wrapper.Children().Append(col);
  return wrapper;
}

// ---------------------------------------------------------------------------
// Page 4: Assist (远程协助 / 开始协助)
// ---------------------------------------------------------------------------

struct AssistPageActions {
  int64_t revision;
  bool rust;
  bool bootstrap;
  uint64_t generation = g_pages.generation;

  explicit AssistPageActions(const MdJsonValue& page)
      : revision(page.GetInt("nativeCoreAssistRevision")),
        rust(page.GetInt("nativeCoreRevision") > 0),
        bootstrap(page.GetBool("bootstrapAssist")) {}

  bool Current() const {
    if (bootstrap && !IsWindowVisible(GetHostHwnd())) return false;
    return (!bootstrap && !HasNativeCore()) ||
           (revision > 0 && generation == g_pages.generation &&
            !g_pages.incoming_expanded &&
            !IsShellBlocked() && IsWindow(GetHostHwnd()));
  }

  void Send(std::string_view id, MdJsonValue value = {}) const {
    if (!Current()) return;
    if (rust) {
      SendNativeCoreAssistAction(revision, id, std::move(value));
      return;
    }
    if (revision > 0) {
      MdJsonValue event;
      event.type = MdJsonValue::Type::kObject;
      auto& marker = event.object_val["revision"];
      marker.type = MdJsonValue::Type::kInt;
      marker.int_val = revision;
      if (!value.IsNull()) event.object_val["value"] = std::move(value);
      EmitShellEventRawValue("nativeCoreAssistPageFallback", id, MdJsonStringify(event));
      return;
    }
    if (value.IsNull()) {
      const std::string action(id);
      EmitShellEvent("page", &action);
    } else {
      EmitShellEventRawValue("page", id, MdJsonStringify(value));
    }
  }

  void Send(std::string_view id, int64_t index) const {
    MdJsonValue value;
    value.type = MdJsonValue::Type::kInt;
    value.int_val = index;
    Send(id, std::move(value));
  }

  void Send(std::string_view id, bool on) const {
    MdJsonValue value;
    value.type = MdJsonValue::Type::kBool;
    value.bool_val = on;
    Send(id, std::move(value));
  }

  void Send(std::string_view id, std::string text) const {
    MdJsonValue value;
    value.type = MdJsonValue::Type::kString;
    value.string_val = std::move(text);
    Send(id, std::move(value));
  }

  void ToggleCode(std::function<void()> apply) const {
    if (!Current()) return;
    if (rust) {
      SendNativeCoreAssistAction(revision, "toggleCode", {}, std::move(apply));
    } else {
      apply();
    }
  }
};

void ShowGalleryNotice(std::string_view message) {
  MdJsonValue args;
  args.type = MdJsonValue::Type::kObject;
  auto& text = args.object_val["text"];
  text.type = MdJsonValue::Type::kString;
  text.string_val = message;
  if (!ShowNativeToast(GetHostHwnd(), args)) {
    LogDebug("WinUI could not show the device gallery notice.");
  }
}

void RunGalleryDeviceTool(const GalleryRequest& request) {
  const auto& page = g_pages.last_page;
  if (page.GetString("id") != request.peer_id) return;
  const auto* hero = page.Find("hero");
  const auto* menu = page.Find("moreMenu");
  if (!hero || !hero->GetBool("online") || hero->GetBool("self") || !menu ||
      !menu->IsArray()) return;
  for (const auto& item : menu->array_val) {
    if (item.GetInt("id", -1) == request.tool && item.GetBool("enabled", true)) {
      if (request.tool == 1 && hero->GetBool("connected")) {
        ShowGalleryNotice(IsDeviceGalleryChinese()
                              ? "请在当前远控窗口的控制中心开启观看模式。"
                              : "Enable View only from Control Center in the open remote window.");
        return;
      }
      DevicePageActions{page.GetInt("bootstrapDeviceRevision")}.Send(
          "moreMenu", {}, &request.tool);
      return;
    }
  }
}

bool GalleryHasShareCode(const MdJsonValue& device) {
  if (!device.GetBool("service")) return false;
  const auto code = device.GetString("code");
  // The model also reports display text while generating a code or accepting clicks only.
  return (code.size() == 6 || code.size() == 8 || code.size() == 10) &&
         code.find_first_not_of("0123456789abcdefghijklmnopqrstuvwxyz") == std::string::npos;
}

void FinishDeviceGalleryRequest(const std::string& kind) {
  auto pending = std::exchange(g_pages.gallery_request, std::nullopt);
  if (!pending) return;
  const auto expected = pending->kind == GalleryRequest::Kind::Tool ? "device" : "assist";
  if (kind != expected) return;
  auto queue = GetDispatcherQueue();
  auto lifetime = GetLifetime();
  if (!queue || !lifetime) return;
  // Finish the shell update before dispatching an action against the new page.
  if (!queue.TryEnqueue(MUD::DispatcherQueuePriority::Low,
                        [request = std::move(*pending), expected, lifetime] {
    if (!lifetime->load() || g_pages.current_kind != expected ||
        g_pages.incoming_expanded || IsShellBlocked() ||
        !IsWindowVisible(GetHostHwnd())) return;
    if (request.kind == GalleryRequest::Kind::Tool) {
      RunGalleryDeviceTool(request);
      return;
    }
    const AssistPageActions actions(g_pages.last_page);
    if (request.kind == GalleryRequest::Kind::Connect) {
      actions.Send("connect", request.peer_id);
    } else if (const auto* device = g_pages.last_page.Find("device");
               device && !device->GetString("id").empty()) {
      if (!device->GetBool("temp")) {
        actions.Send("copyId");
      } else if (GalleryHasShareCode(*device)) {
        actions.Send("share");
      } else {
        ShowGalleryNotice(IsDeviceGalleryChinese() ? "暂无可分享的临时验证码。"
                                                    : "No temporary code is available to share.");
      }
    }
  })) {
    LogDebug("WinUI could not queue the selected device gallery action.");
  }
}

void UpdateAssistConnectEnabled() {
  if (!g_pages.assist_partner_box || !g_pages.assist_connect_btn) {
    return;
  }
  std::string text = WideToUtf8(std::wstring_view(g_pages.assist_partner_box.Text()));
  bool can = !TrimSpaces(text).empty();
  g_pages.assist_connect_btn.IsEnabled(can);
}

void SubmitAssistPartnerConnect(const AssistPageActions& actions) {
  if (!g_pages.assist_partner_box ||
      (g_pages.gallery_rendered && !GalleryPageCanAct(actions.generation))) {
    return;
  }
  std::string raw = WideToUtf8(std::wstring_view(g_pages.assist_partner_box.Text()));
  std::string id = StripSpaces(raw);
  if (id.empty()) {
    return;
  }
  actions.Send("connect", std::move(id));
}

MUXC::TextBox AssistPartnerInput() {
  if (g_pages.assist_partner_box) return g_pages.assist_partner_box;
  MUXC::TextBox input;
  input.FontFamily(UiFont());
  input.Background(Brush(Classic().surface));
  input.BorderThickness(MUX::Thickness{1, 1, 1, 1});
  input.VerticalContentAlignment(MUX::VerticalAlignment::Center);
  g_pages.assist_text_revoker = input.TextChanged(
      winrt::auto_revoke,
      [](auto const&, auto const&) { UpdateAssistConnectEnabled(); });
  g_pages.assist_key_revoker = input.KeyDown(
      winrt::auto_revoke, [](auto const&, MUXI::KeyRoutedEventArgs const& event) {
        if (event.Key() != winrt::Windows::System::VirtualKey::Enter) return;
        event.Handled(true);
        SubmitAssistPartnerConnect(AssistPageActions(g_pages.last_page));
      });
  g_pages.assist_partner_box = input;
  return input;
}

MUXC::Border MakeAssistCard(MUX::Thickness padding, double bottom_margin) {
  // UU Windows #localWidget / #remoteWidget (QSS 75-84): R4, 1px black 24/255.
  MUXC::Border card;
  card.Background(Brush(Classic().cardBg));
  card.BorderBrush(Brush(Classic().fieldBorder));
  card.BorderThickness(MUX::Thickness{1, 1, 1, 1});
  card.CornerRadius(UniformRadius(4.0));
  card.Padding(padding);
  card.Margin(MUX::Thickness{0, 0, 0, bottom_margin});
  return card;
}

MUX::UIElement BuildAssistPage(const MdJsonValue& page) {
  const AssistPageActions actions(page);
  MUXC::Grid wrapper;
  wrapper.Padding(MUX::Thickness{40, 28, 40, 28});

  MUXC::StackPanel col;
  col.MaxWidth(680.0);
  col.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);

  // 1. Setup / login-gate warning cards (if any).
  if (const MdJsonValue* setup = page.Find("setup");
      setup && setup->IsArray() && !setup->array_val.empty()) {
    size_t n = setup->array_val.size();
    for (size_t i = 0; i < n; ++i) {
      const auto& item = setup->array_val[i];
      if (!item.IsObject()) {
        continue;
      }
      auto card = MakeAssistCard(MUX::Thickness{14, 10, 14, 10},
                                 (i + 1 == n) ? 18.0 : 10.0);
      MUXC::Grid row;
      MUXC::ColumnDefinition c0;
      c0.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
      MUXC::ColumnDefinition c1;
      c1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
      MUXC::ColumnDefinition c2;
      c2.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
      row.ColumnDefinitions().Append(c0);
      row.ColumnDefinitions().Append(c1);
      row.ColumnDefinitions().Append(c2);

      auto tile = MakePlatformTile(
          item.GetString("symbol", "exclamationmark.triangle.fill"), 28.0, 6.0,
          15.0, kColorWarnBg, kColorWarnAccent);
      MUXC::Grid::SetColumn(tile, 0);

      MUXC::StackPanel txt_col;
      txt_col.VerticalAlignment(MUX::VerticalAlignment::Center);
      txt_col.Margin(MUX::Thickness{12, 0, 12, 0});
      txt_col.Spacing(2.0);
      txt_col.Children().Append(
          MakeText(item.GetString("title"), 14.0, kWeightMedium,
                   Classic().textPrimary));
      auto desc = MakeText(item.GetString("body"), 12.0, kWeightNormal,
                           Classic().textSecondary);
      desc.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
      desc.MaxLines(1);
      txt_col.Children().Append(desc);
      MUXC::Grid::SetColumn(txt_col, 1);

      int64_t idx = static_cast<int64_t>(i);
      auto action_btn = MakeFilledBlueButton(
          item.GetString("action"), 30.0, 0.0, 12.0, kWeightMedium, 12.0, 4.0);
      action_btn.Click([actions, idx](winrt::Windows::Foundation::IInspectable const&,
                             MUX::RoutedEventArgs const&) {
        actions.Send("setup", idx);
      });
      MUXC::Grid::SetColumn(action_btn, 2);

      row.Children().Append(tile);
      row.Children().Append(txt_col);
      row.Children().Append(action_btn);
      card.Child(row);
      col.Children().Append(card);
    }
  }

  // 2. 「本设备」 card.
  if (const MdJsonValue* dev = page.Find("device"); dev && dev->IsObject()) {
    auto card = MakeAssistCard(MUX::Thickness{20, 16, 20, 18}, 18.0);
    MUXC::StackPanel inner;

    // Header row: title + allow switch.
    MUXC::Grid hdr;
    MUXC::ColumnDefinition hc0;
    hc0.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
    MUXC::ColumnDefinition hc1;
    hc1.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
    hdr.ColumnDefinitions().Append(hc0);
    hdr.ColumnDefinitions().Append(hc1);

    auto title =
        MakeText(dev->GetString("title"), 16.0, kWeightSemiBold, Classic().textPrimary);
    MUXC::Grid::SetColumn(title, 0);

    MUXC::StackPanel allow_row;
    allow_row.Orientation(MUXC::Orientation::Horizontal);
    allow_row.VerticalAlignment(MUX::VerticalAlignment::Center);
    allow_row.Spacing(8.0);
    allow_row.Children().Append(
        MakeText(dev->GetString("allow"), 12.0, kWeightNormal, Classic().textSecondary));

    MUXC::ToggleSwitch sw;
    sw.OnContent(winrt::box_value(L""));
    sw.OffContent(winrt::box_value(L""));
    sw.MinWidth(0.0);
    sw.Padding(MUX::Thickness{0, 0, 0, 0});
    sw.VerticalAlignment(MUX::VerticalAlignment::Center);
    const bool service = dev->GetBool("service", true);
    sw.IsOn(service);
    sw.Toggled([actions, service](winrt::Windows::Foundation::IInspectable const& sender,
                                  MUX::RoutedEventArgs const&) {
      auto ts = sender.try_as<MUXC::ToggleSwitch>();
      if (!ts) return;
      const bool requested = ts.IsOn();
      if (actions.revision > 0) {
        if (requested == service) return;
        ts.IsOn(service);
      }
      actions.Send("service", requested);
    });
    allow_row.Children().Append(sw);
    MUXC::Grid::SetColumn(allow_row, 1);

    hdr.Children().Append(title);
    hdr.Children().Append(allow_row);
    inner.Children().Append(hdr);
    inner.Children().Append(MakeDivider(12.0, 0.0, Classic().cardBorder));

    // Two columns: 4* ID | 6* verification code.
    MUXC::Grid cols;
    MUXC::ColumnDefinition cc0;
    cc0.Width(MUX::GridLength{4.0, MUX::GridUnitType::Star});
    MUXC::ColumnDefinition cc1;
    cc1.Width(MUX::GridLength{6.0, MUX::GridUnitType::Star});
    cols.ColumnDefinitions().Append(cc0);
    cols.ColumnDefinitions().Append(cc1);

    // Left: ID column.
    MUXC::StackPanel id_col;
    id_col.Margin(MUX::Thickness{0, 0, 12, 0});
    MUXC::Grid id_lbl_box;
    id_lbl_box.Height(24.0);
    id_lbl_box.Children().Append(MakeText(dev->GetString("idLabel"), 12.0,
                                          kWeightNormal, Classic().textSecondary));
    auto id_val = MakeText(dev->GetString("id"), 24.0, kWeightBold,
                           Classic().textPrimary);
    id_val.Margin(MUX::Thickness{0, 6, 0, 0});
    id_val.IsTextSelectionEnabled(true);
    id_col.Children().Append(id_lbl_box);
    id_col.Children().Append(id_val);
    MUXC::Grid::SetColumn(id_col, 0);

    // Right: verification method + code + actions + caption.
    MUXC::StackPanel code_col;
    MUXC::StackPanel method_row;
    method_row.Orientation(MUXC::Orientation::Horizontal);
    method_row.Height(24.0);
    method_row.VerticalAlignment(MUX::VerticalAlignment::Center);
    method_row.Children().Append(MakeText(dev->GetString("methodLabel"), 12.0,
                                          kWeightNormal, Classic().textSecondary));

    MUXC::Button chip;
    chip.Height(24.0);
    chip.Padding(MUX::Thickness{6, 0, 4, 0});
    chip.CornerRadius(UniformRadius(4.0));
    StyleFlatButton(chip, kColorTransparent, WUI::Color{0x0D, 0, 0, 0},
                    WUI::Color{0x18, 0, 0, 0}, Classic().textPrimary,
                    Classic().textPrimary, Classic().textPrimary);
    MUXC::StackPanel chip_inner;
    chip_inner.Orientation(MUXC::Orientation::Horizontal);
    chip_inner.Spacing(3.0);
    chip_inner.VerticalAlignment(MUX::VerticalAlignment::Center);
    chip_inner.Children().Append(
        MakeText(dev->GetString("method"), 12.0, kWeightMedium, Classic().textPrimary));
    chip_inner.Children().Append(
        MakeIcon("chevron.down", 10.0, Classic().textSecondary));
    chip.Content(chip_inner);

    const MdJsonValue* methods_ptr = dev->Find("methods");
    MdJsonValue methods_copy =
        (methods_ptr && methods_ptr->IsArray()) ? *methods_ptr : MdJsonValue{};
    chip.Click([actions, methods_copy](
                   winrt::Windows::Foundation::IInspectable const& sender,
                   MUX::RoutedEventArgs const&) {
      if (auto anchor = sender.try_as<MUX::FrameworkElement>()) {
        ShowMenuFlyoutAt(
            anchor, methods_copy,
            MUXCP::FlyoutPlacementMode::BottomEdgeAlignedLeft,
            [actions](int64_t choice) { actions.Send("method", choice); });
      }
    });
    method_row.Children().Append(chip);
    code_col.Children().Append(method_row);

    bool shows_temp = dev->GetBool("temp", true);
    MUXC::StackPanel val_row;
    val_row.Orientation(MUXC::Orientation::Horizontal);
    val_row.VerticalAlignment(MUX::VerticalAlignment::Center);
    val_row.Margin(MUX::Thickness{0, 6, 0, 0});

    static constexpr const char* kMaskDots =
        "\xE2\x80\xA2\xE2\x80\xA2\xE2\x80\xA2\xE2\x80\xA2\xE2\x80\xA2\xE2\x80\xA2";

    if (shows_temp) {
      std::string raw_code = dev->GetString("code");
      std::string show_tip = dev->GetString("show");
      std::string hide_tip = dev->GetString("hide");
      MUXC::StackPanel code_tb;
      code_tb.Orientation(MUXC::Orientation::Horizontal);
      FillCodeCells(code_tb, raw_code, g_pages.assist_show_code);
      MUXC::Viewbox code_fit;
      code_fit.Stretch(MUXMedia::Stretch::Uniform);
      code_fit.StretchDirection(MUXC::StretchDirection::DownOnly);
      code_fit.HorizontalAlignment(MUX::HorizontalAlignment::Left);
      code_fit.Child(code_tb);
      MUXC::Grid code_slot;
      code_slot.Width(146.0);
      code_slot.Height(30.0);
      code_slot.Margin(MUX::Thickness{0, 0, 8, 0});
      code_slot.Children().Append(code_fit);
      val_row.Children().Append(code_slot);

      MUXC::Button eye_btn;
      eye_btn.Width(28.0);
      eye_btn.Height(28.0);
      eye_btn.Padding(MUX::Thickness{0, 0, 0, 0});
      eye_btn.CornerRadius(UniformRadius(14.0));
      StyleFlatButton(eye_btn, kColorTransparent, WUI::Color{0x0F, 0, 0, 0},
                      WUI::Color{0x1A, 0, 0, 0}, Classic().textSecondary,
                      Classic().textPrimary, Classic().textPrimary);
      auto eye_icon = MakeIcon(g_pages.assist_show_code ? "eye" : "eye.slash",
                               14.0, Classic().textSecondary);
      eye_btn.Content(eye_icon);
      SetTooltipIfNonEmpty(eye_btn,
                           g_pages.assist_show_code ? hide_tip : show_tip);
      auto weak_code = winrt::make_weak(code_tb);
      auto weak_eye_icon = winrt::make_weak(eye_icon);
      auto weak_eye = winrt::make_weak(eye_btn);
      auto repaint = [weak_code, weak_eye_icon, weak_eye, show_tip, hide_tip](
                         const std::string& code) {
        g_pages.assist_show_code = !g_pages.assist_show_code;
        if (auto tb = weak_code.get()) {
          FillCodeCells(tb, code, g_pages.assist_show_code);
        }
        if (auto ic = weak_eye_icon.get()) {
          ic.Glyph(MdMapSfSymbol(g_pages.assist_show_code ? "eye" : "eye.slash"));
        }
        if (auto b = weak_eye.get()) {
          SetTooltipIfNonEmpty(b, g_pages.assist_show_code ? hide_tip : show_tip);
        }
      };
      if (HasNativeCore()) {
        eye_btn.Click([actions, repaint](winrt::Windows::Foundation::IInspectable const&,
                                        MUX::RoutedEventArgs const&) {
          actions.ToggleCode([actions, repaint] {
            if (!actions.Current()) return;
            if (const auto* device = g_pages.last_page.Find("device")) {
              repaint(device->GetString("code"));
            }
          });
        });
      } else {
        eye_btn.Click([repaint, raw_code](winrt::Windows::Foundation::IInspectable const&,
                                         MUX::RoutedEventArgs const&) {
          repaint(raw_code);
        });
      }
      val_row.Children().Append(eye_btn);

      MUXC::Button gear_btn;
      gear_btn.Width(28.0);
      gear_btn.Height(28.0);
      gear_btn.Padding(MUX::Thickness{0, 0, 0, 0});
      gear_btn.CornerRadius(UniformRadius(14.0));
      StyleFlatButton(gear_btn, kColorTransparent, WUI::Color{0x0F, 0, 0, 0},
                      WUI::Color{0x1A, 0, 0, 0}, Classic().textSecondary,
                      Classic().textPrimary, Classic().textPrimary);
      SetTooltipIfNonEmpty(gear_btn, dev->GetString("codeSettings"));
      gear_btn.Content(MakeIcon("gearshape", 14.0, Classic().textSecondary));
      const MdJsonValue* cm_ptr = dev->Find("codeMenu");
      MdJsonValue cm_copy =
          (cm_ptr && cm_ptr->IsArray()) ? *cm_ptr : MdJsonValue{};
      gear_btn.Click([actions, cm_copy](
                         winrt::Windows::Foundation::IInspectable const& sender,
                         MUX::RoutedEventArgs const&) {
        if (auto anchor = sender.try_as<MUX::FrameworkElement>()) {
          ShowMenuFlyoutAt(
              anchor, cm_copy,
              MUXCP::FlyoutPlacementMode::BottomEdgeAlignedRight,
              [actions](int64_t choice) { actions.Send("codeMenu", choice); });
        }
      });
      val_row.Children().Append(gear_btn);

      // UU Windows #copyWidget: R4, 1px black 15/255 border.
      auto share_btn = MakeGreyButton(dev->GetString("share"), 26.0, 0.0, 12.0,
                                      10.0, true);
      share_btn.Margin(MUX::Thickness{6, 0, 0, 0});
      share_btn.Click([actions](winrt::Windows::Foundation::IInspectable const&,
                         MUX::RoutedEventArgs const&) { actions.Send("share"); });
      val_row.Children().Append(share_btn);
    } else {
      auto code_tb = MakeText(kMaskDots, 24.0, kWeightBold, Classic().textPrimary);
      code_tb.Margin(MUX::Thickness{0, 0, 10, 0});
      val_row.Children().Append(code_tb);

      auto change_btn = MakeGreyButton(dev->GetString("change"), 26.0, 0.0,
                                       12.0, 10.0, true);
      change_btn.Click([actions](winrt::Windows::Foundation::IInspectable const&,
                          MUX::RoutedEventArgs const&) {
        actions.Send("change");
      });
      val_row.Children().Append(change_btn);

      auto copy_btn = MakeGreyButton(dev->GetString("copyId"), 26.0, 0.0, 12.0,
                                     10.0, true);
      copy_btn.Margin(MUX::Thickness{6, 0, 0, 0});
      copy_btn.Click([actions](winrt::Windows::Foundation::IInspectable const&,
                        MUX::RoutedEventArgs const&) {
        actions.Send("copyId");
      });
      val_row.Children().Append(copy_btn);
    }

    code_col.Children().Append(val_row);

    auto cap = MakeText(dev->GetString("caption"), 12.0, kWeightNormal,
                        Classic().textSecondary);
    cap.Margin(MUX::Thickness{0, 4, 0, 0});
    code_col.Children().Append(cap);
    MUXC::Grid::SetColumn(code_col, 1);

    cols.Children().Append(id_col);
    cols.Children().Append(code_col);
    inner.Children().Append(cols);
    card.Child(inner);
    col.Children().Append(card);
  }

  // 3. 「远控伙伴设备」 card.
  if (const MdJsonValue* partner = page.Find("partner");
      partner && partner->IsObject()) {
    auto card = MakeAssistCard(MUX::Thickness{20, 16, 20, 20}, 0.0);
    MUXC::StackPanel inner;

    inner.Children().Append(MakeText(partner->GetString("title"), 16.0,
                                     kWeightSemiBold, Classic().textPrimary));
    auto sub = MakeText(partner->GetString("subtitle"), 12.0, kWeightNormal,
                        Classic().textSecondary);
    sub.Margin(MUX::Thickness{0, 4, 0, 0});
    inner.Children().Append(sub);
    inner.Children().Append(MakeDivider(12.0, 0.0, Classic().cardBorder));

    inner.Children().Append(MakeText(partner->GetString("label"), 12.0,
                                     kWeightNormal, Classic().textSecondary));

    MUXC::StackPanel form_row;
    form_row.Orientation(MUXC::Orientation::Horizontal);
    form_row.Margin(MUX::Thickness{0, 8, 0, 0});
    form_row.Spacing(12.0);
    form_row.VerticalAlignment(MUX::VerticalAlignment::Center);

    auto input = AssistPartnerInput();
    input.Background(Brush(Classic().surface));
    input.Width(220.0);
    input.Height(34.0);
    input.FontSize(14.0);
    input.Foreground(Brush(Classic().textPrimary));
    input.BorderBrush(Brush(Classic().fieldBorder));
    input.CornerRadius(UniformRadius(4.0));
    input.Padding(MUX::Thickness{10, 5, 10, 5});
    input.PlaceholderText(Utf8ToWide(partner->GetString("placeholder")));

    auto conn_btn = MakeFilledBlueButton(
        partner->GetString("connect"), 34.0, 96.0, 14.0, kWeightNormal, 16.0,
        4.0);
    conn_btn.Click([actions](winrt::Windows::Foundation::IInspectable const&,
                      MUX::RoutedEventArgs const&) {
      SubmitAssistPartnerConnect(actions);
    });
    g_pages.assist_connect_btn = conn_btn;
    UpdateAssistConnectEnabled();

    form_row.Children().Append(input);
    form_row.Children().Append(conn_btn);
    inner.Children().Append(form_row);

    card.Child(inner);
    col.Children().Append(card);
  }

  wrapper.Children().Append(col);
  return wrapper;
}

MUXCP::ToggleButton BuildGalleryServiceSwitch(const MdJsonValue& device,
                                             const AssistPageActions& actions) {
  MUXCP::ToggleButton toggle;
  toggle.Width(48);
  toggle.Height(28);
  toggle.MinWidth(0);
  toggle.MinHeight(0);
  std::wstring switch_xaml = LR"(
    <ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
                     xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
                     TargetType="ToggleButton">
      <Grid x:Name="Track" Background="#FFA9B1AA" CornerRadius="14" Padding="3">
        <VisualStateManager.VisualStateGroups>
          <VisualStateGroup x:Name="CheckStates">
            <VisualState x:Name="Unchecked"/>
            <VisualState x:Name="Checked">
              <VisualState.Setters>
                <Setter Target="Track.Background" Value="#FF16825D"/>
                <Setter Target="Knob.HorizontalAlignment" Value="Right"/>
              </VisualState.Setters>
            </VisualState>
          </VisualStateGroup>
        </VisualStateManager.VisualStateGroups>
        <Border x:Name="Knob" Width="22" Height="22" CornerRadius="11"
                Background="White" HorizontalAlignment="Left"/>
      </Grid>
    </ControlTemplate>)";
  if (IsDeviceGalleryDark()) {
    switch_xaml.replace(switch_xaml.find(L"#FFA9B1AA"), 9, L"#FF4A524E");
    switch_xaml.replace(switch_xaml.find(L"#FF16825D"), 9, L"#FF2FA678");
    switch_xaml.replace(switch_xaml.find(L"Background=\"White\""), 18, L"Background=\"#FF1D2220\"");
  }
  toggle.Template(MUXM::XamlReader::Load(switch_xaml).as<MUXC::ControlTemplate>());
  const bool service = device.GetBool("service");
  toggle.IsChecked(winrt::Windows::Foundation::IReference<bool>(service));
  MUX::Automation::AutomationProperties::SetName(toggle, Utf8ToWide(device.GetString("allow")));
  const auto changed = [actions, service](auto const& sender, auto const&) {
    auto control = sender.template as<MUXCP::ToggleButton>();
    const auto requested = control.IsChecked();
    if (!requested || requested.Value() == service) return;
    control.IsChecked(winrt::Windows::Foundation::IReference<bool>(service));
    if (GalleryPageCanAct(actions.generation)) actions.Send("service", !service);
  };
  toggle.Checked(changed);
  toggle.Unchecked(changed);
  return toggle;
}

MUXC::Border BuildGalleryAssistLocal(const MdJsonValue& device,
                                     const AssistPageActions& actions, bool chinese) {
  const auto& colors = GalleryColors();
  MUXC::StackPanel content;
  MUXC::Grid heading;
  heading.MinHeight(28);
  auto title = MakeText(chinese ? "让别人连我" : "Let others connect to me",
                        20, kWeightBold, colors.ink);
  title.Margin(MUX::Thickness{0, 0, 56, 0});
  title.VerticalAlignment(MUX::VerticalAlignment::Center);
  title.TextWrapping(MUX::TextWrapping::Wrap);
  heading.Children().Append(title);
  auto service = BuildGalleryServiceSwitch(device, actions);
  service.HorizontalAlignment(MUX::HorizontalAlignment::Right);
  heading.Children().Append(service);
  content.Children().Append(heading);

  const bool temp = device.GetBool("temp");
  const auto id = device.GetString("id");
  const auto code = temp ? device.GetString("code") : std::string{};
  const bool on = device.GetBool("service");
  auto status = MakeText(
      on ? (chinese ? "允许他人远程协助已开启。" : "Remote assistance is on.")
         : (chinese ? "远程协助已关闭。" : "Remote assistance is off."),
      14, kWeightNormal, colors.muted);
  status.Margin(MUX::Thickness{0, 20, 0, 20});
  status.MinHeight(19);
  status.TextWrapping(MUX::TextWrapping::Wrap);
  content.Children().Append(status);

  MUXC::Grid credentials;
  credentials.ColumnSpacing(20);
  MUXC::ColumnDefinition identity_column;
  identity_column.Width({3, MUX::GridUnitType::Star});
  credentials.ColumnDefinitions().Append(identity_column);
  MUXC::ColumnDefinition code_column;
  code_column.Width({7, MUX::GridUnitType::Star});
  credentials.ColumnDefinitions().Append(code_column);
  MUXC::StackPanel identity;
  identity.Children().Append(MakeText(chinese ? "设备 ID" : "Device ID",
                                      13, kWeightNormal, GalleryRgb(0x3e5a4d)));
  auto id_text = MakeText(id.empty() ? "—" : GalleryDeviceId(id),
                          30, kWeightBold, colors.ink);
  id_text.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  id_text.IsTextSelectionEnabled(true);
  identity.Children().Append(id_text);
  credentials.Children().Append(identity);

  if (temp) {
    MUXC::StackPanel verification;
    verification.Children().Append(MakeText(chinese ? "验证码" : "Verification code",
                                            13, kWeightNormal, GalleryRgb(0x3e5a4d)));
    MUXC::StackPanel value_row;
    value_row.Orientation(MUXC::Orientation::Horizontal);
    value_row.Spacing(8);
    auto value = MakeText("", 30, kWeightBold, colors.ink);
    auto eye_bg = colors.card;
    eye_bg.A = 179;
    auto eye = MakeGalleryButton("", 32, eye_bg);
    eye.Width(32);
    eye.Padding(MUX::Thickness{0, 0, 0, 0});
    eye.IsEnabled(!code.empty());
    auto icon = MakeIcon("eye", 15, colors.green);
    eye.Content(icon);
    auto paint = [text = winrt::make_weak(value), button = winrt::make_weak(eye),
                  glyph = winrt::make_weak(icon), show = device.GetString("show"),
                  hide = device.GetString("hide")](std::string_view live_code) {
      const bool visible = g_pages.assist_show_code;
      if (auto target = text.get()) {
        const auto wide = Utf8ToWide(live_code);
        target.Text(wide.empty() ? std::wstring(L"—")
                                 : visible ? wide : std::wstring(wide.size(), L'•'));
      }
      if (auto control = button.get()) SetGalleryButtonLabel(control, visible ? hide : show);
      if (auto symbol = glyph.get()) symbol.Glyph(MdMapSfSymbol(visible ? "eye" : "eye.slash"));
    };
    paint(code);
    eye.Click([actions, paint](auto const&, auto const&) {
      if (!GalleryPageCanAct(actions.generation)) return;
      actions.ToggleCode([actions, paint] {
        if (!GalleryPageCanAct(actions.generation) || !actions.Current()) return;
        if (const auto* live = g_pages.last_page.Find("device")) {
          g_pages.assist_show_code = !g_pages.assist_show_code;
          paint(live->GetString("code"));
        }
      });
    });
    value_row.Children().Append(value);
    value_row.Children().Append(eye);
    verification.Children().Append(value_row);
    MUXC::Grid::SetColumn(verification, 1);
    credentials.Children().Append(verification);
  }
  MUXC::Border panel;
  panel.MinHeight(99);
  panel.CornerRadius(UniformRadius(12));
  panel.Padding(MUX::Thickness{20, 20, 20, 20});
  panel.Background(Brush(colors.mint));
  panel.Child(credentials);
  content.Children().Append(panel);

  auto footer = GalleryFooter();
  footer.Padding(MUX::Thickness{});
  footer.Height(40);
  footer.Margin(MUX::Thickness{0, 20, 0, 0});
  auto copy = MakeGalleryPrimaryButton(
      temp ? (chinese ? "复制 ID 和验证码" : "Copy ID and code")
           : device.GetString("copyId"), 40);
  copy.Padding(MUX::Thickness{20, 0, 20, 0});
  copy.IsEnabled(!id.empty() && (!temp || !code.empty()));
  copy.Click([actions, temp](auto const&, auto const&) {
    if (GalleryPageCanAct(actions.generation)) actions.Send(temp ? "share" : "copyId");
  });
  footer.Children().Append(copy);
  auto caption = MakeText(device.GetString("caption"), 13, kWeightNormal, colors.muted);
  caption.TextWrapping(MUX::TextWrapping::Wrap);
  MUXC::Grid::SetColumn(caption, 1);
  footer.Children().Append(caption);

  MUXC::MenuFlyout menu;
  if (const auto* methods = device.Find("methods"); methods && methods->IsArray()) {
    MUXC::MenuFlyoutSubItem method;
    method.Text(Utf8ToWide(device.GetString("method")));
    PopulateMenuItems(method.Items(), *methods, [actions](int64_t choice) {
      if (GalleryPageCanAct(actions.generation)) actions.Send("method", choice);
    });
    menu.Items().Append(method);
  }
  if (temp) {
    if (const auto* refresh = device.Find("codeMenu")) {
      PopulateMenuItems(menu.Items(), *refresh, [actions](int64_t choice) {
        if (GalleryPageCanAct(actions.generation)) actions.Send("codeMenu", choice);
      });
    }
  } else {
    MUXC::MenuFlyoutItem change;
    change.Text(Utf8ToWide(device.GetString("change")));
    change.Click([actions](auto const&, auto const&) {
      if (GalleryPageCanAct(actions.generation)) actions.Send("change");
    });
    menu.Items().Append(change);
  }
  auto settings = MakeGalleryButton("", 32, kColorTransparent);
  settings.Width(32);
  settings.Padding(MUX::Thickness{});
  settings.Content(MakeIcon("gearshape", 15, colors.muted));
  SetGalleryButtonLabel(settings, device.GetString("codeSettings"));
  settings.Flyout(menu);
  MUXC::Grid::SetColumn(settings, 2);
  footer.Children().Append(settings);
  content.Children().Append(footer);

  auto card = GalleryCard(content);
  card.Padding(MUX::Thickness{25, 25, 25, 25});
  return card;
}

MUXC::Border BuildGalleryAssistPartner(const MdJsonValue& partner,
                                       const AssistPageActions& actions, bool chinese) {
  const auto& colors = GalleryColors();
  MUXC::StackPanel content;
  auto title = MakeText(chinese ? "连接别人的电脑" : "Connect to another computer",
                        20, kWeightBold, colors.ink);
  title.MinHeight(24);
  title.TextWrapping(MUX::TextWrapping::Wrap);
  content.Children().Append(title);
  const auto label = chinese ? "对方的设备 ID" : "Their device ID";
  auto field_label = MakeText(label, 14, kWeightNormal, colors.muted);
  field_label.MinHeight(19);
  field_label.Margin(MUX::Thickness{0, 14, 0, 14});
  content.Children().Append(field_label);

  auto input = AssistPartnerInput();
  input.ClearValue(MUX::FrameworkElement::WidthProperty());
  input.Height(46);
  input.FontSize(16);
  ApplyGalleryTextBoxPalette(input);
  input.CornerRadius(UniformRadius(10));
  input.Padding(MUX::Thickness{16, 0, 12, 0});
  input.PlaceholderText(Utf8ToWide(partner.GetString("placeholder")));
  MUX::Automation::AutomationProperties::SetName(input, Utf8ToWide(label));
  content.Children().Append(input);

  auto connect = MakeGalleryPrimaryButton(partner.GetString("connect"), 44);
  connect.Resources().Insert(winrt::box_value(L"ButtonForegroundDisabled"), Brush(colors.weak));
  connect.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
  connect.Margin(MUX::Thickness{0, 14, 0, 14});
  connect.Click([actions](auto const&, auto const&) { SubmitAssistPartnerConnect(actions); });
  g_pages.assist_connect_btn = connect;
  UpdateAssistConnectEnabled();
  content.Children().Append(connect);
  auto hint = MakeText(chinese ? "连接时再输入对方给你的验证码。"
                               : "Enter the other person's verification code when prompted.",
                       13, kWeightNormal, colors.muted);
  hint.TextWrapping(MUX::TextWrapping::Wrap);
  content.Children().Append(hint);

  auto card = GalleryCard(content);
  card.Padding(MUX::Thickness{25, 25, 25, 25});
  return card;
}

MUX::UIElement BuildGalleryAssistPage(const MdJsonValue& page) {
  const auto* device = page.Find("device");
  const auto* partner = page.Find("partner");
  if (!device || !device->IsObject() || !partner || !partner->IsObject()) {
    return BuildAssistPage(page);
  }
  const AssistPageActions actions(page);
  const bool chinese = IsDeviceGalleryChinese();
  const auto& colors = GalleryColors();
  MUXC::StackPanel page_body;
  page_body.Padding(MUX::Thickness{40, 12, 40, 28});
  page_body.Spacing(16);
  if (const auto* setup = page.Find("setup"); setup && setup->IsArray()) {
    for (size_t i = 0; i < setup->array_val.size(); ++i) {
      const auto& item = setup->array_val[i];
      if (!item.IsObject()) continue;
      MUXC::StackPanel warning;
      warning.Padding(MUX::Thickness{16, 8, 16, 8});
      warning.Spacing(8);
      warning.Children().Append(MakeText(item.GetString("title"), 16,
                                          kWeightSemiBold, colors.ink));
      auto description = MakeText(item.GetString("body"), 14, kWeightNormal, colors.muted);
      description.TextWrapping(MUX::TextWrapping::Wrap);
      warning.Children().Append(description);
      auto action = MakeGalleryButton(item.GetString("action"), 32, colors.surface);
      action.Click([actions, index = static_cast<int64_t>(i)](auto const&, auto const&) {
        if (GalleryPageCanAct(actions.generation)) actions.Send("setup", index);
      });
      warning.Children().Append(action);
      page_body.Children().Append(GalleryCard(warning));
    }
  }
  MUXC::Grid body;
  body.ColumnSpacing(20);
  body.RowSpacing(20);
  for (double weight : {38.0, 21.0}) {
    MUXC::ColumnDefinition col;
    col.Width({weight, MUX::GridUnitType::Star});
    body.ColumnDefinitions().Append(col);
    body.RowDefinitions().Append(MUXC::RowDefinition{});
  }
  for (const auto& row : body.RowDefinitions()) {
    row.Height({1, MUX::GridUnitType::Auto});
  }
  auto local = BuildGalleryAssistLocal(*device, actions, chinese);
  auto remote = BuildGalleryAssistPartner(*partner, actions, chinese);
  local.VerticalAlignment(MUX::VerticalAlignment::Top);
  remote.VerticalAlignment(MUX::VerticalAlignment::Top);
  MUXC::Grid::SetColumn(remote, 1);
  body.Children().Append(local);
  body.Children().Append(remote);
  body.SizeChanged([local, remote](auto const&, const MUX::SizeChangedEventArgs& args) {
    const bool narrow = args.NewSize().Width < 700;
    MUXC::Grid::SetColumnSpan(local, narrow ? 2 : 1);
    MUXC::Grid::SetColumnSpan(remote, narrow ? 2 : 1);
    MUXC::Grid::SetColumn(remote, narrow ? 0 : 1);
    MUXC::Grid::SetRow(remote, narrow ? 1 : 0);
  });
  page_body.Children().Append(body);
  return page_body;
}

MUX::UIElement BuildBootstrapLockPage(const MdJsonValue& page) {
  MUXC::Grid cover;
  cover.Background(Brush(kStatusSurface));
  MUX::Data::Binding viewport;
  viewport.Source(g_pages.root);
  viewport.Path(MUX::PropertyPath(L"ActualHeight"));
  cover.SetBinding(MUX::FrameworkElement::MinHeightProperty(), viewport);

  MUXC::StackPanel content;
  content.MaxWidth(420);
  content.Margin({24, 24, 24, 24});
  content.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  content.VerticalAlignment(MUX::VerticalAlignment::Center);
  content.Spacing(12);

  auto icon = MakeStatusIcon(page.GetString("symbol", "lock"), 64);
  icon.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  content.Children().Append(icon);
  auto title = MakeControlledText(page.GetString("title"), 22, kWeightSemiBold,
                                  kControlledInk, true);
  title.TextAlignment(MUX::TextAlignment::Center);
  content.Children().Append(title);
  auto description = MakeControlledText(page.GetString("desc"), 13, kWeightNormal,
                                        kControlledMuted, true);
  description.TextAlignment(MUX::TextAlignment::Center);
  content.Children().Append(description);

  const bool busy = page.GetBool("busy");
  MUXC::PasswordBox pin{nullptr};
  auto unlock = MakeControlledButton(page.GetString("unlock"), ControlledButtonKind::Accent);
  unlock.Width(280);
  unlock.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  unlock.IsEnabled(!busy && !page.GetBool("pinRequired"));

  auto submit = [generation = g_pages.generation](const MUXC::PasswordBox& input) {
    if (generation == g_pages.generation && !IsShellBlocked() &&
        IsWindowVisible(GetHostHwnd())) {
      if (input) {
        const auto value = input.Password();
        if (value.empty()) return;
        input.Password(L"");
        EmitPageEventString("unlock", WideToUtf8(value));
      } else {
        EmitPageEvent("unlock");
      }
    }
  };
  if (page.GetBool("pinRequired")) {
    pin = MUXC::PasswordBox();
    StyleStatusPassword(pin);
    pin.Width(280);
    pin.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    pin.PasswordRevealMode(MUXC::PasswordRevealMode::Hidden);
    pin.IsEnabled(!busy);
    const auto hint = Utf8ToWide(page.GetString("pinLabel"));
    pin.PlaceholderText(hint);
    MUX::Automation::AutomationProperties::SetName(pin, hint);
    pin.Loaded([](const winrt::Windows::Foundation::IInspectable& sender,
                   const MUX::RoutedEventArgs&) {
      if (GetForegroundWindow() == GetHostHwnd() && !IsShellBlocked()) {
        sender.as<MUXC::PasswordBox>().Focus(MUX::FocusState::Programmatic);
      }
    });
    pin.PasswordChanged([button = winrt::make_weak(unlock), busy](auto const& sender, auto const&) {
      if (auto current = button.get()) {
        current.IsEnabled(!busy && !sender.template as<MUXC::PasswordBox>().Password().empty());
      }
    });
    pin.KeyDown([submit](const winrt::Windows::Foundation::IInspectable& sender,
                         const MUXI::KeyRoutedEventArgs& args) {
      if (args.Key() == winrt::Windows::System::VirtualKey::Enter) {
        args.Handled(true);
        submit(sender.as<MUXC::PasswordBox>());
      }
    });
    content.Children().Append(pin);
  }
  unlock.Click([pin, submit](auto const&, auto const&) { submit(pin); });
  content.Children().Append(unlock);
  if (const auto error = page.GetString("error"); !error.empty()) {
    auto label = MakeControlledText(error, 12, kWeightNormal, kStatusRed, true);
    label.TextAlignment(MUX::TextAlignment::Center);
    content.Children().Append(label);
  }
  cover.Children().Append(content);
  return cover;
}

// ---------------------------------------------------------------------------
// Page 5: Account (我的 / 个人中心)
// ---------------------------------------------------------------------------

MUX::UIElement BuildAccountPage(const MdJsonValue& page) {
  MUXC::Grid wrapper;
  wrapper.Padding(MUX::Thickness{36, 24, 36, 28});

  MUXC::StackPanel col;
  col.MaxWidth(680.0);
  col.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);

  // 1. Profile header card.
  MUXC::Border header_card;
  header_card.Background(Brush(Classic().cardBg));
  header_card.BorderBrush(Brush(Classic().cardBorder));
  header_card.BorderThickness(MUX::Thickness{1, 1, 1, 1});
  header_card.CornerRadius(UniformRadius(6.0));
  header_card.Padding(MUX::Thickness{18, 16, 16, 16});
  header_card.Margin(MUX::Thickness{0, 0, 0, 22});

  MUXC::Grid hrow;
  MUXC::ColumnDefinition hc0;
  hc0.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
  MUXC::ColumnDefinition hc1;
  hc1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  MUXC::ColumnDefinition hc2;
  hc2.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
  hrow.ColumnDefinitions().Append(hc0);
  hrow.ColumnDefinitions().Append(hc1);
  hrow.ColumnDefinitions().Append(hc2);

  // 56x56 round avatar with hover camera overlay / busy spinner.
  bool busy = page.GetBool("busy", false);
  std::string avatar_key = page.GetString("avatar");
  auto avatar_bmp = FindCachedImage(avatar_key);
  if (!avatar_bmp && !avatar_key.empty() && !page.GetBool("nativeCoreAccount")) {
    avatar_bmp = FindCachedImage("avatar");
  }

  MUXC::Button avatar_btn;
  avatar_btn.Width(56.0);
  avatar_btn.Height(56.0);
  avatar_btn.Padding(MUX::Thickness{0, 0, 0, 0});
  avatar_btn.CornerRadius(UniformRadius(28.0));
  avatar_btn.IsEnabled(!busy);
  StyleFlatButton(avatar_btn, kColorTransparent, kColorTransparent,
                  kColorTransparent, kColorWhite, kColorWhite, kColorWhite);
  SetTooltipIfNonEmpty(avatar_btn, page.GetString("avatarTip"));

  MUXC::Grid av_grid;
  av_grid.Width(56.0);
  av_grid.Height(56.0);
  if (avatar_bmp) {
    MUXS::Ellipse face;
    face.Width(56.0);
    face.Height(56.0);
    MUXMedia::ImageBrush img_brush;
    img_brush.ImageSource(avatar_bmp);
    img_brush.Stretch(MUXMedia::Stretch::UniformToFill);
    face.Fill(img_brush);
    face.Stroke(Brush(WUI::Color{0x10, 0, 0, 0}));
    face.StrokeThickness(0.5);
    av_grid.Children().Append(face);
  } else {
    MUXS::Ellipse circle;
    circle.Width(56.0);
    circle.Height(56.0);
    MUXMedia::LinearGradientBrush grad;
    grad.StartPoint(winrt::Windows::Foundation::Point{0.0f, 0.0f});
    grad.EndPoint(winrt::Windows::Foundation::Point{1.0f, 1.0f});
    MUXMedia::GradientStop s0;
    s0.Offset(0.0);
    s0.Color(kColorBannerEnd);
    MUXMedia::GradientStop s1;
    s1.Offset(1.0);
    s1.Color(kColorBannerStart);
    grad.GradientStops().Append(s0);
    grad.GradientStops().Append(s1);
    circle.Fill(grad);
    av_grid.Children().Append(circle);

    auto letter = MakeText(page.GetString("initial", "?"), 23.0, kWeightSemiBold,
                           kColorWhite);
    letter.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    av_grid.Children().Append(letter);
  }

  MUXC::Grid overlay;
  overlay.Width(56.0);
  overlay.Height(56.0);
  overlay.Opacity(busy ? 1.0 : 0.0);
  MUXS::Ellipse ov_bg;
  ov_bg.Width(56.0);
  ov_bg.Height(56.0);
  ov_bg.Fill(Brush(WUI::Color{0x6B, 0x00, 0x00, 0x00}));
  overlay.Children().Append(ov_bg);
  if (busy) {
    MUXC::ProgressRing ring;
    ring.Width(20.0);
    ring.Height(20.0);
    ring.IsActive(true);
    ring.IsIndeterminate(true);
    ring.Foreground(Brush(kColorWhite));
    ring.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    ring.VerticalAlignment(MUX::VerticalAlignment::Center);
    overlay.Children().Append(ring);
  } else {
    MUXC::StackPanel cam_col;
    cam_col.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    cam_col.VerticalAlignment(MUX::VerticalAlignment::Center);
    cam_col.Spacing(1.0);
    cam_col.Children().Append(MakeIcon("camera", 14.0, kColorWhite));
    auto chg = MakeText(page.GetString("avatarChange"), 10.5, kWeightMedium,
                        kColorWhite);
    chg.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    cam_col.Children().Append(chg);
    overlay.Children().Append(cam_col);
  }
  av_grid.Children().Append(overlay);
  avatar_btn.Content(av_grid);

  if (!busy) {
    auto weak_overlay = winrt::make_weak(overlay);
    avatar_btn.PointerEntered([weak_overlay](
                                  winrt::Windows::Foundation::IInspectable const&,
                                  MUXI::PointerRoutedEventArgs const&) {
      if (auto ov = weak_overlay.get()) ov.Opacity(1.0);
    });
    avatar_btn.PointerExited([weak_overlay](
                                 winrt::Windows::Foundation::IInspectable const&,
                                 MUXI::PointerRoutedEventArgs const&) {
      if (auto ov = weak_overlay.get()) ov.Opacity(0.0);
    });
    const MdJsonValue* av_menu = page.Find("avatarMenu");
    MdJsonValue av_menu_copy =
        (av_menu && av_menu->IsArray()) ? *av_menu : MdJsonValue{};
    avatar_btn.Click([av_menu_copy](
                         winrt::Windows::Foundation::IInspectable const& sender,
                         MUX::RoutedEventArgs const&) {
      if (av_menu_copy.IsArray() && !av_menu_copy.array_val.empty()) {
        if (auto anchor = sender.try_as<MUX::FrameworkElement>()) {
          ShowMenuFlyoutAt(
              anchor, av_menu_copy,
              MUXCP::FlyoutPlacementMode::BottomEdgeAlignedLeft,
              [](int64_t choice) { EmitPageEventInt("avatar", choice); });
          return;
        }
      }
      EmitPageEventInt("avatar", 0);
    });
  }
  MUXC::Grid::SetColumn(avatar_btn, 0);

  // Center: nickname + handle/email (+ optional retry link).
  MUXC::StackPanel info_col;
  info_col.VerticalAlignment(MUX::VerticalAlignment::Center);
  info_col.Margin(MUX::Thickness{14, 0, 12, 0});
  info_col.Spacing(3.0);

  MUXC::Button name_btn;
  name_btn.HorizontalAlignment(MUX::HorizontalAlignment::Left);
  name_btn.Padding(MUX::Thickness{0, 0, 4, 0});
  StyleFlatButton(name_btn, kColorTransparent, kColorTransparent,
                  kColorTransparent, Classic().textPrimary, Classic().textPrimary,
                  Classic().textPrimary);
  SetTooltipIfNonEmpty(name_btn, page.GetString("nameTip"));

  MUXC::StackPanel name_row;
  name_row.Orientation(MUXC::Orientation::Horizontal);
  name_row.Spacing(6.0);
  auto name_tb = MakeText(page.GetString("name"), 16.0, kWeightSemiBold,
                          Classic().textPrimary);
  name_tb.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  auto pencil = MakeIcon("pencil", 13.0, Classic().textMuted);
  pencil.Opacity(0.45);
  name_row.Children().Append(name_tb);
  name_row.Children().Append(pencil);
  name_btn.Content(name_row);
  auto weak_pencil = winrt::make_weak(pencil);
  name_btn.PointerEntered([weak_pencil](winrt::Windows::Foundation::IInspectable const&,
                                        MUXI::PointerRoutedEventArgs const&) {
    if (auto p = weak_pencil.get()) {
      p.Foreground(Brush(kColorAccent));
      p.Opacity(1.0);
    }
  });
  name_btn.PointerExited([weak_pencil](winrt::Windows::Foundation::IInspectable const&,
                                       MUXI::PointerRoutedEventArgs const&) {
    if (auto p = weak_pencil.get()) {
      p.Foreground(Brush(Classic().textMuted));
      p.Opacity(0.45);
    }
  });
  name_btn.Click([](winrt::Windows::Foundation::IInspectable const&,
                    MUX::RoutedEventArgs const&) { EmitPageEvent("nickname"); });
  info_col.Children().Append(name_btn);

  MUXC::StackPanel handle_row;
  handle_row.Orientation(MUXC::Orientation::Horizontal);
  handle_row.VerticalAlignment(MUX::VerticalAlignment::Center);
  auto handle_tb = MakeText(page.GetString("handle"), 12.0, kWeightNormal,
                            Classic().textSecondary);
  handle_tb.IsTextSelectionEnabled(true);
  handle_row.Children().Append(handle_tb);

  std::string retry_text = page.GetString("retry");
  if (!retry_text.empty()) {
    MUXC::Button retry_btn;
    retry_btn.Padding(MUX::Thickness{2, 0, 2, 0});
    StyleFlatButton(retry_btn, kColorTransparent, kColorTransparent,
                    kColorTransparent, kColorAccent, kColorAccentHover,
                    kColorAccentPressed);
    retry_btn.Content(MakeText(retry_text, 12.0, kWeightNormal, kColorAccent));
    retry_btn.Click([](winrt::Windows::Foundation::IInspectable const&,
                       MUX::RoutedEventArgs const&) { EmitPageEvent("retry"); });
    handle_row.Children().Append(retry_btn);
  }
  info_col.Children().Append(handle_row);
  MUXC::Grid::SetColumn(info_col, 1);

  // Right: Sign out pill button (white -> soft red on hover).
  MUXC::Button signout_btn;
  signout_btn.Height(30.0);
  signout_btn.Padding(MUX::Thickness{14, 0, 14, 0});
  signout_btn.CornerRadius(UniformRadius(15.0));
  signout_btn.VerticalAlignment(MUX::VerticalAlignment::Center);
  signout_btn.FontFamily(UiFont());
  signout_btn.FontSize(12.5);
  signout_btn.FontWeight(kWeightMedium);
  StyleBorderedButton(signout_btn, Classic().surface, Classic().signOutHoverBg,
                      Classic().signOutHoverBg, Classic().surface, Classic().textSecondary,
                      kColorDanger, kColorDanger, Classic().textMuted,
                      Classic().cardBorder, Classic().signOutHoverBorder,
                      Classic().signOutHoverBorder, 1.0);
  signout_btn.Content(
      winrt::box_value(winrt::hstring(Utf8ToWide(page.GetString("signOut")))));
  signout_btn.Click([](winrt::Windows::Foundation::IInspectable const&,
                       MUX::RoutedEventArgs const&) { EmitPageEvent("signOut"); });
  MUXC::Grid::SetColumn(signout_btn, 2);

  hrow.Children().Append(avatar_btn);
  hrow.Children().Append(info_col);
  hrow.Children().Append(signout_btn);
  header_card.Child(hrow);
  col.Children().Append(header_card);

  // 2. Grouped sections (账号安全, 我的设备).
  if (const MdJsonValue* sections = page.Find("sections");
      sections && sections->IsArray()) {
    for (const auto& sec : sections->array_val) {
      if (!sec.IsObject()) {
        continue;
      }
      MUXC::StackPanel sec_box;
      sec_box.Margin(MUX::Thickness{0, 0, 0, 22});

      MUXC::Grid sec_hdr;
      sec_hdr.Margin(MUX::Thickness{4, 0, 4, 8});
      MUXC::ColumnDefinition sh0;
      sh0.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
      MUXC::ColumnDefinition sh1;
      sh1.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
      sec_hdr.ColumnDefinitions().Append(sh0);
      sec_hdr.ColumnDefinitions().Append(sh1);

      auto stitle = MakeText(sec.GetString("title"), 13.0, kWeightSemiBold,
                             Classic().textSecondary);
      MUXC::Grid::SetColumn(stitle, 0);
      sec_hdr.Children().Append(stitle);

      std::string trailing = sec.GetString("trailing");
      if (!trailing.empty()) {
        auto trail_tb = MakeText(trailing, 12.0, kWeightNormal, Classic().textMuted);
        MUXC::Grid::SetColumn(trail_tb, 1);
        sec_hdr.Children().Append(trail_tb);
      }
      sec_box.Children().Append(sec_hdr);

      MUXC::Border scard;
      scard.Background(Brush(Classic().cardBg));
      scard.BorderBrush(Brush(Classic().cardBorder));
      scard.BorderThickness(MUX::Thickness{1, 1, 1, 1});
      scard.CornerRadius(UniformRadius(6.0));

      MUXC::StackPanel srows;
      const MdJsonValue* rows = sec.Find("rows");
      bool has_rows = rows && rows->IsArray() && !rows->array_val.empty();
      if (!has_rows) {
        std::string empty = sec.GetString("empty");
        if (!empty.empty()) {
          auto etb = MakeText(empty, 12.0, kWeightNormal, Classic().textSecondary);
          etb.Margin(MUX::Thickness{16, 16, 16, 16});
          srows.Children().Append(etb);
        }
      } else {
        for (size_t i = 0; i < rows->array_val.size(); ++i) {
          const auto& r = rows->array_val[i];
          if (!r.IsObject()) {
            continue;
          }
          if (i > 0) {
            srows.Children().Append(MakeDivider(0.0, 56.0, Classic().divider));
          }

          std::string row_id = r.GetString("id");
          if (!row_id.empty()) {
            // Clickable link row (e.g. 修改密码 -> 网页账号中心).
            MUXC::Button btn;
            btn.MinHeight(54.0);
            btn.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
            btn.HorizontalContentAlignment(MUX::HorizontalAlignment::Stretch);
            btn.Padding(MUX::Thickness{14, 9, 14, 9});
            btn.CornerRadius(UniformRadius(0.0));
            StyleFlatButton(btn, kColorTransparent, Classic().cardHover,
                            Classic().hover, Classic().textPrimary, Classic().textPrimary,
                            Classic().textPrimary);

            MUXC::Grid rg;
            MUXC::ColumnDefinition rc0;
            rc0.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
            MUXC::ColumnDefinition rc1;
            rc1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
            MUXC::ColumnDefinition rc2;
            rc2.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
            rg.ColumnDefinitions().Append(rc0);
            rg.ColumnDefinitions().Append(rc1);
            rg.ColumnDefinitions().Append(rc2);

            auto tile = MakePlatformTile(r.GetString("symbol", "lock"), 28.0,
                                         7.0, 15.0, Classic().accentSoft,
                                         kColorAccent);
            MUXC::Grid::SetColumn(tile, 0);

            auto lbl = MakeText(r.GetString("label"), 14.0, kWeightMedium,
                                Classic().textPrimary);
            lbl.Margin(MUX::Thickness{14, 0, 12, 0});
            MUXC::Grid::SetColumn(lbl, 1);

            MUXC::StackPanel right_row;
            right_row.Orientation(MUXC::Orientation::Horizontal);
            right_row.Spacing(4.0);
            right_row.VerticalAlignment(MUX::VerticalAlignment::Center);
            auto val_tb = MakeText(r.GetString("value"), 12.5, kWeightNormal,
                                   Classic().textMuted);
            auto arr_icon = MakeIcon("arrow.up.right", 12.0, Classic().textMuted);
            right_row.Children().Append(val_tb);
            right_row.Children().Append(arr_icon);
            MUXC::Grid::SetColumn(right_row, 2);

            rg.Children().Append(tile);
            rg.Children().Append(lbl);
            rg.Children().Append(right_row);
            btn.Content(rg);

            auto weak_val = winrt::make_weak(val_tb);
            auto weak_arr = winrt::make_weak(arr_icon);
            btn.PointerEntered([weak_val, weak_arr](
                                   winrt::Windows::Foundation::IInspectable const&,
                                   MUXI::PointerRoutedEventArgs const&) {
              if (auto v = weak_val.get()) v.Foreground(Brush(kColorAccent));
              if (auto a = weak_arr.get()) a.Foreground(Brush(kColorAccent));
            });
            btn.PointerExited([weak_val, weak_arr](
                                  winrt::Windows::Foundation::IInspectable const&,
                                  MUXI::PointerRoutedEventArgs const&) {
              if (auto v = weak_val.get()) v.Foreground(Brush(Classic().textMuted));
              if (auto a = weak_arr.get()) a.Foreground(Brush(Classic().textMuted));
            });
            btn.Click([row_id](winrt::Windows::Foundation::IInspectable const&,
                               MUX::RoutedEventArgs const&) {
              EmitPageEventString("row", row_id);
            });
            srows.Children().Append(btn);
          } else {
            // Account device row.
            bool online = r.GetBool("online", false);
            MUXC::Grid rg;
            rg.MinHeight(56.0);
            rg.Padding(MUX::Thickness{14, 9, 14, 9});
            MUXC::ColumnDefinition rc0;
            rc0.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
            MUXC::ColumnDefinition rc1;
            rc1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
            MUXC::ColumnDefinition rc2;
            rc2.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
            rg.ColumnDefinitions().Append(rc0);
            rg.ColumnDefinitions().Append(rc1);
            rg.ColumnDefinitions().Append(rc2);

            auto tile = MakePlatformTile(
                r.GetString("symbol", "desktopcomputer"), 28.0, 7.0, 15.0,
                online ? Classic().accentSoft : Classic().offlineChipBg,
                online ? kColorAccent : kColorOfflineTile);
            MUXC::Grid::SetColumn(tile, 0);

            MUXC::StackPanel mid;
            mid.VerticalAlignment(MUX::VerticalAlignment::Center);
            mid.Margin(MUX::Thickness{14, 0, 12, 0});
            mid.Spacing(2.0);

            MUXC::Grid top_line;
            top_line.HorizontalAlignment(MUX::HorizontalAlignment::Left);
            MUXC::ColumnDefinition tlc0;
            tlc0.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
            MUXC::ColumnDefinition tlc1;
            tlc1.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
            top_line.ColumnDefinitions().Append(tlc0);
            top_line.ColumnDefinitions().Append(tlc1);
            auto lbl = MakeText(r.GetString("label"), 14.0, kWeightMedium,
                                Classic().textPrimary);
            lbl.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
            lbl.MaxLines(1);
            MUXC::Grid::SetColumn(lbl, 0);
            top_line.Children().Append(lbl);
            std::string tag = r.GetString("tag");
            if (!tag.empty()) {
              MUXC::Border tbox;
              tbox.CornerRadius(UniformRadius(4.0));
              tbox.Background(Brush(Classic().accentSoft));
              tbox.Padding(MUX::Thickness{5, 1, 5, 1});
              tbox.Margin(MUX::Thickness{6, 0, 0, 0});
              tbox.VerticalAlignment(MUX::VerticalAlignment::Center);
              tbox.Child(MakeText(tag, 10.5, kWeightNormal, kColorAccent));
              MUXC::Grid::SetColumn(tbox, 1);
              top_line.Children().Append(tbox);
            }
            mid.Children().Append(top_line);
            mid.Children().Append(MakeText(r.GetString("detail"), 12.0,
                                           kWeightNormal, Classic().textMuted));
            MUXC::Grid::SetColumn(mid, 1);

            MUXC::Border chip;
            chip.Height(22.0);
            chip.CornerRadius(UniformRadius(11.0));
            chip.Padding(MUX::Thickness{8, 0, 8, 0});
            chip.Background(
                Brush(online ? Classic().onlineChipBg : Classic().offlineChipBg));
            chip.VerticalAlignment(MUX::VerticalAlignment::Center);
            MUXC::StackPanel crow;
            crow.Orientation(MUXC::Orientation::Horizontal);
            crow.Spacing(5.0);
            crow.VerticalAlignment(MUX::VerticalAlignment::Center);
            MUXS::Ellipse dot;
            dot.Width(6.0);
            dot.Height(6.0);
            dot.Fill(Brush(online ? kColorOnline : kColorOfflineDot));
            dot.VerticalAlignment(MUX::VerticalAlignment::Center);
            crow.Children().Append(dot);
            crow.Children().Append(MakeText(
                r.GetString("status"), 11.5, kWeightMedium,
                online ? kColorOnlineChipText : Classic().textMuted));
            chip.Child(crow);
            MUXC::Grid::SetColumn(chip, 2);

            rg.Children().Append(tile);
            rg.Children().Append(mid);
            rg.Children().Append(chip);
            srows.Children().Append(rg);
          }
        }
      }

      scard.Child(srows);
      sec_box.Children().Append(scard);
      col.Children().Append(sec_box);
    }
  }

  wrapper.Children().Append(col);
  return wrapper;
}

#include "md_port_forward_page.h"

void RebuildCurrentPage(bool reset_scroll) {
  if (!g_pages.content_host) {
    return;
  }
  ++g_pages.generation;
  StopClickTimer();
  StopSessionClock();
  g_pages.gallery_sessions = nullptr;
  g_pages.gallery_outgoing.clear();

  g_pages.device_card = nullptr;
  const auto* page = &g_pages.last_page;
  if (!page->IsObject()) {
    if (g_pages.current_kind == "portForward") {
      g_pages.root.Background(Brush(Classic().contentBg));
    }
    g_pages.port_forward_draft = {};
    ResetAssistPartnerBox();
    g_pages.content_host.Children().Clear();
    g_pages.current_kind.clear();
    return;
  }

  std::string kind = page->GetString("kind");
  const bool gallery = IsDeviceGalleryPage(kind) && IsDeviceGalleryActive();
  if (kind != "portForward") g_pages.port_forward_draft = {};
  bool had_focus = false;
  if (kind == "assist") {
    if (g_pages.assist_partner_box) {
      had_focus = (g_pages.assist_partner_box.FocusState() !=
                   MUX::FocusState::Unfocused);
      DetachAssistPartnerBox();
      if (g_pages.gallery_rendered && !gallery) {
        const auto text = g_pages.assist_partner_box.Text();
        ResetAssistPartnerBox();
        AssistPartnerInput().Text(text);
      }
    }
  } else {
    ResetAssistPartnerBox();
  }

  g_pages.content_host.Children().Clear();
  g_pages.current_kind = kind;
  g_pages.gallery_rendered = gallery;
  g_pages.gallery_chinese = IsDeviceGalleryChinese();
  g_pages.root.Background(Brush(g_pages.gallery_rendered ? GalleryColors().background
                                                        : Classic().contentBg));

  MUX::UIElement built{nullptr};
  if (kind == "allDevices") {
    built = g_pages.gallery_rendered ? BuildAllDevicesGallery(*page)
                                     : BuildAllDevicesPage(*page);
  } else if (kind == "favorites") {
    built = g_pages.gallery_rendered ? BuildGalleryFavoritesPage(*page)
                                     : BuildFavoritesPage(*page);
  } else if (kind == "device") {
    built = BuildDevicePage(*page, &g_pages.last_device_bar);
  } else if (kind == "assist") {
    built = g_pages.gallery_rendered ? BuildGalleryAssistPage(*page)
                                     : BuildAssistPage(*page);
  } else if (kind == "account") {
    built = BuildAccountPage(*page);
  } else if (kind == "portForward") {
    built = BuildPortForwardPage(*page);
  } else if (kind == "lock") {
    built = BuildBootstrapLockPage(*page);
  }

  if (built) {
    if (kind != "portForward" && kind != "lock") {
      if (auto theme_root = built.try_as<MUX::FrameworkElement>()) {
        const auto generation = g_pages.generation;
        RegisterAppearanceRoot(theme_root, [generation](bool) {
          if (generation == g_pages.generation && g_pages.root) {
            RebuildCurrentPage(false);
          }
        });
      }
    }
    g_pages.content_host.Children().Append(built);
  }
  if (reset_scroll && g_pages.scroll) {
    try {
      g_pages.scroll.ChangeView(
          nullptr, winrt::Windows::Foundation::IReference<double>(0.0), nullptr,
          true);
    } catch (...) {
    }
  }
  if (kind == "assist" && had_focus && g_pages.assist_partner_box) {
    try {
      g_pages.assist_partner_box.Focus(MUX::FocusState::Programmatic);
    } catch (...) {
    }
  }
  StartSessionClockIfNeeded();
}

void ClearAssistCode() {
  if (g_pages.current_kind != "assist" ||
      (!HasNativeCore() && !g_pages.last_page.GetBool("bootstrapAssist"))) return;
  auto device = g_pages.last_page.object_val.find("device");
  if (device == g_pages.last_page.object_val.end()) return;
  auto code = device->second.object_val.find("code");
  if (code == device->second.object_val.end() || code->second.string_val.empty()) return;
  code->second.string_val = std::string{};
  RebuildCurrentPage(false);
}

// ---------------------------------------------------------------------------
// Expanded incoming being-controlled overlay (本机被控中)
// ---------------------------------------------------------------------------

constexpr double kIncomingZoomScale = 0.96;
constexpr int kIncomingAnimDurationMs = 240;

bool ClientAnimationsEnabled() {
  BOOL enabled = TRUE;
  if (SystemParametersInfoW(SPI_GETCLIENTAREAANIMATION, 0, &enabled, 0)) {
    return enabled != FALSE;
  }
  return true;
}

void StopIncomingAnimation() {
  ++g_pages.incoming_anim_token;
  g_pages.incoming_anim_revoker.revoke();
  if (g_pages.incoming_anim) {
    try {
      g_pages.incoming_anim.Stop();
    } catch (...) {
    }
    g_pages.incoming_anim = nullptr;
  }
}

MUXMedia::LinearGradientBrush MakeIncomingGradient(WUI::Color start,
                                                   WUI::Color end,
                                                   float x0,
                                                   float y0,
                                                   float x1,
                                                   float y1) {
  MUXMedia::LinearGradientBrush grad;
  grad.StartPoint(winrt::Windows::Foundation::Point{x0, y0});
  grad.EndPoint(winrt::Windows::Foundation::Point{x1, y1});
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

MUXC::Button MakeIncomingPillButton(std::string_view label,
                                    WUI::Color normal_bg,
                                    WUI::Color hover_bg,
                                    WUI::Color pressed_bg,
                                    double min_width,
                                    bool enabled) {
  // UU Windows controlled/disconnect_btn: height 28, min-width 80, radius 4.
  MUXC::Button btn;
  btn.Height(28.0);
  if (min_width > 0.0) {
    btn.MinWidth(min_width);
  }
  btn.Padding(MUX::Thickness{10, 0, 10, 0});
  btn.CornerRadius(UniformRadius(4.0));
  btn.FontFamily(UiFont());
  btn.FontSize(12.5);
  btn.FontWeight(kWeightMedium);
  btn.VerticalAlignment(MUX::VerticalAlignment::Center);
  btn.Content(winrt::box_value(Utf8ToWide(label)));
  btn.IsEnabled(enabled);

  auto fg = enabled ? kColorTextPrimary : kColorTextMuted;
  StyleFlatButton(btn, normal_bg, hover_bg, pressed_bg, fg, fg, fg);
  auto res = btn.Resources();
  res.Insert(winrt::box_value(L"ButtonBackgroundDisabled"), Brush(normal_bg));
  res.Insert(winrt::box_value(L"ButtonForegroundDisabled"),
             Brush(kColorTextMuted));
  res.Insert(winrt::box_value(L"ButtonBorderBrushDisabled"),
             Brush(kColorTransparent));
  return btn;
}

void UpdateIncomingPillStyle(MUXC::Button const& btn,
                             WUI::Color normal_bg,
                             WUI::Color hover_bg,
                             WUI::Color pressed_bg,
                             bool enabled) {
  btn.IsEnabled(enabled);
  auto fg = enabled ? kColorTextPrimary : kColorTextMuted;
  StyleFlatButton(btn, normal_bg, hover_bg, pressed_bg, fg, fg, fg);
  auto res = btn.Resources();
  res.Insert(winrt::box_value(L"ButtonBackgroundDisabled"), Brush(normal_bg));
  res.Insert(winrt::box_value(L"ButtonForegroundDisabled"),
             Brush(kColorTextMuted));
  res.Insert(winrt::box_value(L"ButtonBorderBrushDisabled"),
             Brush(kColorTransparent));
}

void EmitIncomingAction(int64_t revision, bool rust, std::string_view id,
                        const int64_t* value = nullptr) {
  const auto& state = g_pages.incoming_last_structure;
  if (state.GetBool("bootstrapIncoming")) {
    if (g_pages.incoming_expanded && revision == state.GetInt("nativeCoreInputRevision")) {
      SendBootstrapIncomingAction(revision, id, value);
    }
  } else if (revision > 0) {
    SendNativeCoreIncomingAction(revision, rust, id, value);
  } else if (value) {
    EmitPageEventInt(id, *value);
  } else {
    EmitPageEvent(id);
  }
}

void EmitIncomingHeroAction(int64_t revision, std::string_view id) {
  const auto& state = g_pages.incoming_last_structure;
  if (revision != state.GetInt("nativeCoreInputRevision") ||
      (revision > 0 && !g_pages.incoming_expanded)) return;
  EmitIncomingAction(revision, state.GetInt("nativeCoreRevision") == revision, id);
}

void BuildIncomingHeroActions(const MUXC::Grid& hero_grid, int64_t revision) {
  // UU Windows controlled_collapse_{normal,hover,clicked}.svg: 32x32, radius 4.
  MUXC::Button collapse_btn;
  collapse_btn.Width(32.0);
  collapse_btn.Height(32.0);
  collapse_btn.Padding(MUX::Thickness{0, 0, 0, 0});
  collapse_btn.CornerRadius(UniformRadius(4.0));
  collapse_btn.HorizontalAlignment(MUX::HorizontalAlignment::Right);
  collapse_btn.VerticalAlignment(MUX::VerticalAlignment::Top);
  collapse_btn.Margin(MUX::Thickness{0, 10, 12, 0});
  StyleFlatButton(collapse_btn, kColorTransparent,
                  WUI::Color{0x1A, 0xFF, 0xFF, 0xFF},
                  WUI::Color{0x08, 0x00, 0x00, 0x00}, kColorWhite, kColorWhite,
                  kColorWhite);
  collapse_btn.Content(
      MakeIcon("arrow.down.right.and.arrow.up.left", 14.0, kColorWhite));
  g_pages.incoming_collapse_revoker = collapse_btn.Click(
      winrt::auto_revoke,
      [revision](winrt::Windows::Foundation::IInspectable const&,
                 MUX::RoutedEventArgs const&) { EmitIncomingHeroAction(revision, "collapse"); });

  auto disconnect_all_btn = MakeIncomingPillButton(
      "", kColorWhite, kColorIncomingPillWhiteHover,
      kColorIncomingPillWhitePressed, 88.0, true);
  disconnect_all_btn.HorizontalAlignment(MUX::HorizontalAlignment::Right);
  disconnect_all_btn.VerticalAlignment(MUX::VerticalAlignment::Bottom);
  disconnect_all_btn.Margin(MUX::Thickness{0, 0, 32, 34});
  disconnect_all_btn.Visibility(MUX::Visibility::Collapsed);
  g_pages.incoming_disconnect_all_revoker = disconnect_all_btn.Click(
      winrt::auto_revoke,
      [revision](winrt::Windows::Foundation::IInspectable const&,
                 MUX::RoutedEventArgs const&) {
        if (!g_pages.incoming_busy_cached) {
          EmitIncomingHeroAction(revision, "disconnectAll");
        }
      });

  auto children = hero_grid.Children();
  const auto put = [&](MUXC::Button& current, const MUXC::Button& next) {
    uint32_t index = 0;
    if (current && children.IndexOf(current, index)) {
      children.SetAt(index, next);
    } else {
      children.Append(next);
    }
    current = next;
  };
  put(g_pages.incoming_collapse_btn, collapse_btn);
  put(g_pages.incoming_disconnect_all_btn, disconnect_all_btn);
}

void BuildIncomingDetailsActions(const MUXC::Grid& header,
                                 const MUXC::Grid& footer, int64_t revision) {
  auto collapse = MakeControlledButton("", ControlledButtonKind::Neutral);
  collapse.MinWidth(0);
  collapse.Padding({8, 0, 8, 0});
  collapse.FontSize(12);
  collapse.FontWeight(kWeightNormal);
  StyleFlatButton(collapse, kColorTransparent, kControlledRule, kControlledRule,
                  kControlledMuted, kControlledInk, kControlledInk);
  MUXC::Grid::SetColumn(collapse, 1);
  if (g_pages.incoming_collapse_btn) header.Children().RemoveAtEnd();
  header.Children().Append(collapse);
  g_pages.incoming_collapse_revoker = collapse.Click(
      winrt::auto_revoke, [revision](auto const&, auto const&) {
        EmitIncomingHeroAction(revision, "collapse");
      });
  g_pages.incoming_collapse_btn = collapse;

  auto disconnect_all = MakeControlledButton("", ControlledButtonKind::Danger);
  disconnect_all.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
  disconnect_all.Margin({16, 12, 16, 16});
  disconnect_all.Visibility(MUX::Visibility::Collapsed);
  footer.Children().Clear();
  footer.Children().Append(disconnect_all);
  g_pages.incoming_disconnect_all_revoker = disconnect_all.Click(
      winrt::auto_revoke, [revision](auto const&, auto const&) {
        if (!g_pages.incoming_busy_cached) {
          EmitIncomingHeroAction(revision, "disconnectAll");
        }
      });
  g_pages.incoming_disconnect_all_btn = disconnect_all;
}

void EnsureIncomingOverlayBuilt(int64_t revision) {
  if (g_pages.incoming_panel || !g_pages.incoming_host) {
    return;
  }

  g_pages.incoming_scale = MUXMedia::ScaleTransform();
  g_pages.incoming_scale.ScaleX(kIncomingZoomScale);
  g_pages.incoming_scale.ScaleY(kIncomingZoomScale);
  g_pages.incoming_host.RenderTransformOrigin(
      winrt::Windows::Foundation::Point{0.5f, g_pages.incoming_compact ? 0.0f : 0.5f});
  g_pages.incoming_host.RenderTransform(g_pages.incoming_scale);
  g_pages.incoming_host.Opacity(0.0);

  if (g_pages.incoming_compact) {
    auto view = BuildIncomingDetails();
    BuildIncomingDetailsActions(view.header, view.footer, revision);
    g_pages.incoming_host.Background(nullptr);
    g_pages.incoming_host.Children().Append(view.panel);
    g_pages.incoming_panel = view.panel;
    g_pages.incoming_title_text = view.count;
    g_pages.incoming_scroll = view.scroll;
    g_pages.incoming_list_host = view.rows;
    return;
  }
  g_pages.incoming_host.Background(Brush(kColorContentBg));

  // Inset bordered white panel over the page area.
  MUXC::Border panel;
  panel.Margin(MUX::Thickness{5, 5, 5, 5});
  panel.Background(Brush(kColorWhite));
  panel.BorderBrush(Brush(kColorCardBorder));
  panel.BorderThickness(MUX::Thickness{1, 1, 1, 1});
  panel.CornerRadius(UniformRadius(6.0));

  MUXC::Grid panel_grid;
  MUXC::RowDefinition r_hero;
  r_hero.Height(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
  MUXC::RowDefinition r_body;
  r_body.Height(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  panel_grid.RowDefinitions().Append(r_hero);
  panel_grid.RowDefinitions().Append(r_body);

  // Hero: 140px high, horizontal #318AFF -> #4D9AFF gradient (UU Windows 4.50).
  MUXC::Border hero_border;
  hero_border.Height(140.0);
  hero_border.CornerRadius(MUX::CornerRadius{6.0, 6.0, 0.0, 0.0});
  hero_border.Background(MakeIncomingGradient(
      kColorControlledStart, kColorControlledEnd, 0.0f, 0.5f, 1.0f, 0.5f));
  MUXC::Grid::SetRow(hero_border, 0);

  MUXC::Grid hero_grid;

  // Faint watermark on bottom-right (UU controlled_decorate.svg white 0.15).
  MUXC::FontIcon watermark;
  watermark.FontFamily(IconFont());
  watermark.Glyph(MdMapSfSymbol("display"));
  watermark.FontSize(112.0);
  watermark.Foreground(Brush(WUI::Color{0x24, 0xFF, 0xFF, 0xFF}));
  watermark.HorizontalAlignment(MUX::HorizontalAlignment::Right);
  watermark.VerticalAlignment(MUX::VerticalAlignment::Bottom);
  watermark.Margin(MUX::Thickness{0, 0, 44, -22});
  watermark.IsHitTestVisible(false);
  hero_grid.Children().Append(watermark);

  MUXC::StackPanel title_col;
  title_col.VerticalAlignment(MUX::VerticalAlignment::Center);
  title_col.Spacing(8.0);
  title_col.Margin(MUX::Thickness{32, 0, 152, 0});

  auto title = MakeText("", 24.0, kWeightBold, kColorWhite);
  title.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  title.MaxLines(1);
  MUXD::Typography::SetNumeralAlignment(title,
                                        MUX::FontNumeralAlignment::Tabular);

  auto subtitle =
      MakeText("", 14.0, kWeightMedium, WUI::Color{0xF2, 0xFF, 0xFF, 0xFF});
  subtitle.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  subtitle.MaxLines(1);

  title_col.Children().Append(title);
  title_col.Children().Append(subtitle);
  hero_grid.Children().Append(title_col);
  BuildIncomingHeroActions(hero_grid, revision);

  hero_border.Child(hero_grid);
  panel_grid.Children().Append(hero_border);

  MUXC::ScrollViewer body_scroll;
  body_scroll.VerticalScrollBarVisibility(MUXC::ScrollBarVisibility::Auto);
  body_scroll.HorizontalScrollBarVisibility(
      MUXC::ScrollBarVisibility::Disabled);
  MUXC::Grid::SetRow(body_scroll, 1);

  MUXC::StackPanel list_host;
  list_host.Padding(MUX::Thickness{32, 22, 32, 24});
  body_scroll.Content(list_host);
  panel_grid.Children().Append(body_scroll);

  panel.Child(panel_grid);
  g_pages.incoming_host.Children().Clear();
  g_pages.incoming_host.Children().Append(panel);

  g_pages.incoming_panel = panel;
  g_pages.incoming_title_text = title;
  g_pages.incoming_subtitle_text = subtitle;
  g_pages.incoming_scroll = body_scroll;
  g_pages.incoming_list_host = list_host;
}

MdJsonValue BuildIncomingStructureKey(const MdJsonValue& full) {
  MdJsonValue key;
  key.type = MdJsonValue::Type::kObject;
  auto copy_field = [&](std::string_view name) {
    if (const MdJsonValue* v = full.Find(name)) {
      key.object_val[std::string(name)] = *v;
    }
  };
  copy_field("heading");
  copy_field("notice");
  copy_field("busy");
  copy_field("nativeCoreInputRevision");
  copy_field("nativeCoreRevision");
  copy_field("bootstrapIncoming");
  if (const MdJsonValue* sessions = full.Find("sessions");
      sessions && sessions->IsArray()) {
    MdJsonValue arr;
    arr.type = MdJsonValue::Type::kArray;
    arr.array_val.reserve(sessions->array_val.size());
    for (const auto& row : sessions->array_val) {
      if (!row.IsObject()) continue;
      MdJsonValue stripped = row;
      stripped.object_val.erase("duration");
      arr.array_val.push_back(std::move(stripped));
    }
    key.object_val["sessions"] = std::move(arr);
  }
  return key;
}

MUX::UIElement BuildIncomingSessionCard(const MdJsonValue& row, bool busy,
                                       int64_t revision, bool rust) {
  const bool compact = g_pages.incoming_compact;
  // 82px grey card (#F7F8FA bg, 1px #EDEFF2 border, radius 6).
  MUXC::Border card;
  card.Height(compact ? 61.0 : 82.0);
  if (!compact) card.Margin(MUX::Thickness{0, 0, 0, 10});
  card.Padding(MUX::Thickness{16, 0, 16, 0});
  if (compact) {
    card.BorderBrush(Brush(kControlledRule));
    card.BorderThickness(MUX::Thickness{0, 0, 0, 1});
  } else {
    card.Background(Brush(kColorFavRowBg));
    card.BorderBrush(Brush(kColorIncomingCardBorder));
    card.BorderThickness(MUX::Thickness{1, 1, 1, 1});
    card.CornerRadius(UniformRadius(6.0));
  }

  MUXC::Grid grid;
  MUXC::ColumnDefinition c0;
  c0.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
  MUXC::ColumnDefinition c1;
  c1.Width(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  MUXC::ColumnDefinition c2;
  c2.Width(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
  grid.ColumnDefinitions().Append(c0);
  grid.ColumnDefinitions().Append(c1);
  grid.ColumnDefinitions().Append(c2);

  // 40x40 blue gradient platform tile.
  MUXC::Border tile;
  tile.Width(40.0);
  tile.Height(compact ? 28.0 : 40.0);
  tile.CornerRadius(UniformRadius(compact ? 6.0 : 8.0));
  if (compact) {
    tile.Background(Brush(WUI::Color{255, 0x3c, 0x6e, 0x5a}));
  } else {
    tile.Background(MakeIncomingGradient(
        kColorControlledEnd, kColorControlledStart, 0.0f, 0.0f, 1.0f, 1.0f));
  }
  tile.VerticalAlignment(MUX::VerticalAlignment::Center);
  if (!compact) {
    tile.Child(MakeIcon(row.GetString("symbol", "desktopcomputer"), 20.0, kColorWhite));
  }
  MUXC::Grid::SetColumn(tile, 0);

  MUXC::StackPanel info_col;
  info_col.VerticalAlignment(MUX::VerticalAlignment::Center);
  info_col.Spacing(compact ? 2.0 : 5.0);
  info_col.Margin(MUX::Thickness{12, 0, 12, 0});

  auto name = MakeText(row.GetString("title"), compact ? 13.0 : 14.0,
                       compact ? kWeightSemiBold : kWeightMedium,
                       compact ? kControlledInk : kColorTextPrimary);
  name.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  name.MaxLines(1);

  MUXC::StackPanel meta_row;
  meta_row.Orientation(MUXC::Orientation::Horizontal);
  meta_row.VerticalAlignment(MUX::VerticalAlignment::Center);

  auto kind_txt = MakeText(row.GetString("kind"), 12.0, kWeightNormal,
                           compact ? kControlledMuted : kColorTextSecondary);

  MUXC::Border sep;
  sep.Width(1.0);
  sep.Height(10.0);
  sep.Background(Brush(kColorIncomingSep));
  sep.VerticalAlignment(MUX::VerticalAlignment::Center);
  sep.Margin(MUX::Thickness{8, 0, 8, 0});

  int64_t session_id = row.GetInt("id", -1);
  std::string id_key = std::to_string(session_id);
  std::string dur_str = row.GetString("duration");
  if (auto it = g_pages.incoming_timer_durations.find(id_key);
      it != g_pages.incoming_timer_durations.end() && !it->second.empty()) {
    dur_str = it->second;
  }
  auto duration_txt =
      MakeText(dur_str, 12.0, kWeightNormal, compact ? kControlledMuted : kColorTextSecondary);
  duration_txt.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  duration_txt.MaxLines(1);
  MUXD::Typography::SetNumeralAlignment(duration_txt,
                                        MUX::FontNumeralAlignment::Tabular);
  g_pages.incoming_duration_labels.push_back(
      IncomingDurationRef{id_key, duration_txt, dur_str});

  meta_row.Children().Append(kind_txt);
  if (compact) {
    meta_row.Children().Append(MakeText(" · ", 12, kWeightNormal, kControlledMuted));
  } else {
    meta_row.Children().Append(sep);
  }
  meta_row.Children().Append(duration_txt);

  info_col.Children().Append(name);
  info_col.Children().Append(meta_row);
  MUXC::Grid::SetColumn(info_col, 1);

  grid.Children().Append(tile);
  grid.Children().Append(info_col);

  std::string disc_label = row.GetString("disconnect");
  const MdJsonValue* id_val = row.Find("id");
  if (!disc_label.empty() && id_val && id_val->IsNumber()) {
    auto pill = compact
        ? MakeControlledButton(disc_label, ControlledButtonKind::DangerSoft)
        : MakeIncomingPillButton(
            disc_label, kColorIncomingPillGrey, kColorIncomingPillGreyHover,
            kColorIncomingPillGreyPressed, 80.0, !busy);
    if (compact) pill.IsEnabled(!busy);
    if (!busy) {
      pill.Click([session_id, revision, rust](winrt::Windows::Foundation::IInspectable const&,
                                             MUX::RoutedEventArgs const&) {
        EmitIncomingAction(revision, rust, "disconnect", &session_id);
      });
    }
    MUXC::Grid::SetColumn(pill, 2);
    grid.Children().Append(pill);
  } else {
    std::string trailing = row.GetString("trailing");
    if (!trailing.empty()) {
      auto hint = MakeText(trailing, 12.0, kWeightNormal, kColorTextMuted);
      hint.VerticalAlignment(MUX::VerticalAlignment::Center);
      hint.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
      hint.MaxLines(1);
      MUXC::Grid::SetColumn(hint, 2);
      grid.Children().Append(hint);
    }
  }

  card.Child(grid);
  return card;
}

void UpdateIncomingOverlayContent(const MdJsonValue& full) {
  const auto revision = full.GetInt("nativeCoreInputRevision");
  const bool compact = IsDeviceGalleryActive() && g_pages.gallery_rendered;
  if (compact != g_pages.incoming_compact) {
    StopIncomingAnimation();
    g_pages.incoming_host.Children().Clear();
    g_pages.incoming_panel = nullptr;
    g_pages.incoming_collapse_btn = nullptr;
    g_pages.incoming_disconnect_all_btn = nullptr;
    g_pages.incoming_subtitle_text = nullptr;
    g_pages.incoming_last_structure.Clear();
    g_pages.incoming_title_cached.clear();
    g_pages.incoming_subtitle_cached.clear();
    g_pages.incoming_collapse_tip_cached.clear();
    g_pages.incoming_disconnect_all_cached.clear();
    g_pages.incoming_compact = compact;
  }
  if (g_pages.incoming_panel &&
      revision != g_pages.incoming_last_structure.GetInt("nativeCoreInputRevision")) {
    // A held button must keep the revision of the controls it was pressed on.
    const auto header = g_pages.incoming_collapse_btn.Parent().as<MUXC::Grid>();
    if (compact) {
      BuildIncomingDetailsActions(
          header, g_pages.incoming_disconnect_all_btn.Parent().as<MUXC::Grid>(), revision);
    } else {
      BuildIncomingHeroActions(header, revision);
    }
    g_pages.incoming_collapse_tip_cached.clear();
    g_pages.incoming_disconnect_all_cached.clear();
  }
  EnsureIncomingOverlayBuilt(revision);
  if (!g_pages.incoming_panel || !g_pages.incoming_list_host) {
    return;
  }

  g_pages.incoming_timer_durations.clear();

  std::string title = full.GetString(compact ? "subtitle" : "title");
  if (title != g_pages.incoming_title_cached && g_pages.incoming_title_text) {
    g_pages.incoming_title_text.Text(Utf8ToWide(title));
    g_pages.incoming_title_cached = title;
  }
  std::string subtitle = full.GetString("subtitle");
  if (subtitle != g_pages.incoming_subtitle_cached &&
      g_pages.incoming_subtitle_text) {
    g_pages.incoming_subtitle_text.Text(Utf8ToWide(subtitle));
    g_pages.incoming_subtitle_cached = subtitle;
  }
  std::string collapse_tip = full.GetString("collapse");
  if (collapse_tip != g_pages.incoming_collapse_tip_cached &&
      g_pages.incoming_collapse_btn) {
    SetTooltipIfNonEmpty(g_pages.incoming_collapse_btn, collapse_tip);
    if (compact) {
      g_pages.incoming_collapse_btn.Content(winrt::box_value(Utf8ToWide(collapse_tip)));
    }
    g_pages.incoming_collapse_tip_cached = collapse_tip;
  }

  bool busy = full.GetBool("busy", false);
  std::string disc_all = full.GetString("disconnectAll");
  if (g_pages.incoming_disconnect_all_btn) {
    if (disc_all.empty()) {
      g_pages.incoming_disconnect_all_btn.Visibility(MUX::Visibility::Collapsed);
    } else {
      if (disc_all != g_pages.incoming_disconnect_all_cached) {
        g_pages.incoming_disconnect_all_btn.Content(
            winrt::box_value(Utf8ToWide(disc_all)));
      }
      if (disc_all != g_pages.incoming_disconnect_all_cached ||
          busy != g_pages.incoming_busy_cached ||
          g_pages.incoming_disconnect_all_btn.Visibility() !=
              MUX::Visibility::Visible) {
        if (compact) {
          g_pages.incoming_disconnect_all_btn.IsEnabled(!busy);
        } else {
          UpdateIncomingPillStyle(g_pages.incoming_disconnect_all_btn,
                                  kColorWhite, kColorIncomingPillWhiteHover,
                                  kColorIncomingPillWhitePressed, !busy);
        }
      }
      g_pages.incoming_disconnect_all_btn.Visibility(MUX::Visibility::Visible);
    }
    g_pages.incoming_disconnect_all_cached = disc_all;
    g_pages.incoming_busy_cached = busy;
  }

  MdJsonValue structure = BuildIncomingStructureKey(full);
  const MdJsonValue* sessions = full.Find("sessions");
  size_t session_count = 0;
  if (sessions && sessions->IsArray()) {
    for (const auto& r : sessions->array_val) {
      if (r.IsObject()) ++session_count;
    }
  }

  if (structure == g_pages.incoming_last_structure &&
      g_pages.incoming_duration_labels.size() == session_count) {
    if (sessions && sessions->IsArray()) {
      size_t idx = 0;
      for (const auto& r : sessions->array_val) {
        if (!r.IsObject() || idx >= g_pages.incoming_duration_labels.size()) {
          continue;
        }
        auto& entry = g_pages.incoming_duration_labels[idx++];
        std::string next = r.GetString("duration");
        if (entry.label && next != entry.cached_text) {
          entry.label.Text(Utf8ToWide(next));
          entry.cached_text = std::move(next);
        }
      }
    }
    return;
  }

  g_pages.incoming_last_structure = std::move(structure);
  g_pages.incoming_duration_labels.clear();
  auto children = g_pages.incoming_list_host.Children();
  children.Clear();

  std::string heading = full.GetString("heading");
  if (!compact && !heading.empty()) {
    auto h = MakeText(heading, 14.0, kWeightSemiBold, kColorTextPrimary);
    h.Margin(MUX::Thickness{0, 0, 0, 12});
    children.Append(h);
  }
  std::string notice = full.GetString("notice");
  if (!notice.empty()) {
    auto n = MakeText(notice, 12.0, kWeightNormal, kColorTextSecondary);
    n.TextWrapping(MUX::TextWrapping::Wrap);
    n.Margin(compact ? MUX::Thickness{16, 0, 16, 8}
                     : MUX::Thickness{0, 0, 0, 12});
    children.Append(n);
  }
  if (sessions && sessions->IsArray()) {
    const bool rust = revision > 0 && full.GetInt("nativeCoreRevision") == revision;
    for (const auto& r : sessions->array_val) {
      if (!r.IsObject()) continue;
      children.Append(BuildIncomingSessionCard(r, busy, revision, rust));
    }
  }
}

void SettleIncomingOverlay(bool expanded) {
  if (!g_pages.incoming_host || g_pages.incoming_expanded != expanded) {
    return;
  }
  g_pages.incoming_host.Opacity(expanded ? 1.0 : 0.0);
  if (g_pages.incoming_scale) {
    g_pages.incoming_scale.ScaleX(expanded ? 1.0 : kIncomingZoomScale);
    g_pages.incoming_scale.ScaleY(expanded ? 1.0 : kIncomingZoomScale);
  }
  if (expanded) {
    if (g_pages.scroll) {
      g_pages.scroll.Visibility(g_pages.incoming_compact ? MUX::Visibility::Visible
                                                        : MUX::Visibility::Collapsed);
    }
  } else {
    g_pages.incoming_host.Visibility(MUX::Visibility::Collapsed);
    if (g_pages.scroll) {
      g_pages.scroll.Visibility(MUX::Visibility::Visible);
    }
  }
}

void TransitionIncomingOverlay(bool expanded, bool animated) {
  if (!g_pages.incoming_host) {
    return;
  }

  double from_opacity = expanded ? 0.0 : 1.0;
  double from_scale = expanded ? kIncomingZoomScale : 1.0;
  if (g_pages.incoming_anim) {
    auto elapsed_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                          std::chrono::steady_clock::now() -
                          g_pages.incoming_anim_start)
                          .count();
    double t = std::clamp(
        static_cast<double>(elapsed_ms) / kIncomingAnimDurationMs, 0.0, 1.0);
    double eased = g_pages.incoming_anim_expanding
                       ? (1.0 - std::pow(1.0 - t, 3.0))
                       : (t < 0.5 ? 4.0 * t * t * t
                                  : 1.0 - std::pow(-2.0 * t + 2.0, 3.0) / 2.0);
    from_opacity = g_pages.incoming_anim_from_opacity +
                   (g_pages.incoming_anim_to_opacity -
                    g_pages.incoming_anim_from_opacity) *
                       eased;
    from_scale =
        g_pages.incoming_anim_from_scale +
        (g_pages.incoming_anim_to_scale - g_pages.incoming_anim_from_scale) *
            eased;
  } else if (g_pages.incoming_host.Visibility() == MUX::Visibility::Visible) {
    from_opacity = std::clamp(g_pages.incoming_host.Opacity(), 0.0, 1.0);
    from_scale = g_pages.incoming_scale
                     ? std::clamp(g_pages.incoming_scale.ScaleX(),
                                  kIncomingZoomScale, 1.0)
                     : (from_opacity <= 0.01 ? kIncomingZoomScale : 1.0);
  }

  StopIncomingAnimation();

  g_pages.incoming_host.IsHitTestVisible(expanded);
  if (g_pages.scroll) {
    g_pages.scroll.IsHitTestVisible(!expanded || !g_pages.incoming_compact);
  }
  if (expanded) {
    g_pages.incoming_host.Visibility(MUX::Visibility::Visible);
    if (g_pages.incoming_scroll) {
      try {
        g_pages.incoming_scroll.ChangeView(
            nullptr, winrt::Windows::Foundation::IReference<double>(0.0),
            nullptr, true);
      } catch (...) {
      }
    }
  } else if (g_pages.scroll) {
    g_pages.scroll.Visibility(MUX::Visibility::Visible);
  }

  if (!animated || !ClientAnimationsEnabled() || !g_pages.incoming_scale) {
    SettleIncomingOverlay(expanded);
    return;
  }

  try {
    double to_opacity = expanded ? 1.0 : 0.0;
    double to_scale = expanded ? 1.0 : kIncomingZoomScale;

    g_pages.incoming_host.Opacity(from_opacity);
    g_pages.incoming_scale.ScaleX(from_scale);
    g_pages.incoming_scale.ScaleY(from_scale);

    auto duration = MUX::DurationHelper::FromTimeSpan(
        winrt::Windows::Foundation::TimeSpan{
            std::chrono::milliseconds(kIncomingAnimDurationMs)});

    auto make_ease = [expanded]() {
      MUXA::CubicEase ease;
      ease.EasingMode(expanded ? MUXA::EasingMode::EaseOut
                               : MUXA::EasingMode::EaseInOut);
      return ease;
    };

    MUXA::DoubleAnimation fade;
    fade.From(winrt::Windows::Foundation::IReference<double>(from_opacity));
    fade.To(winrt::Windows::Foundation::IReference<double>(to_opacity));
    fade.Duration(duration);
    fade.EasingFunction(make_ease());
    MUXA::Storyboard::SetTarget(fade, g_pages.incoming_host);
    MUXA::Storyboard::SetTargetProperty(fade, L"Opacity");

    MUXA::DoubleAnimation scale_x;
    scale_x.From(winrt::Windows::Foundation::IReference<double>(from_scale));
    scale_x.To(winrt::Windows::Foundation::IReference<double>(to_scale));
    scale_x.Duration(duration);
    scale_x.EasingFunction(make_ease());
    MUXA::Storyboard::SetTarget(scale_x, g_pages.incoming_scale);
    MUXA::Storyboard::SetTargetProperty(scale_x, L"ScaleX");

    MUXA::DoubleAnimation scale_y;
    scale_y.From(winrt::Windows::Foundation::IReference<double>(from_scale));
    scale_y.To(winrt::Windows::Foundation::IReference<double>(to_scale));
    scale_y.Duration(duration);
    scale_y.EasingFunction(make_ease());
    MUXA::Storyboard::SetTarget(scale_y, g_pages.incoming_scale);
    MUXA::Storyboard::SetTargetProperty(scale_y, L"ScaleY");

    MUXA::Storyboard sb;
    sb.Children().Append(fade);
    sb.Children().Append(scale_x);
    sb.Children().Append(scale_y);

    g_pages.incoming_anim_start = std::chrono::steady_clock::now();
    g_pages.incoming_anim_from_opacity = from_opacity;
    g_pages.incoming_anim_to_opacity = to_opacity;
    g_pages.incoming_anim_from_scale = from_scale;
    g_pages.incoming_anim_to_scale = to_scale;
    g_pages.incoming_anim_expanding = expanded;

    auto alive = GetLifetime();
    uint64_t gen = g_pages.generation;
    uint64_t token = ++g_pages.incoming_anim_token;
    g_pages.incoming_anim_revoker = sb.Completed(
        winrt::auto_revoke,
        [alive, gen, token, expanded](
            winrt::Windows::Foundation::IInspectable const&,
            winrt::Windows::Foundation::IInspectable const&) {
          if (!alive || !alive->load() || g_pages.generation != gen ||
              g_pages.incoming_anim_token != token) {
            return;
          }
          auto active = g_pages.incoming_anim;
          g_pages.incoming_anim_revoker.revoke();
          g_pages.incoming_anim = nullptr;
          SettleIncomingOverlay(expanded);
          if (active) {
            try {
              active.Stop();
            } catch (...) {
            }
          }
        });
    g_pages.incoming_anim = sb;
    sb.Begin();
  } catch (...) {
    StopIncomingAnimation();
    SettleIncomingOverlay(expanded);
  }
}

}  // namespace

void RefreshGallerySessions() noexcept {
  if (!g_pages.gallery_sessions || !IsDeviceGalleryActive() || g_pages.incoming_expanded) return;
  try {
    auto next = GetGalleryOutgoingSessions();
    if (next == g_pages.gallery_outgoing) return;
    StopSessionClock();
    g_pages.gallery_outgoing = std::move(next);
    PaintGallerySessions();
    StartSessionClockIfNeeded();
  } catch (const winrt::hresult_error& e) {
    LogHresult("Refresh active remote sessions", e.code());
  } catch (const std::exception&) {
    LogDebug("Could not refresh active remote sessions.");
  }
}

void ApplyGalleryTextBoxPalette(const MUXC::TextBox& field) {
  const auto& colors = GalleryColors();
  field.Background(Brush(colors.card));
  field.BorderBrush(Brush(colors.window_border));
  field.Foreground(Brush(colors.ink));
  field.PlaceholderForeground(Brush(colors.weak));
  auto resources = field.Resources();
  for (const auto* key : {L"TextControlBackgroundPointerOver", L"TextControlBackgroundFocused"}) {
    resources.Insert(winrt::box_value(key), Brush(colors.card));
  }
  for (const auto* key : {L"TextControlForegroundPointerOver", L"TextControlForegroundFocused"}) {
    resources.Insert(winrt::box_value(key), Brush(colors.ink));
  }
}

MUXC::Button MakeGalleryButton(std::string_view label, double height,
                              WUI::Color background, double radius) {
  MUXC::Button button;
  button.Height(height);
  button.MinWidth(0);
  button.MinHeight(0);
  button.Padding(MUX::Thickness{12, 0, 12, 0});
  button.CornerRadius(UniformRadius(radius));
  button.FontFamily(UiFont());
  button.FontSize(14);
  const auto& colors = GalleryColors();
  StyleFlatButton(button, background, colors.surface, colors.window_border,
                  colors.ink, colors.ink, colors.ink);
  if (!label.empty()) button.Content(winrt::box_value(winrt::hstring(Utf8ToWide(label))));
  return button;
}

void SetGalleryButtonLabel(const MUXC::Button& button, std::string_view label) {
  SetTooltipIfNonEmpty(button, label);
  MUX::Automation::AutomationProperties::SetName(button, Utf8ToWide(label));
}

MUXS::Path MakeGalleryIcon(double size, std::wstring_view geometry, WUI::Color color,
                          double stroke) {
  std::wstring xaml = L"<Path xmlns=\"http://schemas.microsoft.com/winfx/2006/xaml/presentation\" "
                      L"Stretch=\"None\" Data=\"";
  xaml.append(geometry);
  xaml += L"\"/>";
  auto path = MUXM::XamlReader::Load(xaml).as<MUXS::Path>();
  path.Width(size);
  path.Height(size);
  path.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  path.VerticalAlignment(MUX::VerticalAlignment::Center);
  if (stroke > 0) {
    path.Stroke(Brush(color));
    path.StrokeThickness(stroke);
    path.StrokeStartLineCap(MUXMedia::PenLineCap::Round);
    path.StrokeEndLineCap(MUXMedia::PenLineCap::Round);
  } else {
    path.Fill(Brush(color));
  }
  return path;
}

void BeginDeviceGalleryAssist(std::optional<std::string> peer_id) {
  if (!g_pages.gallery_rendered || !GalleryPageCanAct(g_pages.generation)) return;
  auto target = peer_id ? StripSpaces(*peer_id) : std::string{};
  if (peer_id && target.empty()) return;
  if (peer_id && g_pages.current_kind == "assist") {
    AssistPageActions(g_pages.last_page).Send("connect", std::move(target));
    return;
  }
  g_pages.gallery_request = GalleryRequest{
      peer_id ? GalleryRequest::Kind::Connect : GalleryRequest::Kind::Share,
      std::move(target)};
  const std::string assist = "assist";
  EmitShellEvent("nav", &assist);
}

MUXC::Grid BuildFallbackPageHost() {
  MUXC::Grid root;
  root.Name(L"PageRoot");
  root.RequestedTheme(MUX::ElementTheme::Light);
  root.Background(Brush(Classic().contentBg));

  MUXC::ScrollViewer scroll;
  scroll.Name(L"PageScroll");
  scroll.VerticalScrollBarVisibility(MUXC::ScrollBarVisibility::Auto);
  scroll.HorizontalScrollBarVisibility(MUXC::ScrollBarVisibility::Disabled);

  MUXC::Grid content;
  content.Name(L"PageContentHost");
  scroll.Content(content);
  root.Children().Append(scroll);

  MUXC::Grid incoming_host;
  incoming_host.Name(L"IncomingOverlayHost");
  incoming_host.Background(Brush(Classic().contentBg));
  incoming_host.Visibility(MUX::Visibility::Collapsed);
  incoming_host.IsHitTestVisible(false);
  root.Children().Append(incoming_host);
  return root;
}

void InitPageHost(MUX::FrameworkElement const& page_fe) {
  g_pages.root = page_fe.try_as<MUXC::Grid>();
  if (g_pages.root) RegisterAppearanceRoot(g_pages.root);
  g_pages.scroll = page_fe.FindName(L"PageScroll").try_as<MUXC::ScrollViewer>();
  g_pages.content_host =
      page_fe.FindName(L"PageContentHost").try_as<MUXC::Grid>();
  g_pages.incoming_host =
      page_fe.FindName(L"IncomingOverlayHost").try_as<MUXC::Grid>();
  if (!g_pages.scroll && g_pages.root && g_pages.root.Children().Size() >= 1) {
    g_pages.scroll =
        g_pages.root.Children().GetAt(0).try_as<MUXC::ScrollViewer>();
  }
  if (!g_pages.content_host && g_pages.scroll) {
    g_pages.content_host = g_pages.scroll.Content().try_as<MUXC::Grid>();
  }
  if (!g_pages.incoming_host && g_pages.root &&
      g_pages.root.Children().Size() >= 2) {
    g_pages.incoming_host =
        g_pages.root.Children().GetAt(1).try_as<MUXC::Grid>();
  }
  if (!g_pages.scroll || !g_pages.content_host || !g_pages.incoming_host) {
    throw winrt::hresult_error(E_FAIL, L"Invalid PageHost content");
  }
  g_pages.current_kind.clear();
  g_pages.last_page.Clear();
  g_pages.last_device_bar.Clear();
  g_pages.device_card = nullptr;
  g_pages.device_id.clear();
  g_pages.device_sessions_open = false;
  g_pages.assist_show_code = true;
  g_pages.incoming_expanded = false;
  g_pages.incoming_compact = false;
  g_pages.incoming_last_structure.Clear();
  g_pages.incoming_duration_labels.clear();
  g_pages.incoming_timer_durations.clear();
  g_pages.incoming_title_cached.clear();
  g_pages.incoming_subtitle_cached.clear();
  g_pages.incoming_collapse_tip_cached.clear();
  g_pages.incoming_disconnect_all_cached.clear();
  g_pages.incoming_busy_cached = false;
  SetTrayMenuDispatcher(GetDispatcherQueue());
}

void UpdateNativePage(const MdJsonValue& full_shell_state) {
  if (!g_pages.content_host) {
    return;
  }
  const MdJsonValue* full = full_shell_state.Find("full");
  const bool has_incoming =
      full && full->IsObject() && full->GetString("kind") == "incoming";
  const bool enable = full_shell_state.GetBool("on", false);
  const bool blocked = enable && full_shell_state.GetBool("blocked", false);
  const bool was_expanded = g_pages.incoming_expanded;
  if (!enable || blocked || has_incoming ||
      !full_shell_state.GetBool("hideFlutter", false)) {
    g_pages.gallery_request.reset();
  }

  if (has_incoming) {
    g_pages.incoming_expanded = true;
    ClearAssistCode();
    const bool was_compact = g_pages.incoming_compact;
    UpdateIncomingOverlayContent(*full);
    if (!was_expanded || was_compact != g_pages.incoming_compact) {
      TransitionIncomingOverlay(/*expanded=*/true,
                                /*animated=*/!was_expanded && enable && !blocked);
    }
    return;
  }

  if (was_expanded) {
    g_pages.incoming_expanded = false;
    g_pages.incoming_timer_durations.clear();
  }

  const MdJsonValue* page = full_shell_state.Find("page");
  if (!page || !page->IsObject()) {
    g_pages.gallery_request.reset();
    if (!g_pages.last_page.IsNull()) {
      g_pages.last_page.Clear();
      g_pages.last_device_bar.Clear();
      RebuildCurrentPage(true);
    }
    if (was_expanded) {
      TransitionIncomingOverlay(/*expanded=*/false, /*animated=*/false);
    }
    return;
  }

  const auto kind = page->GetString("kind");
  const bool route_changed = kind != g_pages.current_kind;
  const auto* bar = kind == "device" ? full_shell_state.Find("bar") : nullptr;
  const MdJsonValue empty;
  const auto& device_bar = bar ? *bar : empty;
  const bool gallery = IsDeviceGalleryPage(kind) && IsDeviceGalleryActive();
  MdJsonValue gallery_page;
  if (gallery && kind == "allDevices") {
    const auto* local = full_shell_state.Find("deviceGridLocal");
    const auto* wakes = full_shell_state.Find("deviceGridWakes");
    const auto* menu = full_shell_state.Find("deviceGridMenu");
    const bool has_local = local && local->IsObject();
    const bool has_wakes = wakes && wakes->IsObject() && !wakes->object_val.empty();
    const bool has_menu = menu && menu->GetInt("revision") > 0;
    if (has_local || has_wakes || has_menu) {
      gallery_page = *page;
      if (has_local) gallery_page.object_val["deviceGridLocal"] = *local;
      if (has_wakes) gallery_page.object_val["deviceGridWakes"] = *wakes;
      if (has_menu) gallery_page.object_val["deviceGridMenu"] = *menu;
      page = &gallery_page;
    }
  }
  if (!(*page == g_pages.last_page && device_bar == g_pages.last_device_bar) ||
      gallery != g_pages.gallery_rendered ||
      (gallery && IsDeviceGalleryChinese() != g_pages.gallery_chinese)) {
    g_pages.last_page = gallery_page.IsObject() ? std::move(gallery_page) : *page;
    g_pages.last_device_bar = device_bar;
    RebuildCurrentPage(route_changed);
  }
  if (route_changed) FinishDeviceGalleryRequest(kind);
  if (was_expanded) {
    TransitionIncomingOverlay(/*expanded=*/false,
                              /*animated=*/enable && !blocked && kind != "lock");
    RefreshGallerySessions();
  }
}

void InvalidateNativeCorePage() {
  // A partial rebuild may have already cached the incoming page. Keep this
  // non-null so a Dart report with no page also clears the partial UI.
  g_pages.last_page.Clear();
  g_pages.last_page.type = MdJsonValue::Type::kObject;
}

void UpdateIncomingTimers(const MdJsonValue& timers, int64_t revision) {
  if (!g_pages.incoming_expanded ||
      (revision && g_pages.incoming_last_structure.GetInt("nativeCoreInputRevision") != revision)) {
    return;
  }
  if (const MdJsonValue* title_val = timers.Find("title");
      !g_pages.incoming_compact && title_val && title_val->IsString()) {
    const std::string& next = title_val->string_val;
    if (g_pages.incoming_title_text && next != g_pages.incoming_title_cached) {
      g_pages.incoming_title_text.Text(Utf8ToWide(next));
      g_pages.incoming_title_cached = next;
    }
  }
  if (const MdJsonValue* durations = timers.Find("durations");
      durations && durations->IsObject()) {
    for (const auto& kv : durations->object_val) {
      if (kv.second.IsString()) {
        g_pages.incoming_timer_durations[kv.first] = kv.second.string_val;
      }
    }
    for (auto& entry : g_pages.incoming_duration_labels) {
      if (!entry.label) continue;
      const MdJsonValue* next_val = durations->Find(entry.id);
      if (next_val && next_val->IsString() &&
          next_val->string_val != entry.cached_text) {
        entry.label.Text(Utf8ToWide(next_val->string_val));
        entry.cached_text = next_val->string_val;
      }
    }
  }
}

void OnPageImageUpdated(std::string_view name, std::string_view key) {
  if (g_pages.current_kind == "device" && g_pages.device_card &&
      name.rfind("wp-", 0) == 0) {
    const auto* hero = g_pages.last_page.Find("hero");
    if (hero && hero->GetString("wallpaper") == key) {
      const DevicePageActions actions{g_pages.last_page.GetInt("bootstrapDeviceRevision")};
      g_pages.device_card.Children().SetAt(0, BuildHeroView(*hero, actions));
    } else if (hero && hero->GetString("wallpaperPreview") == key) {
      if (auto image = g_pages.device_blur_image.get()) {
        image.Source(FindCachedImage(key));
      }
    }
  } else if (g_pages.current_kind == "account" && name == "avatar") {
    RebuildCurrentPage(false);
  }
}

void DetachPageHost() {
  SetTrayMenuDispatcher(nullptr);
  CloseTrayMenu();
  ++g_pages.generation;
  g_pages.gallery_request.reset();
  g_pages.port_forward_draft = {};
  g_pages.gallery_rendered = false;
  g_pages.gallery_sessions = nullptr;
  g_pages.gallery_outgoing.clear();
  StopClickTimer();
  StopSessionClock();
  StopIncomingAnimation();
  ResetAssistPartnerBox();
  g_pages.incoming_collapse_revoker.revoke();
  g_pages.incoming_disconnect_all_revoker.revoke();
  if (g_pages.content_host) {
    try {
      g_pages.content_host.Children().Clear();
    } catch (...) {
    }
  }
  if (g_pages.incoming_host) {
    try {
      g_pages.incoming_host.Children().Clear();
    } catch (...) {
    }
  }
  g_pages.root = nullptr;
  g_pages.scroll = nullptr;
  g_pages.content_host = nullptr;
  g_pages.incoming_host = nullptr;
  g_pages.incoming_panel = nullptr;
  g_pages.incoming_scale = nullptr;
  g_pages.incoming_title_text = nullptr;
  g_pages.incoming_subtitle_text = nullptr;
  g_pages.incoming_collapse_btn = nullptr;
  g_pages.incoming_disconnect_all_btn = nullptr;
  g_pages.incoming_scroll = nullptr;
  g_pages.incoming_list_host = nullptr;
  g_pages.incoming_expanded = false;
  g_pages.incoming_compact = false;
  g_pages.incoming_title_cached.clear();
  g_pages.incoming_subtitle_cached.clear();
  g_pages.incoming_collapse_tip_cached.clear();
  g_pages.incoming_disconnect_all_cached.clear();
  g_pages.incoming_busy_cached = false;
  g_pages.incoming_last_structure.Clear();
  g_pages.incoming_duration_labels.clear();
  g_pages.incoming_timer_durations.clear();
  g_pages.current_kind.clear();
  g_pages.last_page.Clear();
  g_pages.last_device_bar.Clear();
  g_pages.device_card = nullptr;
  g_pages.device_id.clear();
  g_pages.device_sessions_open = false;
  g_pages.assist_show_code = true;
}

}  // namespace md_winui_internal
