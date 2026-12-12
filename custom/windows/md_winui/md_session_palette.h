#pragma once

#include "md_appearance.h"
#include "md_winui_internal.h"

namespace md_winui_internal {

struct SessionPaint {
  WUI::Color light;
  WUI::Color night;

  constexpr SessionPaint(WUI::Color color) : light(color), night(color) {}
  constexpr SessionPaint(WUI::Color light, WUI::Color night)
      : light(light), night(night) {}
};

namespace session_night {
inline constexpr WUI::Color page{255, 0x14, 0x18, 0x16};
inline constexpr WUI::Color card{255, 0x1D, 0x22, 0x20};
inline constexpr WUI::Color raised{255, 0x2A, 0x30, 0x2D};
inline constexpr WUI::Color border{255, 0x2C, 0x33, 0x30};
inline constexpr WUI::Color divider{255, 0x26, 0x2C, 0x29};
inline constexpr WUI::Color outline{255, 0x34, 0x3B, 0x37};
inline constexpr WUI::Color text{255, 0xE9, 0xED, 0xEA};
inline constexpr WUI::Color secondary{255, 0xA7, 0xB0, 0xAB};
inline constexpr WUI::Color muted{255, 0x7A, 0x84, 0x7E};
inline constexpr WUI::Color accent{255, 0x2F, 0xA6, 0x78};
inline constexpr WUI::Color accent_text{255, 0x4C, 0xC3, 0x8A};
inline constexpr WUI::Color accent_fill{255, 0x17, 0x3A, 0x2C};
inline constexpr WUI::Color accent_on_fill{255, 0x6F, 0xD3, 0xA6};
inline constexpr WUI::Color danger{255, 0xF0, 0x7A, 0x66};
inline constexpr WUI::Color danger_fill{255, 0x3D, 0x21, 0x1C};
}  // namespace session_night

class SessionPalette {
 public:
  MUXMedia::SolidColorBrush operator()(SessionPaint paint) const {
    if (paint.light == paint.night) return Brush(paint.light);
    for (const auto& entry : state_->brushes) {
      if (entry.paint.light == paint.light && entry.paint.night == paint.night) {
        return entry.brush;
      }
    }
    auto brush = Brush(state_->dark ? paint.night : paint.light);
    state_->brushes.push_back({paint, brush});
    return brush;
  }

  void Bind(const MUX::FrameworkElement& root) const {
    const auto update = [state = state_](const MUX::FrameworkElement&,
                                        const auto&) {
      const bool dark = IsDarkAppearance();
      if (state->dark == dark) return;
      state->dark = dark;
      for (const auto& entry : state->brushes) {
        entry.brush.Color(dark ? entry.paint.night : entry.paint.light);
      }
    };
    root.ActualThemeChanged(update);
    RegisterAppearanceRoot(root);
    update(root, nullptr);
  }

 private:
  struct Entry {
    SessionPaint paint;
    MUXMedia::SolidColorBrush brush;
  };
  struct State {
    bool dark = false;
    std::vector<Entry> brushes;
  };
  std::shared_ptr<State> state_ = std::make_shared<State>();
};

inline void StyleSessionButton(const MUXC::Button& button,
                               const SessionPalette& palette,
                               SessionPaint background, SessionPaint hover,
                               SessionPaint pressed, SessionPaint foreground,
                               SessionPaint hover_foreground,
                               SessionPaint pressed_foreground) {
  StyleFlatButton(button, background.light, hover.light, pressed.light,
                  foreground.light, hover_foreground.light,
                  pressed_foreground.light);
  button.Background(palette(background));
  button.Foreground(palette(foreground));
  const auto resources = button.Resources();
  resources.Insert(winrt::box_value(L"ButtonBackgroundPointerOver"), palette(hover));
  resources.Insert(winrt::box_value(L"ButtonBackgroundPressed"), palette(pressed));
  resources.Insert(winrt::box_value(L"ButtonForegroundPointerOver"), palette(hover_foreground));
  resources.Insert(winrt::box_value(L"ButtonForegroundPressed"), palette(pressed_foreground));
}

}  // namespace md_winui_internal
