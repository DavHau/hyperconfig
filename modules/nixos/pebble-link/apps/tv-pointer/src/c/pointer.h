#pragma once
// Arm movement to cursor movement. Plain C without Pebble calls, so the same file runs in the tests on the host.
#include <stdbool.h>
#include <stdint.h>

#define POINTER_RATE 100     // samples a second
#define POINTER_HISTORY 100  // one second
#define SCREEN_W 1920
#define SCREEN_H 1080

typedef struct { float x, y, z; } Vec;

typedef struct {
  int side;          // +1 watch on the left wrist, -1 on the right one
  float speed;       // 1 = normal
  Vec up;            // unit vector, in the watch's axes
  Vec bias;          // what the gyroscope shows at rest, degrees per second
  bool level;        // `up` is known
  // still detection, and with it the bias
  Vec lo, hi, sum;
  int n;
  int still;         // samples without movement
  // One Euro filter, one per axis, on the angle turned so far
  float raw[2], smooth[2], rate[2];
  float x, y;        // cursor, in pixels
  float past_edge[2];// degrees pushed beyond an edge, signed; 0 while the cursor is free
  float back[2];     // degrees turned back since, not yet enough to leave a scrolling edge
  float turned[2];   // degrees to the right and down since the start, never clamped
  float arm_speed;   // degrees per second, without the turn about the arm
  float roll_speed;  // degrees per second about the arm, palm up = positive
  float pitch;       // degrees above the horizon
  struct { float x, y, speed; } past[POINTER_HISTORY];
  uint32_t count;
} Pointer;

void pointer_init(Pointer *p, bool left_wrist);
void pointer_centre(Pointer *p);
// One sample: accelerometer in mg as the watch gives it, gyroscope in 1/32 degree per second. `hold` keeps the cursor.
void pointer_sample(Pointer *p, const int16_t acc[3], const int16_t gyro[3], bool hold);
void pointer_put(Pointer *p, float x, float y);
// Where he was aiming when a gesture began `ago` samples back; false if there is no such history.
bool pointer_aim(const Pointer *p, uint32_t ago, float *x, float *y);
