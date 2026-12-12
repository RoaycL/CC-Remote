#pragma once

#include "md_status_dialogs.h"

namespace md_winui_internal {

enum class SessionCard { None, LockScreen, Paused, Disconnected, Exit, Keyboard };

inline SessionCard SessionCardFromStyle(std::string_view style) {
  if (style == "session-lock-screen") return SessionCard::LockScreen;
  if (style == "session-paused") return SessionCard::Paused;
  if (style == "session-disconnected") return SessionCard::Disconnected;
  if (style == "session-exit") return SessionCard::Exit;
  if (style == "session-keyboard") return SessionCard::Keyboard;
  return SessionCard::None;
}

inline WUI::Color SessionCardScrim(SessionCard card) {
  return {static_cast<uint8_t>(card == SessionCard::Paused ? 115 : 89),
          0x1c, 0x23, 0x20};
}

inline void PlaceSessionCardElement(const MUXC::Grid& grid,
                                    const MUX::FrameworkElement& element,
                                    double y) {
  element.Margin({0, y, 0, 0});
  element.VerticalAlignment(MUX::VerticalAlignment::Top);
  grid.Children().Append(element);
}

inline MUXC::Border SessionKeyboardDiagram(bool iso) {
  MUXC::Border diagram;
  diagram.Width(170);
  diagram.Height(54);
  diagram.CornerRadius(UniformRadius(6));
  diagram.Background(Brush(kColorWhite));
  diagram.BorderBrush(Brush(kControlledRule));
  diagram.BorderThickness({1, 1, 1, 1});
  diagram.Padding({6, 6, 6, 6});
  MUXC::StackPanel keys;
  keys.Spacing(4);
  const auto key = [](double width, WUI::Color fill) {
    MUXC::Border rect;
    rect.Width(width);
    rect.Height(16);
    rect.CornerRadius(UniformRadius(3));
    rect.Background(Brush(fill));
    return rect;
  };
  MUXC::StackPanel shift_row;
  shift_row.Orientation(MUXC::Orientation::Horizontal);
  shift_row.Spacing(4);
  const double shift = iso ? 30 : 70;
  shift_row.Children().Append(key(shift, {255, 0x47, 0x9e, 0x82}));
  shift_row.Children().Append(key(152 - shift, kControlledRule));
  keys.Children().Append(shift_row);
  keys.Children().Append(key(156, kControlledRule));
  diagram.Child(keys);
  return diagram;
}

inline MUXCP::ToggleButton MakeSessionKeyboardChoice(const MdJsonValue& option,
                                                    bool iso) {
  MUXCP::ToggleButton choice;
  choice.Width(200);
  choice.Height(132);
  choice.Padding({14, 14, 14, 14});
  choice.BorderThickness({1, 1, 1, 1});
  choice.CornerRadius(UniformRadius(12));
  choice.HorizontalContentAlignment(MUX::HorizontalAlignment::Left);
  choice.VerticalContentAlignment(MUX::VerticalAlignment::Top);
  choice.Background(Brush(kStatusSurface));
  choice.BorderBrush(Brush(kControlledRule));
  auto res = choice.Resources();
  for (auto resource : {L"ToggleButtonBackgroundChecked",
                        L"ToggleButtonBackgroundCheckedPointerOver",
                        L"ToggleButtonBackgroundCheckedPressed"}) {
    res.Insert(winrt::box_value(resource), Brush(kStatusGreenSoft));
  }
  for (auto resource : {L"ToggleButtonBorderBrushChecked",
                        L"ToggleButtonBorderBrushCheckedPointerOver",
                        L"ToggleButtonBorderBrushCheckedPressed"}) {
    res.Insert(winrt::box_value(resource), Brush(kStatusGreen));
  }
  const auto title = option.GetString("title");
  const auto detail = option.GetString("detail");
  MUX::Automation::AutomationProperties::SetName(choice, Utf8ToWide(title));
  MUX::Automation::AutomationProperties::SetHelpText(choice, Utf8ToWide(detail));
  MUXC::StackPanel content;
  content.Spacing(6);
  content.Children().Append(SessionKeyboardDiagram(iso));
  content.Children().Append(
      MakeControlledText(title, 14, kWeightSemiBold, kControlledInk));
  auto caption = MakeControlledText(detail, 11, kWeightNormal, kControlledMuted,
                                    true);
  content.Children().Append(caption);
  choice.Content(content);
  return choice;
}

inline MUXC::StackPanel BuildSessionKeyboardChoices(const MdJsonValue& state,
                                                     MUXCP::ToggleButton* iso) {
  MUXC::StackPanel row;
  row.Orientation(MUXC::Orientation::Horizontal);
  row.Spacing(12);
  auto ansi = MakeSessionKeyboardChoice(*state.Find("ansi"), false);
  *iso = MakeSessionKeyboardChoice(*state.Find("iso"), true);
  const bool initial_iso = state.GetBool("initialIso");
  ansi.IsChecked(!initial_iso);
  iso->IsChecked(initial_iso);
  auto pick = [](const MUXCP::ToggleButton& current,
                 const MUXCP::ToggleButton& other) {
    const auto weak = winrt::make_weak(other);
    current.Checked([weak](auto const&, auto const&) {
      if (auto previous = weak.get()) previous.IsChecked(false);
    });
    current.Unchecked([weak](auto const& sender, auto const&) {
      if (auto remaining = weak.get(); remaining && !remaining.IsChecked().Value()) {
        sender.template as<MUXCP::ToggleButton>().IsChecked(true);
      }
    });
  };
  pick(ansi, *iso);
  pick(*iso, ansi);
  row.Children().Append(ansi);
  row.Children().Append(*iso);
  return row;
}

}  // namespace md_winui_internal
