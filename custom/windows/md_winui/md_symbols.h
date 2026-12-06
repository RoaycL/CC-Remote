#pragma once

#include <string_view>

// Maps SF Symbol names emitted by Dart (home_shell.dart, md_shell.dart,
// top_bar.dart, server_settings_page.dart) to code points present in BOTH
// Segoe Fluent Icons (Win11) and Segoe MDL2 Assets (Win10 1809+).
inline const wchar_t* MdMapSfSymbol(std::string_view name,
                                    std::string_view fallback = {}) {
  auto lookup = [](std::string_view key) -> const wchar_t* {
    if (key == "macbook.and.iphone") return L"\uE770";  // Devices2
    if (key == "desktopcomputer") return L"\uE7F4";     // TVMonitor
    if (key == "display") return L"\uE7F4";             // TVMonitor
    if (key == "square.grid.2x2.fill") return L"\uF0E2";  // GridView
    if (key == "apple.logo") return L"\uE7F8";          // Laptop
    if (key == "iphone") return L"\uE8EA";              // CellPhone
    if (key == "candybarphone") return L"\uE8EA";       // CellPhone
    if (key == "terminal.fill") return L"\uE756";       // CommandPrompt
    if (key == "person.2") return L"\uE716";            // People
    if (key == "person.2.fill") return L"\uE716";       // People
    if (key == "person.line.dotted.person.fill") return L"\uE8F2";  // Remote
    if (key == "bookmark.fill") return L"\uE735";       // FavoriteStarFill
    if (key == "chevron.up") return L"\uE70E";          // ChevronUp
    if (key == "chevron.down") return L"\uE70D";        // ChevronDown
    if (key == "rectangle.on.rectangle") return L"\uE8F2";  // Remote
    if (key == "arrow.up.left.and.arrow.down.right") return L"\uE740";  // FullScreen
    if (key == "arrow.clockwise") return L"\uE72C";     // Refresh
    if (key == "person.crop.circle") return L"\uE77B";  // Contact
    if (key == "person.crop.circle.fill") return L"\uE77B";  // Contact
    if (key == "rectangle.portrait.and.arrow.right") return L"\uF3B1";  // SignOut
    if (key == "line.3.horizontal") return L"\uE700";   // GlobalNavButton
    if (key == "gearshape") return L"\uE713";           // Setting
    if (key == "server.rack") return L"\uE774";         // Globe / Server
    if (key == "lock") return L"\uE72E";                // Lock
    if (key == "arrow.down.circle") return L"\uE896";   // Download
    if (key == "info.circle") return L"\uE946";         // Info
    if (key == "pencil") return L"\uE70F";              // Edit
    if (key == "key") return L"\uE8D7";                 // Permissions (Key)
    if (key == "star") return L"\uE734";                // FavoriteStar
    if (key == "star.fill") return L"\uE735";           // FavoriteStarFill
    if (key == "star.slash") return L"\uE8D9";          // Unfavorite
    if (key == "doc.on.doc") return L"\uE8C8";          // Copy
    if (key == "trash") return L"\uE74D";               // Delete
    if (key == "ellipsis") return L"\uE712";            // More
    if (key == "network") return L"\uE774";             // Globe
    if (key == "keyboard") return L"\uE765";            // KeyboardClassic
    return nullptr;
  };

  if (const wchar_t* hit = lookup(name)) {
    return hit;
  }
  if (!fallback.empty()) {
    if (const wchar_t* hit = lookup(fallback)) {
      return hit;
    }
  }
  return L"\uE7F4";
}
