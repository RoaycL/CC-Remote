#pragma once

namespace md_winui_internal {

constexpr double kGalleryHeaderHeight = 64.0;
constexpr WUI::Color kGalleryBackground{255, 0xf3, 0xf4, 0xf1};
constexpr WUI::Color kGalleryBorder{255, 0xda, 0xdd, 0xd7};
constexpr WUI::Color kGallerySurface{255, 0xe6, 0xe8, 0xe3};
constexpr WUI::Color kGalleryInk{255, 0x1c, 0x23, 0x20};
constexpr WUI::Color kGalleryMuted{255, 0x5c, 0x66, 0x60};
constexpr WUI::Color kGalleryMint{255, 0xdd, 0xf0, 0xe7};
constexpr WUI::Color kGalleryGreen{255, 0x0e, 0x5f, 0x43};
constexpr WUI::Color kGalleryAccent{255, 0x16, 0x82, 0x5d};

constexpr WUI::Color GalleryRgb(uint32_t rgb) {
  return {255, static_cast<uint8_t>(rgb >> 16), static_cast<uint8_t>(rgb >> 8),
          static_cast<uint8_t>(rgb)};
}

struct DeviceGalleryPalette {
  WUI::Color background, window_border, card, card_border, rule, surface;
  WUI::Color ink, muted, weak, mint, green, accent, offline, outline;
  WUI::Color warning, warning_bg, danger, danger_bg;
};

inline constexpr DeviceGalleryPalette kGalleryLight{
    kGalleryBackground, kGalleryBorder, kColorWhite, GalleryRgb(0xe2e5e0),
    GalleryRgb(0xeef0ec), kGallerySurface, kGalleryInk, kGalleryMuted,
    GalleryRgb(0x8a938d), kGalleryMint, kGalleryGreen, kGalleryAccent,
    GalleryRgb(0xb5bbb5), GalleryRgb(0xc4c9c2), GalleryRgb(0xa86a12),
    GalleryRgb(0xfbf0dc), GalleryRgb(0xc2412d), GalleryRgb(0xfbe4df)};
inline constexpr DeviceGalleryPalette kGalleryNight{
    GalleryRgb(0x141816), GalleryRgb(0x343b37), GalleryRgb(0x1d2220),
    GalleryRgb(0x2c3330), GalleryRgb(0x262c29), GalleryRgb(0x2a302d),
    GalleryRgb(0xe9edea), GalleryRgb(0xa7b0ab), GalleryRgb(0x7a847e),
    GalleryRgb(0x173a2c), GalleryRgb(0x6fd3a6), GalleryRgb(0x2fa678),
    GalleryRgb(0x5c6660), GalleryRgb(0x4a524e), GalleryRgb(0xe0a84a),
    GalleryRgb(0x3a2e17), GalleryRgb(0xf07a66), GalleryRgb(0x3d211c)};

inline bool IsDeviceGalleryPage(std::string_view kind) {
  return kind == "allDevices" || kind == "assist" || kind == "favorites" ||
         kind == "portForward";
}

bool IsDeviceGalleryDark();
inline const DeviceGalleryPalette& GalleryColors() {
  return IsDeviceGalleryDark() ? kGalleryNight : kGalleryLight;
}
void ApplyGalleryTextBoxPalette(const MUXC::TextBox& field);

struct GalleryOutgoingSession {
  HWND owner = nullptr;
  std::string id;
  std::string name;
  int64_t connected_at = 0;

  bool operator==(const GalleryOutgoingSession& other) const {
    return owner == other.owner && id == other.id && name == other.name &&
           connected_at == other.connected_at;
  }
};
std::vector<GalleryOutgoingSession> GetGalleryOutgoingSessions();
void RefreshGallerySessions() noexcept;

MUXC::Button MakeGalleryButton(std::string_view label, double height,
                              WUI::Color background, double radius = 8.0);
void SetGalleryButtonLabel(const MUXC::Button& button, std::string_view label);
MUXS::Path MakeGalleryIcon(double size, std::wstring_view geometry,
                          WUI::Color color, double stroke = 0);
bool IsDeviceGalleryActive();
bool IsDeviceGalleryChinese();
void BeginDeviceGalleryAssist(std::optional<std::string> peer_id = {});

}  // namespace md_winui_internal
