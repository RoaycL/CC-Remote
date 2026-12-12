#pragma once

#include "md_winui_internal.h"

namespace md_winui_internal {

inline constexpr WUI::Color kControlledInk{255, 0x1c, 0x23, 0x20};
inline constexpr WUI::Color kControlledMuted{255, 0x5c, 0x66, 0x60};
inline constexpr WUI::Color kControlledRule{255, 0xe6, 0xe8, 0xe3};

inline MUXC::TextBlock MakeControlledText(std::string_view text, double size,
                                        WUIT::FontWeight weight, WUI::Color color,
                                        bool wrap = false) {
  MUXC::TextBlock label;
  label.Text(Utf8ToWide(text));
  label.FontFamily(UiFont());
  label.FontSize(size);
  label.FontWeight(weight);
  label.Foreground(Brush(color));
  if (wrap) label.TextWrapping(MUX::TextWrapping::Wrap);
  return label;
}

enum class ControlledButtonKind { Neutral, Accent, DangerSoft, Danger };

inline void StyleControlledButton(const MUXC::Button& button,
                                  ControlledButtonKind kind) {
  WUI::Color background = kControlledRule;
  WUI::Color foreground = kControlledInk;
  switch (kind) {
    case ControlledButtonKind::Neutral:
      break;
    case ControlledButtonKind::Accent:
      background = {255, 0x16, 0x82, 0x5d};
      foreground = kColorWhite;
      break;
    case ControlledButtonKind::DangerSoft:
      background = {255, 0xfb, 0xe4, 0xdf};
      foreground = {255, 0xc2, 0x41, 0x2d};
      break;
    case ControlledButtonKind::Danger:
      background = {255, 0xc2, 0x41, 0x2d};
      foreground = kColorWhite;
      break;
  }
  const auto shade = [](WUI::Color color, unsigned factor) {
    return WUI::Color{color.A, static_cast<uint8_t>(color.R * factor / 100),
                      static_cast<uint8_t>(color.G * factor / 100),
                      static_cast<uint8_t>(color.B * factor / 100)};
  };
  StyleFlatButton(button, background, shade(background, 94), shade(background, 88),
                  foreground, foreground, foreground);
}

inline MUXC::Button MakeControlledButton(std::string_view label,
                                        ControlledButtonKind kind) {
  MUXC::Button button;
  button.MinWidth(62);
  button.MinHeight(34);
  button.Padding({18, 0, 18, 0});
  button.CornerRadius(UniformRadius(17));
  button.FontFamily(UiFont());
  button.FontSize(13);
  button.FontWeight(kWeightSemiBold);
  button.Content(winrt::box_value(Utf8ToWide(label)));
  button.VerticalAlignment(MUX::VerticalAlignment::Center);
  StyleControlledButton(button, kind);
  return button;
}

}  // namespace md_winui_internal
