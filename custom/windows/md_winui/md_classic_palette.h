#pragma once

#include "md_appearance.h"
#include "md_winui_internal.h"

namespace md_winui_internal {

// Keep neutral surfaces separate from white foregrounds on saturated tiles.
// The Classic layout retains its blue accents in both modes.
struct ClassicPalette {
  WUI::Color chrome = kColorChrome;
  WUI::Color chromeLine = kColorChromeLine;
  WUI::Color cardBorder = kColorCardBorder;
  WUI::Color winCardBorder = kColorWinCardBorder;
  WUI::Color divider = kColorDivider;
  WUI::Color toolSep = kColorToolSep;
  WUI::Color favRowBorder = kColorFavRowBorder;
  WUI::Color contentBg = kColorContentBg;
  WUI::Color selected = kColorSelected;
  WUI::Color hover = kColorHover;
  WUI::Color greyBtnHover = kColorGreyBtnHover;
  WUI::Color cardHover = kColorCardHover;
  WUI::Color favRowHover = kColorFavRowHover;
  WUI::Color pressed = kColorPressed;
  WUI::Color cardBg = kColorCardBg;
  WUI::Color favRowBg = kColorFavRowBg;
  WUI::Color fieldBorder = kColorFieldBorder;
  WUI::Color softBorder = kColorSoftBorder;
  WUI::Color outlineBorder = kColorOutlineBorder;
  WUI::Color accentSoft = kColorAccentSoft;
  WUI::Color sessionsBar = kColorSessionsBar;
  WUI::Color outlineHoverBg = kColorOutlineHoverBg;
  WUI::Color sessionsBorder = kColorSessionsBorder;
  WUI::Color textPrimary = kColorTextPrimary;
  WUI::Color textSecondary = kColorTextSecondary;
  WUI::Color textMuted = kColorTextMuted;
  WUI::Color actionDisabled = kColorActionDisabled;
  WUI::Color pillGrey = kColorPillGrey;
  WUI::Color greyBtn = kColorGreyBtn;
  WUI::Color offlineChipBg = kColorOfflineChipBg;
  WUI::Color signOutHoverBg = kColorSignOutHoverBg;
  WUI::Color signOutHoverBorder = kColorSignOutHoverBorder;
  WUI::Color onlineChipBg = kColorOnlineChipBg;
  WUI::Color surface = kColorWhite;
};

inline const ClassicPalette& Classic() {
  static const ClassicPalette light;
  static const auto dark = [] {
    ClassicPalette c;
    c.chrome = {255, 0x20, 0x25, 0x2d};
    c.chromeLine = {255, 0x39, 0x3f, 0x48};
    c.cardBorder = {255, 0x39, 0x3f, 0x48};
    c.winCardBorder = {255, 0x39, 0x3f, 0x48};
    c.divider = {255, 0x39, 0x3f, 0x48};
    c.toolSep = {255, 0x39, 0x3f, 0x48};
    c.favRowBorder = {255, 0x39, 0x3f, 0x48};
    c.contentBg = {255, 0x19, 0x1d, 0x24};
    c.selected = {255, 0x34, 0x47, 0x64};
    c.hover = {255, 0x36, 0x3e, 0x4b};
    c.greyBtnHover = {255, 0x36, 0x3e, 0x4b};
    c.cardHover = {255, 0x36, 0x3e, 0x4b};
    c.favRowHover = {255, 0x36, 0x3e, 0x4b};
    c.pressed = {255, 0x42, 0x4d, 0x5c};
    c.cardBg = {255, 0x25, 0x2b, 0x34};
    c.favRowBg = {255, 0x25, 0x2b, 0x34};
    c.fieldBorder = {255, 0x51, 0x5b, 0x69};
    c.softBorder = {255, 0x51, 0x5b, 0x69};
    c.outlineBorder = {255, 0x51, 0x5b, 0x69};
    c.accentSoft = {255, 0x1e, 0x35, 0x5a};
    c.sessionsBar = {255, 0x1e, 0x35, 0x5a};
    c.outlineHoverBg = {255, 0x1e, 0x35, 0x5a};
    c.sessionsBorder = {255, 0x32, 0x5b, 0x92};
    c.textPrimary = {255, 0xf1, 0xf4, 0xf9};
    c.textSecondary = {255, 0xca, 0xd1, 0xdd};
    c.textMuted = {255, 0xa4, 0xad, 0xbb};
    c.actionDisabled = {255, 0x87, 0x8f, 0x9c};
    c.pillGrey = {255, 0x33, 0x3b, 0x47};
    c.greyBtn = {255, 0x33, 0x3b, 0x47};
    c.offlineChipBg = {255, 0x33, 0x3b, 0x47};
    c.signOutHoverBg = {255, 0x4c, 0x24, 0x28};
    c.signOutHoverBorder = {255, 0x8c, 0x38, 0x39};
    c.onlineChipBg = {255, 0x19, 0x3a, 0x2c};
    c.surface = {255, 0x29, 0x2f, 0x38};
    return c;
  }();
  return IsDarkAppearance() ? dark : light;
}

}  // namespace md_winui_internal
