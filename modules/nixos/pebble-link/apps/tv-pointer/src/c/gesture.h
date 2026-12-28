#pragma once
// Hand gestures out of the arm's own shaking and turning. Plain C, tested on the host.
// The numbers come from one recording of one wearer (48 jolts, 14 turns, 3 minutes of everyday movement).
#include "pointer.h"

typedef enum {
  GESTURE_NONE,
  GESTURE_ONSET,      // perhaps one: keep the cursor
  GESTURE_REJECT,     // it was none
  GESTURE_CLICK,      // the hand burst open or closed to a fist
  GESTURE_TURN,       // palm up and back, quickly
  GESTURE_TURN_HELD,  // palm up, and stays there
  GESTURE_TURN_END,   // back from there
} GestureKind;

typedef struct {
  float slow[3], fast[3];  // the band the hand shakes in lies between these two
  float before[3];
  float energy, noise;     // mg^2
  float down[2];           // gravity across the forearm, smoothed
  float usual;             // roll of the forearm lately, degrees
  bool known;              // it is
  float roll;              // degrees palm up from there
  float peak, arm;         // of the turn: largest roll, sum of the arm's speed
  float twist;             // degrees palm up by the gyroscope, of the last half second
  float swept;             // sum of the arm's speed since the onset
  float speeds[16];        // of the arm, the last 160 ms
  uint32_t wild_at;        // when the arm last moved too fast for a flick to follow
  bool wild;               // so within half a second before the turn began
  uint32_t n, onset, turn_from, quiet_from, locked_until;
  enum { READY, CANDIDATE, LOCKED } state;
  enum { FLAT, TURNING, HELD, RETURNING } turn;
  bool strong;
} Gesture;

void gesture_init(Gesture *g);
// The forearm's roll of now is the usual one: when pointing starts, however the arm came up.
void gesture_settle(Gesture *g);
// One sample, after pointer_sample. `blind`: the motor runs, or for another reason nothing counts.
GestureKind gesture_sample(Gesture *g, const Pointer *p, const int16_t acc[3], bool blind);
// Samples since the last onset.
uint32_t gesture_ago(const Gesture *g);
