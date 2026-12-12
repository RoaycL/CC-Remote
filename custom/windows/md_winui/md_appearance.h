#pragma once

#include <functional>
#include <winrt/Microsoft.UI.Xaml.h>

namespace md_winui_internal {

bool IsDarkAppearance();
void RegisterAppearanceRoot(winrt::Microsoft::UI::Xaml::FrameworkElement const& root,
                            std::function<void(bool)> on_changed = {});

}  // namespace md_winui_internal
