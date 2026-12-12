// Standalone C++17 gesture regression tests. No live desktop required.
#include "md_caption_press.h"
#include <cassert>

int main() {
  using md_winui_internal::CaptionPress;
  using Action = CaptionPress::Action;
  CaptionPress press;
  const auto move = [&](long x, long y, bool held = true) {
    return press.Update(7, held, x, y, 4, 6);
  };

  // A released click must never arm a future hover or a different press.
  press.Begin(7, 10, 10);
  press.Clear();
  assert(move(100, 80, false) == Action::Wait);
  assert(move(100, 80) == Action::Wait);

  // If release delivery was lost, the current button state still cancels.
  press.Begin(7, 0, 0);
  assert(move(100, 80, false) == Action::Cancel);
  assert(move(100, 80) == Action::Wait);

  // A first move reaching the system threshold starts a drag immediately.
  press.Begin(7, 0, 0);
  assert(move(4, 0) == Action::Move);

  // Jitter and unrelated pointers must not start the drag.
  press.Begin(7, 20, 20);
  assert(move(20, 20) == Action::Wait);
  assert(move(17, 25) == Action::Wait);
  assert(press.Update(8, true, 100, 80, 4, 6) == Action::Wait);
  assert(move(16, 20) == Action::Move);
  assert(move(15, 20) == Action::Wait);

  // Negative coordinates on secondary monitors and vertical drags.
  press.Begin(7, -400, -50);
  assert(move(-400, -56) == Action::Move);
}
