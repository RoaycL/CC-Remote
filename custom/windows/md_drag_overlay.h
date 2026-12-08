// MyDesk: controlled side's drag-to-send panel (UU 被控时拖拽文件显示发送浮窗).
#pragma once

#include <flutter/binary_messenger.h>

namespace md_drag_overlay {

// Registers "mydesk/drag_overlay" on this engine. Only the connection
// manager's Dart side configures it; elsewhere the channel stays idle.
void Attach(flutter::BinaryMessenger* messenger);

}  // namespace md_drag_overlay
