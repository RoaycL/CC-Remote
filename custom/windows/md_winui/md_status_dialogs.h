#pragma once

#include "md_controlled_dialogs.h"

namespace md_winui_internal {

inline constexpr WUI::Color kStatusSurface{255, 0xf1, 0xf2, 0xef};
inline constexpr WUI::Color kStatusGreen{255, 0x0e, 0x83, 0x60};
inline constexpr WUI::Color kStatusGreenSoft{255, 0xd9, 0xee, 0xe5};
inline constexpr WUI::Color kStatusAmber{255, 0xaa, 0x62, 0x00};
inline constexpr WUI::Color kStatusAmberSoft{255, 0xf9, 0xee, 0xd9};
inline constexpr WUI::Color kStatusRed{255, 0xc5, 0x40, 0x2d};
inline constexpr WUI::Color kStatusRedSoft{255, 0xfa, 0xe2, 0xdd};

inline MUXC::Border MakeStatusIcon(std::string_view symbol, double diameter = 44,
                                  bool warning = false) {
  MUXC::Border circle;
  circle.Width(diameter);
  circle.Height(diameter);
  circle.CornerRadius(UniformRadius(diameter / 2));
  circle.Background(Brush(warning ? kStatusAmberSoft : kStatusGreenSoft));
  circle.HorizontalAlignment(MUX::HorizontalAlignment::Left);
  MUXC::FontIcon icon;
  icon.FontFamily(IconFont());
  icon.Glyph(MdMapSfSymbol(symbol));
  icon.FontSize(diameter > 44 ? 23 : 19);
  icon.Foreground(Brush(warning ? kStatusAmber : kStatusGreen));
  icon.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  icon.VerticalAlignment(MUX::VerticalAlignment::Center);
  circle.Child(icon);
  return circle;
}

inline MUXC::Border MakeStatusBox(const MUX::UIElement& content,
                                 WUI::Color background = kStatusSurface,
                                 MUX::Thickness padding = {14, 12, 14, 12}) {
  MUXC::Border box;
  box.Background(Brush(background));
  box.CornerRadius(UniformRadius(12));
  box.Padding(padding);
  box.Child(content);
  return box;
}

inline MUXC::StackPanel MakeStatusActions() {
  MUXC::StackPanel row;
  row.Orientation(MUXC::Orientation::Horizontal);
  row.HorizontalAlignment(MUX::HorizontalAlignment::Right);
  row.Spacing(8);
  return row;
}

inline MUXC::ScrollViewer MakeStatusScroll(const MUX::UIElement& content,
                                          double height) {
  MUXC::ScrollViewer scroll;
  scroll.MaxHeight(height);
  scroll.HorizontalScrollBarVisibility(MUXC::ScrollBarVisibility::Disabled);
  scroll.VerticalScrollBarVisibility(MUXC::ScrollBarVisibility::Auto);
  scroll.Content(content);
  return scroll;
}

inline void StyleStatusPassword(const MUXC::PasswordBox& field) {
  field.Height(41);
  field.Background(Brush(kStatusSurface));
  field.BorderBrush(Brush(kControlledRule));
  field.BorderThickness({1, 1, 1, 1});
  field.CornerRadius(UniformRadius(10));
  field.FontFamily(UiFont());
  field.FontSize(14);
  field.Foreground(Brush(kControlledInk));
  field.Padding({14, 8, 12, 8});
  field.VerticalContentAlignment(MUX::VerticalAlignment::Center);
  field.PasswordChar(L"\u2022");
  auto resources = field.Resources();
  resources.Insert(winrt::box_value(L"TextControlBackgroundFocused"), Brush(kStatusSurface));
  resources.Insert(winrt::box_value(L"TextControlBackgroundPointerOver"), Brush(kStatusSurface));
  resources.Insert(winrt::box_value(L"TextControlBorderBrushFocused"), Brush(kStatusGreen));
}

inline MUXC::StackPanel BuildWakeStatusGroup(const MdJsonValue& group) {
  MUXC::StackPanel section;
  auto header = MakeControlledText(group.GetString("header"), 13,
      kWeightSemiBold, kControlledMuted, true);
  header.Margin({0, 0, 0, 4});
  section.Children().Append(header);
  const auto* rows = group.Find("rows");
  if (!rows || !rows->IsArray()) return section;
  for (size_t i = 0; i < rows->array_val.size(); ++i) {
    const auto& row = rows->array_val[i];
    if (group.GetBool("manual")) {
      section.Children().Append(MakeControlledText(row.GetString("title"), 12,
          kWeightNormal, kControlledMuted, true));
      continue;
    }

    const auto tone = row.GetString("badgeTone");
    auto ink = kControlledMuted;
    auto fill = kStatusSurface;
    std::string_view symbol = "questionmark.circle.fill";
    if (tone == "ok") {
      ink = kStatusGreen;
      fill = kStatusGreenSoft;
      symbol = "checkmark";
    } else if (tone == "warn") {
      ink = kStatusAmber;
      fill = kStatusAmberSoft;
      symbol = "exclamationmark.triangle.fill";
    } else if (tone == "danger") {
      ink = kStatusRed;
      fill = kStatusRedSoft;
      symbol = "exclamationmark.triangle.fill";
    }

    MUXC::Grid line;
    line.MinHeight(42);
    line.Padding({0, 5, 0, 5});
    for (int col = 0; col < 3; ++col) {
      MUXC::ColumnDefinition column;
      column.Width(col == 1 ? MUX::GridLength{1, MUX::GridUnitType::Star}
                            : MUX::GridLengthHelper::Auto());
      line.ColumnDefinitions().Append(column);
    }
    MUXC::FontIcon icon;
    icon.FontFamily(IconFont());
    icon.Glyph(MdMapSfSymbol(symbol));
    icon.FontSize(13);
    icon.Foreground(Brush(ink));
    icon.VerticalAlignment(MUX::VerticalAlignment::Center);
    icon.Margin({0, 0, 11, 0});
    line.Children().Append(icon);

    MUXC::StackPanel copy;
    copy.VerticalAlignment(MUX::VerticalAlignment::Center);
    copy.Margin({0, 0, 10, 0});
    copy.Children().Append(MakeControlledText(row.GetString("title"), 13,
        kWeightNormal, kControlledInk, true));
    if (auto detail = row.GetString("desc"); !detail.empty()) {
      copy.Children().Append(MakeControlledText(detail, 11.5,
          kWeightNormal, kControlledMuted, true));
    }
    MUXC::Grid::SetColumn(copy, 1);
    line.Children().Append(copy);

    auto badge = MakeStatusBox(MakeControlledText(row.GetString("badge"), 11.5,
        kWeightSemiBold, ink, true), fill, {8, 2, 8, 2});
    badge.CornerRadius(UniformRadius(5));
    badge.MaxWidth(112);
    badge.VerticalAlignment(MUX::VerticalAlignment::Center);
    MUXC::Grid::SetColumn(badge, 2);
    line.Children().Append(badge);
    section.Children().Append(line);
    if (i + 1 < rows->array_val.size()) {
      MUXC::Border rule;
      rule.Height(1);
      rule.Background(Brush(kControlledRule));
      section.Children().Append(rule);
    }
  }
  return section;
}

}  // namespace md_winui_internal
