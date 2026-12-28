#pragma once
// The first time: learning the movements with the watch in view, without any effect on the TV. Plain C, tested on the host.
#include "gesture.h"

typedef enum { LEARN_WRIST, LEARN_AIM, LEARN_BURST, LEARN_FLICK, LEARNED } Lesson;

typedef struct {
  Pointer pointer;
  Gesture gesture;
  Lesson lesson;
  uint8_t done, misses;  // of this lesson
  uint16_t held;         // samples on the circle, or with the arm hanging
  uint32_t n, since;     // samples; the last hit or the lesson's beginning
  uint32_t skipped;      // until then: say that a lesson was skipped
  bool left;             // the wrist, as the hanging arm shows it
  bool placed;           // the arm has come up: the dot starts in the middle
  bool tick;             // vibrate once, shortly
  bool taken;            // somebody is really practising: a hanging arm alone is no sign of that
} Practice;

#define PRACTICE_CIRCLES 2
#define PRACTICE_BURSTS 3
#define PRACTICE_FLICKS 2
#define PRACTICE_REACH 200  // pixels of the TV around a circle's middle

void practice_init(Practice *p, bool left_wrist);
void practice_sample(Practice *p, const int16_t acc[3], const int16_t gyro[3], bool blind);
void practice_skip(Practice *p);
// All done, and the word about a skipped lesson has been up long enough
bool practice_over(const Practice *p);
// The circle to hit now
void practice_circle(const Practice *p, int *x, int *y);
// Three misses in a row; without a hit (one too weak to be seen is no miss) text and tip take turns every 12 s.
// No lesson ever ends by time: he reads as long as he likes.
bool practice_needs_hint(const Practice *p);
bool practice_says_skipped(const Practice *p);
