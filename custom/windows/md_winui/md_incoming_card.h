#pragma once

#include "md_controlled_style.h"

namespace md_winui_internal {

inline constexpr WUI::Color kIncomingAmber{255, 0xa8, 0x6a, 0x12};

inline MUXS::Ellipse MakeIncomingDot(WUI::Color color) {
  MUXS::Ellipse dot;
  dot.Width(8);
  dot.Height(8);
  dot.Fill(Brush(color));
  dot.VerticalAlignment(MUX::VerticalAlignment::Center);
  return dot;
}

inline MUXC::Button BuildIncomingBannerPill(const MdJsonValue& banner,
                                           std::string_view action) {
  auto button = MakeControlledButton("", ControlledButtonKind::Neutral);
  button.Height(38);
  button.MaxWidth(540);
  button.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  button.VerticalAlignment(MUX::VerticalAlignment::Center);
  button.CornerRadius(UniformRadius(19));
  button.Padding({14, 0, 8, 0});
  StyleFlatButton(button, kControlledInk, {255, 0x27, 0x30, 0x2c},
                  {255, 0x14, 0x1a, 0x17}, kColorWhite, kColorWhite, kColorWhite);
  const auto title = banner.GetString("title") + " · " + banner.GetString("subtitle");
  SetTooltipIfNonEmpty(button, title);
  MUX::Automation::AutomationProperties::SetName(
      button, Utf8ToWide(title + " — " + std::string(action)));

  MUXC::Grid row;
  for (auto unit : {MUX::GridUnitType::Auto, MUX::GridUnitType::Star,
                    MUX::GridUnitType::Auto}) {
    MUXC::ColumnDefinition column;
    column.Width({1, unit});
    row.ColumnDefinitions().Append(column);
  }
  row.Children().Append(MakeIncomingDot({255, 0xf2, 0xb5, 0x44}));
  auto label = MakeControlledText(title, 13, kWeightSemiBold, kColorWhite);
  label.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  label.VerticalAlignment(MUX::VerticalAlignment::Center);
  label.Margin({10, 0, 10, 0});
  MUXC::Grid::SetColumn(label, 1);
  row.Children().Append(label);

  MUXC::Border badge;
  badge.Background(Brush({255, 0x3a, 0x43, 0x3f}));
  badge.CornerRadius(UniformRadius(11));
  badge.Height(22);
  badge.Padding({10, 0, 10, 0});
  badge.VerticalAlignment(MUX::VerticalAlignment::Center);
  auto text = MakeControlledText(action, 12, kWeightNormal, kColorWhite);
  text.VerticalAlignment(MUX::VerticalAlignment::Center);
  badge.Child(text);
  MUXC::Grid::SetColumn(badge, 2);
  row.Children().Append(badge);
  button.Content(row);
  return button;
}

struct IncomingDetailsView {
  MUXC::Border panel;
  MUXC::Grid header;
  MUXC::Grid footer;
  MUXC::ScrollViewer scroll;
  MUXC::StackPanel rows;
  MUXC::TextBlock count;
};

inline IncomingDetailsView BuildIncomingDetails() {
  IncomingDetailsView view;
  view.panel.MaxWidth(420);
  view.panel.Margin({24, 6, 24, 24});
  view.panel.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
  view.panel.VerticalAlignment(MUX::VerticalAlignment::Top);
  view.panel.Background(Brush(kColorWhite));
  view.panel.CornerRadius(UniformRadius(16));
  view.panel.Shadow(MUXMedia::ThemeShadow{});
  view.panel.Translation({0, 0, 16});

  MUXC::Grid content;
  for (auto unit : {MUX::GridUnitType::Auto, MUX::GridUnitType::Star,
                    MUX::GridUnitType::Auto}) {
    MUXC::RowDefinition row;
    row.Height({1, unit});
    content.RowDefinitions().Append(row);
  }
  view.header.MinHeight(41);
  view.header.Padding({16, 0, 8, 0});
  MUXC::ColumnDefinition title;
  title.Width({1, MUX::GridUnitType::Star});
  MUXC::ColumnDefinition action;
  action.Width(MUX::GridLengthHelper::Auto());
  view.header.ColumnDefinitions().Append(title);
  view.header.ColumnDefinitions().Append(action);
  auto dot = MakeIncomingDot(kIncomingAmber);
  dot.HorizontalAlignment(MUX::HorizontalAlignment::Left);
  view.header.Children().Append(dot);
  view.count = MakeControlledText("", 14, kWeightSemiBold, kControlledInk);
  view.count.Margin({16, 0, 4, 0});
  view.count.VerticalAlignment(MUX::VerticalAlignment::Center);
  view.count.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  view.header.Children().Append(view.count);
  content.Children().Append(view.header);

  view.scroll.MaxHeight(244);
  view.scroll.HorizontalScrollBarVisibility(MUXC::ScrollBarVisibility::Disabled);
  view.scroll.VerticalScrollBarVisibility(MUXC::ScrollBarVisibility::Auto);
  view.scroll.Content(view.rows);
  MUXC::Grid::SetRow(view.scroll, 1);
  content.Children().Append(view.scroll);

  MUXC::Grid::SetRow(view.footer, 2);
  content.Children().Append(view.footer);
  view.panel.Child(content);
  return view;
}

}  // namespace md_winui_internal
