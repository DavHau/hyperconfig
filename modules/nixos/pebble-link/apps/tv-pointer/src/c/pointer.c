#include "pointer.h"

#include <string.h>

// Starting values, to be tuned on the arm.
#define DT (1.0f / POINTER_RATE)
#define RAD 0.01745329f
#define PX_PER_DEGREE 48.0f     // 40 degrees for the full width
#define GYRO_SIGN -1.0f         // the accelerometer's axes point down, and the gyroscope is decoded with them
#define UP_TIME_S 1.0f          // how fast gravity corrects "up"
#define BIAS_WINDOW 100
#define BIAS_RANGE 1.5f         // degrees per second
#define BIAS_MAX 5.0f           // more than this is a movement, whatever it looks like
#define EDGE_MAX 15.0f          // degrees
#define EDGE_GRIP 3.0f          // pushed this far the edge scrolls: a tremor must not let go of it

static float absf(float v) { return v < 0 ? -v : v; }
static float clampf(float v, float lo, float hi) { return v < lo ? lo : v > hi ? hi : v; }
static float minf(float a, float b) { return a < b ? a : b; }
static float maxf(float a, float b) { return a > b ? a : b; }

// Apps have no libm
static float rootf(float v) {
  if (v <= 0) return 0;
  union { float f; uint32_t i; } g = {v};
  g.i = (g.i >> 1) + 0x1fbd1df5;
  for (int k = 0; k < 3; k++) g.f = 0.5f * (g.f + v / g.f);
  return g.f;
}

static float asin_degrees(float v) {
  const float a = absf(clampf(v, -1, 1));
  const float r = 90 - rootf(1 - a) * (89.9994f + a * (-12.1532f + a * (4.2550f - a * 1.0731f)));
  return v < 0 ? -r : r;
}

