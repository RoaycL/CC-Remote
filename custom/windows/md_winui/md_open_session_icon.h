#pragma once

#include "md_open_session_paths.h"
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

}  // namespace md_winui_internal
