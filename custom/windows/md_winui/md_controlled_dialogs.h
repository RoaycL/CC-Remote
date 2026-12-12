#pragma once

#include "md_controlled_style.h"

namespace md_winui_internal {

inline void StyleControlledDialog(const MUXC::ContentDialog& dialog,
                                  double width) {
  dialog.Background(Brush(kColorWhite));
  dialog.BorderThickness({});
  dialog.CornerRadius(UniformRadius(18));
  auto resources = dialog.Resources();
  resources.Insert(winrt::box_value(L"ContentDialogMinWidth"),
                   winrt::box_value(width));
  resources.Insert(winrt::box_value(L"ContentDialogMaxWidth"),
                   winrt::box_value(width));
  resources.Insert(winrt::box_value(L"ContentDialogSmokeFill"),
                   Brush(WUI::Color{82, 0x1c, 0x23, 0x20}));
  resources.Insert(winrt::box_value(L"ContentDialogTopOverlay"),
                   Brush(kColorTransparent));
  resources.Insert(winrt::box_value(L"ContentDialogSeparatorThickness"),
                   winrt::box_value(MUX::Thickness{}));
}

struct RestartDialogContent {
  MUXC::StackPanel body;
  MUXC::Button cancel;
};

template <typename Reply>
RestartDialogContent BuildRestartDialog(std::string_view title,
                                        std::string_view message,
                                        std::string_view cancel_label,
                                        std::string_view restart_label,
                                        double width, Reply reply) {
  RestartDialogContent content;
  auto root = content.body;
  root.Width(width - 48);
  root.Spacing(14);

  MUXC::Border icon;
  icon.Width(44);
  icon.Height(44);
  icon.CornerRadius(UniformRadius(22));
  icon.Background(Brush(WUI::Color{255, 0xfb, 0xe4, 0xdf}));
  icon.HorizontalAlignment(MUX::HorizontalAlignment::Left);
  MUXC::FontIcon glyph;
  glyph.FontFamily(IconFont());
  glyph.Glyph(MdMapSfSymbol("arrow.clockwise"));
  glyph.FontSize(20);
  glyph.Foreground(Brush({255, 0xc2, 0x41, 0x2d}));
  glyph.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  glyph.VerticalAlignment(MUX::VerticalAlignment::Center);
  icon.Child(glyph);
  root.Children().Append(icon);

  MUXC::StackPanel heading;
  heading.Spacing(6);
  heading.Children().Append(MakeControlledText(title, 18, kWeightBold, kControlledInk, true));
  auto details = MakeControlledText(message, 13, kWeightNormal, kControlledMuted, true);
  details.LineHeight(20);
  heading.Children().Append(details);
  root.Children().Append(heading);

  MUXC::StackPanel footer;
  footer.Orientation(MUXC::Orientation::Horizontal);
  footer.HorizontalAlignment(MUX::HorizontalAlignment::Right);
  footer.Spacing(8);
  content.cancel = MakeControlledButton(cancel_label, ControlledButtonKind::Neutral);
  content.cancel.Click([reply](auto const&, auto const&) { reply(1); });
  footer.Children().Append(content.cancel);
  auto restart = MakeControlledButton(restart_label, ControlledButtonKind::Danger);
  restart.Click([reply](auto const&, auto const&) { reply(0); });
  footer.Children().Append(restart);
  root.Children().Append(footer);
  return content;
}

template <typename Action>
MUXC::StackPanel BuildControlledSetupDialog(const MdJsonValue& state,
                                           double width, double max_rows_height,
                                           Action action) {
  MUXC::StackPanel root;
  root.Width(width - 48);
  root.Spacing(14);

  MUXC::StackPanel heading;
  heading.Spacing(6);
  heading.Children().Append(
      MakeControlledText(state.GetString("title"), 18, kWeightBold, kControlledInk, true));
  const auto message = state.GetString("message");
  if (!message.empty()) {
    auto description = MakeControlledText(message, 13, kWeightNormal, kControlledMuted, true);
    description.LineHeight(20);
    heading.Children().Append(description);
  }
  root.Children().Append(heading);

  if (const auto* entries = state.Find("steps"); entries && entries->IsArray()) {
    MUXC::ScrollViewer scroll;
    scroll.MaxHeight(max_rows_height);
    scroll.HorizontalScrollBarVisibility(MUXC::ScrollBarVisibility::Disabled);
    scroll.VerticalScrollBarVisibility(MUXC::ScrollBarVisibility::Auto);
    MUXC::StackPanel steps;
    for (const auto& entry : entries->array_val) {
      if (!entry.IsObject()) continue;
      if (steps.Children().Size()) {
        MUXC::Border line;
        line.Height(1);
        line.Background(Brush(kControlledRule));
        steps.Children().Append(line);
      }
      MUXC::Grid row;
      row.MinHeight(62);
      row.Padding({0, 8, 0, 8});
      MUXC::ColumnDefinition text_column;
      text_column.Width({1, MUX::GridUnitType::Star});
      MUXC::ColumnDefinition action_column;
      action_column.Width(MUX::GridLengthHelper::Auto());
      row.ColumnDefinitions().Append(text_column);
      row.ColumnDefinitions().Append(action_column);
      MUXC::StackPanel text;
      text.Spacing(3);
      text.Margin({0, 0, 12, 0});
      text.VerticalAlignment(MUX::VerticalAlignment::Center);
      text.Children().Append(
          MakeControlledText(entry.GetString("title"), 14, kWeightSemiBold, kControlledInk, true));
      text.Children().Append(
          MakeControlledText(entry.GetString("body"), 12, kWeightNormal, kControlledMuted, true));
      row.Children().Append(text);

      const auto id = entry.GetString("id");
      const auto label = entry.GetString("label");
      if (!id.empty()) {
        auto button = MakeControlledButton(label, id == "login" ? ControlledButtonKind::Accent
                                                                : ControlledButtonKind::Neutral);
        MUXC::Grid::SetColumn(button, 1);
        button.Click([action, id](auto const&, auto const&) { action(id); });
        row.Children().Append(button);
      } else {
        const bool ready = entry.GetBool("ready");
        auto status = MakeControlledText(
            ready ? "✓ " + label : label, 13, kWeightNormal,
            ready ? WUI::Color{255, 0x0e, 0x5f, 0x43} : kControlledMuted);
        status.VerticalAlignment(MUX::VerticalAlignment::Center);
        MUXC::Grid::SetColumn(status, 1);
        row.Children().Append(status);
      }
      steps.Children().Append(row);
    }
    scroll.Content(steps);
    root.Children().Append(scroll);
  }

  auto later = MakeControlledButton(state.GetString("later"), ControlledButtonKind::Neutral);
  later.HorizontalAlignment(MUX::HorizontalAlignment::Right);
  later.Click([action](auto const&, auto const&) { action("later"); });
  root.Children().Append(later);
  return root;
}

}  // namespace md_winui_internal