static Vec cross(Vec a, Vec b) { return (Vec){a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x}; }
static float dot(Vec a, Vec b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
static Vec scaled(Vec a, float k) { return (Vec){a.x * k, a.y * k, a.z * k}; }
static Vec add(Vec a, Vec b) { return (Vec){a.x + b.x, a.y + b.y, a.z + b.z}; }
static float length(Vec a) { return rootf(dot(a, a)); }

void pointer_init(Pointer *p, bool left_wrist) {
  memset(p, 0, sizeof(*p));
  p->side = left_wrist ? 1 : -1;
  p->speed = 1;
  pointer_centre(p);
}

void pointer_centre(Pointer *p) {
  p->x = SCREEN_W / 2;
  p->y = SCREEN_H / 2;
  p->past_edge[0] = p->past_edge[1] = p->back[0] = p->back[1] = 0;
  p->count = 0;  // never rewind to before this
}

void pointer_put(Pointer *p, float x, float y) {
  p->x = clampf(x, 0, SCREEN_W - 1);
  p->y = clampf(y, 0, SCREEN_H - 1);
}

static void learn_bias(Pointer *p, Vec w) {
  if (p->n == 0) {
    p->lo = p->hi = w;
    p->sum = (Vec){0, 0, 0};
  }
  p->lo = (Vec){minf(p->lo.x, w.x), minf(p->lo.y, w.y), minf(p->lo.z, w.z)};
  p->hi = (Vec){maxf(p->hi.x, w.x), maxf(p->hi.y, w.y), maxf(p->hi.z, w.z)};
  p->sum = add(p->sum, w);
  p->n++;
  if (maxf(p->hi.x - p->lo.x, maxf(p->hi.y - p->lo.y, p->hi.z - p->lo.z)) > BIAS_RANGE) {
    p->n = 0;
    p->still = 0;
    return;
  }
  p->still++;
  if (p->n < BIAS_WINDOW) return;
  const Vec mean = scaled(p->sum, 1.0f / p->n);
  p->n = 0;
  if (maxf(absf(mean.x), maxf(absf(mean.y), absf(mean.z))) < BIAS_MAX) {
    p->bias = add(p->bias, scaled(add(mean, scaled(p->bias, -1)), 0.5f));
  }
}

static float gain(float v) {
  const float k = v < 5 ? 0.5f : v < 25 ? 0.5f + (v - 5) / 20 * 0.5f : v < 120 ? 1 + (v - 25) / 95 * 0.6f : 1.6f;
  return PX_PER_DEGREE * k;
}

static float alpha(float cutoff) {
  const float t = 2 * 3.14159265f * cutoff * DT;
  return t / (1 + t);
}

static void move(float *at, float *past, float *back, float d, float px, float size) {
  if (*past != 0) {
    if ((d > 0) == (*past > 0)) {
      const float left = absf(d) - *back;
      *back = maxf(0, -left);
      if (left > 0) *past = clampf(*past + (d > 0 ? left : -left), -EDGE_MAX, EDGE_MAX);
      return;
    }
    // Below the grip the way back moves the cursor at once, else after as much again
    *back += absf(d);
    if (absf(*past) >= EDGE_GRIP && *back < EDGE_GRIP) return;
    *past = *back = 0;
  }
  const float to = *at + d * px;
  *at = clampf(to, 0, size - 1);
  if (to != *at) *past = (to - *at) / px;
}

void pointer_sample(Pointer *p, const int16_t acc[3], const int16_t gyro[3], bool hold) {
  const Vec a = {acc[0] / 1000.0f, acc[1] / 1000.0f, acc[2] / 1000.0f};
  Vec w = {gyro[0] * GYRO_SIGN / 32, gyro[1] * GYRO_SIGN / 32, gyro[2] * GYRO_SIGN / 32};
  learn_bias(p, w);
  w = add(w, scaled(p->bias, -1));

  // Up: turned along with the watch, pulled towards gravity while nothing else accelerates it
  const float g = length(a);
  if (!p->level) {
    if (absf(g - 1) > 0.15f) return;
    p->up = scaled(a, -1 / g);
    p->level = true;
  }
  p->up = add(p->up, scaled(cross(p->up, w), RAD * DT));
  const float trust = clampf(1 - absf(g - 1) / 0.15f, 0, 1);
  if (trust > 0) p->up = add(p->up, scaled(add(scaled(a, -1 / g), scaled(p->up, -1)), trust * DT / UP_TIME_S));
  p->up = scaled(p->up, 1 / length(p->up));

  // How the direction of the forearm turns; a turn about the forearm itself moves nothing
  const Vec hand = {p->side, 0, 0};
  const Vec side = cross(hand, p->up);
  const float flat = length(side);
  float v[2] = {0, 0};
  p->pitch = asin_degrees(p->side * p->up.x);
  // The thumb is on the 6 o'clock side of the watch on either wrist, and palm up lifts it: a turn against x
  p->roll_speed = -w.x;
  if (flat > 0.35f) {
    const Vec right = scaled(side, 1 / flat), above = cross(right, hand), turn = cross(w, hand);
    v[0] = dot(turn, right);
    v[1] = -dot(turn, above);
  }
  const float speed = rootf(v[0] * v[0] + v[1] * v[1]);
  p->arm_speed += 0.3f * (speed - p->arm_speed);

  float d[2];
  for (int i = 0; i < 2; i++) {
    p->raw[i] += v[i] * DT;
    p->turned[i] += v[i] * DT;
    p->rate[i] += alpha(1) * (v[i] - p->rate[i]);
    d[i] = alpha(1 + 0.25f * absf(p->rate[i])) * (p->raw[i] - p->smooth[i]);
    p->smooth[i] += d[i];
    // Angles since the start would lose their last digits. What the filter still owes at a hold is dropped, or
    // the cursor would jump when it goes on.
    p->raw[i] = hold ? 0 : p->raw[i] - p->smooth[i];
    p->smooth[i] = 0;
  }
  const float px = gain(p->arm_speed) * p->speed;
  if (!hold) {
    move(&p->x, &p->past_edge[0], &p->back[0], d[0], px, SCREEN_W);
    move(&p->y, &p->past_edge[1], &p->back[1], d[1], px, SCREEN_H);
  }
  const uint32_t at = p->count++ % POINTER_HISTORY;
  p->past[at].x = p->x;
  p->past[at].y = p->y;
  p->past[at].speed = hold ? 1e9f : rootf(d[0] * d[0] + d[1] * d[1]) * px * POINTER_RATE;
}

bool pointer_aim(const Pointer *p, uint32_t ago, float *x, float *y) {
  if (ago >= POINTER_HISTORY || ago >= p->count) return false;
  const uint32_t onset = p->count - 1 - ago;
  uint32_t best = onset;
  if (p->past[onset % POINTER_HISTORY].speed < 100) {
    // The calmest moment of the 250 ms before, without the last 25: Myopoint's rule
    const uint32_t oldest = p->count > POINTER_HISTORY ? p->count - POINTER_HISTORY : 0;
    for (uint32_t back = 3; back <= 25 && onset >= oldest + back; back++) {
      if (p->past[(onset - back) % POINTER_HISTORY].speed <= p->past[best % POINTER_HISTORY].speed) best = onset - back;
    }
  }
  *x = p->past[best % POINTER_HISTORY].x;
  *y = p->past[best % POINTER_HISTORY].y;
  return true;
}
