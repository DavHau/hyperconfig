#include "gesture.h"

#include <string.h>

#define MS(t) ((uint32_t)(t) * POINTER_RATE / 1000)
#define ON_FACTOR 36.0f     // energy over the noise: 6 times in amplitude
#define ON_FLOOR 900.0f     // mg^2, however calm the arm was
#define NOISE_MAX 400.0f    // mg^2
#define STRONG 4900.0f      // mg^2, a click gets at least this far
#define ARM_MAX 30.0f       // degrees per second before the onset: faster is a movement, not aiming
#define DECIDE_MS 160
#define LOCK_MS 700         // after a gesture: the hand going back is none
#define SHORT_LOCK_MS 100
#define QUIET_MS 100
#define TWIST_MAX 200.0f    // degrees per second about the forearm: that begins a turn, a click stays below
#define TWIST_MIN 10.0f     // degrees
#define JOLT_ARM_MAX 40.0f  // degrees per second, mean while it is decided
#define TURN_MIN 60.0f
#define WILD 150.0f         // degrees per second of the arm just before: talking hands, no flick
#define TURN_START 20.0f    // more than this is a turn, never a click
#define TURN_LEAST_MS 250
#define TURN_HOLD_MS 950    // back sooner: quick
#define TURN_HOLD_MIN 45.0f
#define TURN_ARM_MAX 90.0f  // degrees per second, mean over the turn

static float absf(float v) { return v < 0 ? -v : v; }
static float minf(float a, float b) { return a < b ? a : b; }
static float maxf(float a, float b) { return a > b ? a : b; }

void gesture_init(Gesture *g) {
  memset(g, 0, sizeof(*g));
  g->noise = 25;
}

static void lock(Gesture *g, uint32_t ms) {
  g->state = LOCKED;
  g->locked_until = g->n + MS(ms);
  g->quiet_from = g->n;
}

static float shaking(Gesture *g, const int16_t acc[3]) {
  float e = 0;
  for (int i = 0; i < 3; i++) {
    if (g->n == 0) g->slow[i] = g->before[i] = acc[i];
    // The mean of two samples takes off the top of the band, the slow mean everything the arm itself does
    const float v = (acc[i] + g->before[i]) / 2;
    g->before[i] = acc[i];
    g->slow[i] += 0.33f * (v - g->slow[i]);
    const float high = v - g->slow[i];
    g->fast[i] += 0.33f * (high - g->fast[i]);
    e += (high - g->fast[i]) * (high - g->fast[i]);
  }
  return g->energy += 0.25f * (e - g->energy);
}

// Degrees, -180 to 180. Apps have no libm.
static float angle(float y, float x) {
  const float ax = absf(x), ay = absf(y), m = maxf(ax, ay);
  if (m == 0) return 0;
  const float q = minf(ax, ay) / m;
  float a = q * (45 + 15.64f * (1 - q));
  if (ay > ax) a = 90 - a;
  if (x < 0) a = 180 - a;
  return y < 0 ? -a : a;
}

static float wrapped(float d) { return d > 180 ? d - 360 : d < -180 ? d + 360 : d; }

// How far the palm is turned up from where it usually is. From gravity, not summed from the gyroscope: that one stops
// at 573 degrees per second, which the wearer's hand exceeds, and what is missing would never come back.
static void feel_roll(Gesture *g, const int16_t acc[3]) {
  for (int i = 0; i < 2; i++) {
    if (g->n == 0) g->down[i] = acc[i + 1];
    g->down[i] += 0.2f * (acc[i + 1] - g->down[i]);
  }
  const float y = g->down[0], z = -g->down[1];
  if (y * y + z * z < 400 * 400) return;  // the forearm hangs or points up: gravity says nothing about its roll
  const float now = angle(y, z);
  if (!g->known) g->usual = now;
  g->known = true;
  g->roll = wrapped(now - g->usual);
  // Another posture is followed slowly, or a short turn palm down would make the way back look like palm up
  const float follow = g->turn == RETURNING ? 0.04f : g->roll < 0 || g->turn == FLAT ? 0.01f : 0;
  g->usual = wrapped(g->usual + follow * g->roll);
}

void gesture_settle(Gesture *g) {
  g->known = false;
  g->roll = 0;
  g->turn = FLAT;
  g->turn_from = g->n;
  g->wild_at = 0;  // the arm was raised quickly, now he points
}

