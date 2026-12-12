// Standalone C++17 gesture regression tests. No live desktop required.
#include "md_caption_press.h"
#include <cassert>

int main() {
  using md_winui_internal::CaptionPress;
  using Action = CaptionPress::Action;
  CaptionPress press;
  const auto move = [&](uint64_t time, long x, long y, bool held = true) {
    return press.Update(7, time, held, x, y, 4, 6);
  };

  // A released click must never arm a future hover or a different press.
  press.Begin(7, 100, 10, 10);
  press.Clear();
  assert(move(400, 100, 80, false) == Action::Wait);
  assert(move(401, 100, 80) == Action::Wait);

  // If release delivery was lost, the current button state still cancels.
  press.Begin(7, 500, 0, 0);
  assert(move(800, 100, 80, false) == Action::Cancel);
  assert(move(801, 100, 80) == Action::Wait);

  // Movement alone, elapsed time alone, jitter and other pointers all fail.
  press.Begin(7, 1000, 20, 20);
  assert(move(1199, 100, 80) == Action::Wait);
  assert(move(1200, 20, 20) == Action::Wait);
  assert(move(1201, 17, 25) == Action::Wait);
  assert(press.Update(8, 1202, true, 100, 80, 4, 6) == Action::Wait);
  assert(move(1203, 16, 20) == Action::Move);
  assert(move(1204, 15, 20) == Action::Wait);

  // Negative coordinates on secondary monitors and vertical drags.
  press.Begin(7, 2000, -400, -50);
  assert(move(2200, -400, -56) == Action::Move);
}
