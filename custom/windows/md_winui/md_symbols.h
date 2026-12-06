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
    if (key == "pc") return L"\uE7F4";                  // TVMonitor
    if (key == "laptopcomputer") return L"\uE7F8";      // Laptop
    if (key == "square.grid.2x2") return L"\uF0E2";     // GridView
    if (key == "square.grid.2x2.fill") return L"\uF0E2";  // GridView
    if (key == "apple.logo") return L"\uE7F8";          // Laptop
    if (key == "iphone") return L"\uE8EA";              // CellPhone
    if (key == "candybarphone") return L"\uE8EA";       // CellPhone
    if (key == "terminal") return L"\uE756";            // CommandPrompt
    if (key == "terminal.fill") return L"\uE756";       // CommandPrompt
    if (key == "globe") return L"\uE774";               // Globe
    if (key == "person.fill") return L"\uE77B";         // Contact
    if (key == "person.2") return L"\uE716";            // People
    if (key == "person.2.fill") return L"\uE716";       // People
    if (key == "person.line.dotted.person.fill") return L"\uE8F2";  // Remote
    if (key == "bookmark") return L"\uE734";            // FavoriteStar
    if (key == "bookmark.fill") return L"\uE735";       // FavoriteStarFill
    if (key == "chevron.up") return L"\uE70E";          // ChevronUp
    if (key == "chevron.down") return L"\uE70D";        // ChevronDown
    if (key == "chevron.right") return L"\uE76C";       // ChevronRight
    if (key == "rectangle.on.rectangle") return L"\uE8F2";  // Remote
    if (key == "arrow.up.left.and.arrow.down.right") return L"\uE740";  // FullScreen
    if (key == "arrow.clockwise") return L"\uE72C";     // Refresh
    if (key == "arrow.right") return L"\uE72A";         // Forward
    if (key == "arrow.up.right") return L"\uE8A7";      // OpenInNewWindow
    if (key == "arrow.left.arrow.right") return L"\uE8AB";  // Switch
    if (key == "person.crop.circle") return L"\uE77B";  // Contact
    if (key == "person.crop.circle.fill") return L"\uE77B";  // Contact
    if (key == "person.crop.circle.badge.checkmark") return L"\uE8FA";  // AddFriend
    if (key == "rectangle.portrait.and.arrow.right") return L"\uF3B1";  // SignOut
    if (key == "line.3.horizontal") return L"\uE700";   // GlobalNavButton
    if (key == "gearshape") return L"\uE713";           // Setting
    if (key == "gearshape.fill") return L"\uE713";      // Setting
    if (key == "gear") return L"\uE713";                // Setting
    if (key == "server.rack") return L"\uE774";         // Globe / Server
    if (key == "lock") return L"\uE72E";                // Lock
    if (key == "lock.fill") return L"\uE72E";           // Lock
    if (key == "lock.open") return L"\uE785";           // Unlock
    if (key == "lock.open.fill") return L"\uE785";      // Unlock
    if (key == "lock.shield") return L"\uEA18";         // Shield
    if (key == "shield") return L"\uEA18";              // Shield
    if (key == "shield.fill") return L"\uEA18";         // Shield
    if (key == "arrow.down.circle") return L"\uE896";   // Download
    if (key == "info.circle") return L"\uE946";         // Info
    if (key == "info.circle.fill") return L"\uE946";    // Info
    if (key == "checkmark") return L"\uE73E";           // CheckMark
    if (key == "checkmark.circle.fill") return L"\uE930";  // Completed
    if (key == "exclamationmark.circle.fill") return L"\uE783";  // Error
    if (key == "questionmark.circle.fill") return L"\uE9CE";  // Unknown
    if (key == "exclamationmark.triangle.fill") return L"\uE7BA";  // Warning
    if (key == "xmark") return L"\uE711";               // Cancel
    if (key == "pencil") return L"\uE70F";              // Edit
    if (key == "key") return L"\uE8D7";                 // Permissions (Key)
    if (key == "star") return L"\uE734";                // FavoriteStar
    if (key == "star.fill") return L"\uE735";           // FavoriteStarFill
    if (key == "star.slash") return L"\uE8D9";          // Unfavorite
    if (key == "doc.on.doc") return L"\uE8C8";          // Copy
    if (key == "doc.on.clipboard") return L"\uE77F";    // Paste
    if (key == "trash") return L"\uE74D";               // Delete
    if (key == "ellipsis") return L"\uE712";            // More
    if (key == "network") return L"\uE774";             // Globe
    if (key == "keyboard") return L"\uE765";            // KeyboardClassic
    if (key == "folder") return L"\uE8B7";              // Folder
    if (key == "play.rectangle") return L"\uE890";      // View
    if (key == "video") return L"\uE714";               // Video
    if (key == "power") return L"\uE7E8";               // PowerButton
    if (key == "power.circle") return L"\uE7E8";        // PowerButton
    if (key == "plus.rectangle.on.rectangle") return L"\uE8A7";  // OpenInNewWindow
    if (key == "wifi") return L"\uE701";                // Wifi
    if (key == "eye") return L"\uE7B3";                 // RedEye
    if (key == "eye.slash") return L"\uED1A";           // Hide
    if (key == "camera") return L"\uE722";              // Camera
    if (key == "photo") return L"\uE91B";               // Picture
    if (key == "person") return L"\uE77B";              // Contact
    if (key == "chevron.left") return L"\uE76B";        // ChevronLeft
    if (key == "speaker.wave.2") return L"\uE767";      // Volume
    if (key == "speaker.slash") return L"\uE74F";       // Mute
    if (key == "slider.horizontal.3") return L"\uE9E9";  // Equalizer
    if (key == "arrow.down.right.and.arrow.up.left") return L"\uE73F";  // BackToWindow
    if (key == "arrow.counterclockwise") return L"\uE777";  // UpdateRestore
    if (key == "cursorarrow") return L"\uE962";         // TouchPointer
    if (key == "message") return L"\uE8BD";             // Message
    if (key == "bubble.left") return L"\uE8BD";         // Message
    if (key == "record.circle") return L"\uE7C8";       // Record
    if (key == "wrench") return L"\uE90F";              // Repair
    if (key == "wrench.and.screwdriver") return L"\uE90F";  // Repair
    if (key == "minus.circle") return L"\uE738";        // Remove
    if (key == "plus.circle") return L"\uE710";         // Add
    if (key == "bell") return L"\uEA8F";                // Ringer
    if (key == "magnifyingglass") return L"\uE721";     // Search
    if (key == "link") return L"\uE71B";                // Link
    if (key == "square.and.arrow.up") return L"\uE72D";  // Share
    if (key == "rectangle.inset.filled.and.person.filled") return L"\uE7F4";  // TVMonitor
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