static GestureKind turning(Gesture *g, float arm) {
  const uint32_t t = g->n - g->turn_from;
  switch (g->turn) {
    case FLAT:
      // Swung sideways quickly the accelerometer shows a roll that is none: the gyroscope has to see some of it too
      if (g->roll < TURN_START || g->twist < TWIST_MIN) {
        g->turn_from = g->n;
        g->arm = 0;
      } else {
        g->turn = TURNING;
        g->peak = g->roll;
        g->wild = g->wild_at && g->n - g->wild_at < MS(500);
      }
      return GESTURE_NONE;
    case TURNING:
      g->peak = maxf(g->peak, g->roll);
      g->arm += arm;
      if (g->roll < TURN_START) {
        g->turn = FLAT;
        if (g->peak < TURN_MIN || t < MS(TURN_LEAST_MS) || g->arm >= TURN_ARM_MAX * t) return GESTURE_NONE;
        return g->wild ? GESTURE_REJECT : GESTURE_TURN;  // either way the hand's stop is no click
      }
      if (t < MS(TURN_HOLD_MS)) return GESTURE_NONE;
      g->turn = g->roll >= TURN_HOLD_MIN && g->arm < TURN_ARM_MAX * t ? HELD : RETURNING;
      return g->turn == HELD ? GESTURE_TURN_HELD : GESTURE_NONE;
    case HELD:
      if (g->roll > TURN_HOLD_MIN - 20) return GESTURE_NONE;
      g->turn = RETURNING;
      return GESTURE_TURN_END;
    default:  // on the way back, or simply another posture: then that is the usual one from now on
      if (absf(g->roll) < TURN_START / 2) g->turn = FLAT;
      return GESTURE_NONE;
  }
}

GestureKind gesture_sample(Gesture *g, const Pointer *p, const int16_t acc[3], bool blind) {
  const float e = shaking(g, acc), before = g->speeds[(g->n + 8) % 16];
  // Late, because the turn itself moves the arm before it is seen as one
  if (g->speeds[g->n % 16] > WILD) g->wild_at = g->n;
  g->speeds[g->n % 16] = p->arm_speed;
  feel_roll(g, acc);
  g->twist += p->roll_speed / POINTER_RATE - 0.02f * g->twist;
  g->n++;
  const GestureKind turn = turning(g, p->arm_speed);
  if (turn != GESTURE_NONE) {
    lock(g, LOCK_MS);
    return turn;
  }
  if (blind) {
    const bool was = g->state == CANDIDATE;
    if (g->state != LOCKED || g->locked_until < g->n + MS(SHORT_LOCK_MS)) lock(g, SHORT_LOCK_MS);
    return was ? GESTURE_REJECT : GESTURE_NONE;
  }
  const float on = maxf(g->noise * ON_FACTOR, ON_FLOOR);
  switch (g->state) {
    case READY:
      if (e < on) {
        g->noise += 0.01f * (minf(e, NOISE_MAX) - g->noise);
        return GESTURE_NONE;
      }
      if (before > ARM_MAX || g->turn != FLAT) {
        lock(g, SHORT_LOCK_MS);
        return GESTURE_NONE;
      }
      g->onset = g->n;
      g->swept = 0;
      g->strong = false;
      g->state = CANDIDATE;
      return GESTURE_ONSET;
    case CANDIDATE:
      g->swept += p->arm_speed;
      if (g->turn != FLAT || absf(p->roll_speed) > TWIST_MAX || g->swept > JOLT_ARM_MAX * MS(DECIDE_MS)) {
        lock(g, SHORT_LOCK_MS);
        return GESTURE_REJECT;
      }
      g->strong |= e > STRONG;
      if (g->n - g->onset < MS(DECIDE_MS)) return GESTURE_NONE;
      lock(g, g->strong ? LOCK_MS - DECIDE_MS : SHORT_LOCK_MS);
      return g->strong ? GESTURE_CLICK : GESTURE_REJECT;
    default:
      if (e > on) g->quiet_from = g->n;
      if (g->n >= g->locked_until && g->n - g->quiet_from >= MS(QUIET_MS)) g->state = READY;
      return GESTURE_NONE;
  }
}

uint32_t gesture_ago(const Gesture *g) { return g->n - g->onset; }
