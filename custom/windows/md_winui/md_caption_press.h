#pragma once

#include <cstdint>

namespace md_winui_internal {

// A press remains a click until the same pointer is held and dragged.
// Consume the gesture before handing control to the native move loop.
struct CaptionPress {
  enum class Action { Wait, Cancel, Move };

  void Begin(uint32_t id, uint64_t now, long x, long y) {
    pointer = id;
    started = now;
    origin_x = x;
    origin_y = y;
    pending = true;
  }

  bool Matches(uint32_t id) const { return pending && pointer == id; }
  void Clear() { pending = false; }

  Action Update(uint32_t id, uint64_t now, bool held, long x, long y,
                int threshold_x, int threshold_y) {
    if (!Matches(id)) return Action::Wait;
    if (!held) {
      Clear();
      return Action::Cancel;
    }
    const auto dx = int64_t{x} - origin_x;
    const auto dy = int64_t{y} - origin_y;
    if (now - started < 200 ||
        (dx > -threshold_x && dx < threshold_x &&
         dy > -threshold_y && dy < threshold_y)) {
      return Action::Wait;
    }
    Clear();
    return Action::Move;
  }

 private:
  bool pending = false;
  uint32_t pointer = 0;
  uint64_t started = 0;
  long origin_x = 0;
  long origin_y = 0;
};

}  // namespace md_winui_internal
