#pragma once

#include "md_open_session_paths.h"
#include "md_symbols.h"
#include "md_winui_internal.h"

#include <string>

namespace md_winui_internal {

inline MUXC::PathIcon MakeOpenSessionIcon(std::string_view name,
                                         double size = 0.0) {
  const auto data = OpenSessionPath(name);
  if (data.empty()) return nullptr;
  try {
    // Only generated local path data is interpolated, never a menu label
    // or arbitrary string from the channel.
    std::wstring xaml =
        L"<Path xmlns=\"http://schemas.microsoft.com/winfx/2006/xaml/presentation\" Data=\"";
    xaml.append(data);
    xaml += L"\" />";
    auto path = winrt::Microsoft::UI::Xaml::Markup::XamlReader::Load(
                    winrt::hstring{xaml})
                    .as<MUXS::Path>();
    MUXC::PathIcon icon;
    icon.Data(path.Data());
    if (size > 0.0) {
      icon.Width(size);
      icon.Height(size);
    }
    return icon;
  } catch (const winrt::hresult_error&) {
    // Keep the current system glyph on older or unsupported WinUI runtimes.
    return nullptr;
  }
}

// Shared by the sidebar and device list so the same OS has the same glyph.
inline MUX::FrameworkElement MakePlatformGlyph(std::string_view symbol,
                                               double size, WUI::Color color) {
  const auto name = symbol == "apple.logo" ? "cc-platform-apple" :
      symbol == "square.grid.2x2.fill" ? "cc-platform-windows" : "";
  if (auto icon = MakeOpenSessionIcon(name, size)) {
    icon.Foreground(Brush(color));
    icon.HorizontalAlignment(MUX::HorizontalAlignment::Center);
    icon.VerticalAlignment(MUX::VerticalAlignment::Center);
    return icon;
  }
  MUXC::FontIcon glyph;
  glyph.FontFamily(IconFont());
  glyph.Glyph(MdMapSfSymbol(symbol, "desktopcomputer"));
  glyph.FontSize(size);
  glyph.Foreground(Brush(color));
  glyph.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  glyph.VerticalAlignment(MUX::VerticalAlignment::Center);
  return glyph;
}

}  // namespace md_winui_internal
