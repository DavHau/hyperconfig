#include "practice.h"

#include <string.h>

#define S(t) ((uint32_t)((t) * POINTER_RATE))
#define HANGING 900  // mg along the forearm

static void next(Practice *p) {
  p->lesson++;
  p->done = p->misses = 0;
  p->held = 0;
  p->since = p->n;
}

void practice_init(Practice *p, bool left_wrist) {
  memset(p, 0, sizeof(*p));
  p->left = left_wrist;
  pointer_init(&p->pointer, left_wrist);
  gesture_init(&p->gesture);
}

void practice_circle(const Practice *p, int *x, int *y) {
  *x = p->done ? SCREEN_W * 3 / 4 : SCREEN_W / 4;
  *y = p->done ? SCREEN_H / 4 : SCREEN_H * 3 / 4;
}

bool practice_needs_hint(const Practice *p) { return p->lesson != LEARNED && (p->misses >= 3 || p->n - p->since >= S(8)); }
bool practice_says_skipped(const Practice *p) { return p->n < p->skipped; }
bool practice_over(const Practice *p) { return p->lesson == LEARNED && !practice_says_skipped(p); }

void practice_skip(Practice *p) {
  if (p->lesson == LEARNED) return;
  next(p);
  p->skipped = p->n + S(3);
}

static void hit(Practice *p, int wanted) {
  if (p->lesson != LEARN_WRIST) p->taken = true;
  p->tick = true;
  p->misses = 0;
  p->since = p->n;
  if (++p->done >= wanted) next(p);
}

void practice_sample(Practice *p, const int16_t acc[3], const int16_t gyro[3], bool blind) {
  p->n++;
  if (p->lesson == LEARNED) return;
  if (p->n - p->since >= S(30)) {
    practice_skip(p);
    return;
  }
  if (p->lesson == LEARN_WRIST) {
    // Hanging down, gravity pulls towards the fingers; the watch's x axis points to them on the left wrist only
    const bool left = acc[0] > 0;
    p->held = (left ? acc[0] : -acc[0]) > HANGING ? p->held + 1 : 0;
    if (p->held < S(1)) return;
    p->left = left;
    pointer_init(&p->pointer, left);
    gesture_init(&p->gesture);
    hit(p, 1);
    return;
  }
  pointer_sample(&p->pointer, acc, gyro, false);
  const GestureKind g = gesture_sample(&p->gesture, &p->pointer, acc, blind);
  if (!p->pointer.level) return;
  if (g == GESTURE_TURN_HELD) gesture_settle(&p->gesture);  // nothing else ends it here
  if (p->lesson == LEARN_AIM) {
    if (!p->placed) {
      pointer_centre(&p->pointer);
      // `still` means an even speed, not a low one
      p->placed = p->pointer.pitch > -45 && p->pointer.still >= (int)S(0.3) && p->pointer.arm_speed < 5;
      if (p->placed) gesture_settle(&p->gesture);
      return;
    }
    int x, y;
    practice_circle(p, &x, &y);
    const float dx = p->pointer.x - x, dy = p->pointer.y - y;
    p->held = dx * dx + dy * dy < PRACTICE_REACH * PRACTICE_REACH ? p->held + 1 : 0;
    if (p->held >= S(0.3)) {
      p->held = 0;
      hit(p, PRACTICE_CIRCLES);
    }
    return;
  }
  const bool burst = p->lesson == LEARN_BURST;
  if (g == (burst ? GESTURE_CLICK : GESTURE_TURN)) hit(p, burst ? PRACTICE_BURSTS : PRACTICE_FLICKS);
  else if ((g == GESTURE_REJECT || g == GESTURE_TURN_HELD || g == GESTURE_TURN || g == GESTURE_CLICK) && p->misses < 255) p->misses++;
}
