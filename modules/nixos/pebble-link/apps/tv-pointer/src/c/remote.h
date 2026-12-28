#pragma once
// What the arm means: the states of the remote. Plain C, tested on the host; main.c brings samples in and messages out.
#include "gesture.h"

typedef enum { WAITING, POINTING, IDLE, PAUSED, VOLUME, SCROLLING } Mode;
typedef enum { NOT_PLAYING, PLAYING, HALTED, UNKNOWN } Playing;  // as the bridge says it
typedef enum { KEY_BACK = 1, KEY_PLAY_PAUSE, KEY_LOUDER, KEY_QUIETER, NOTE_AGAIN = 10 } Key;  // tv_pointer.py's KEYS

typedef struct {
  enum { DO_CLICK, DO_KEY, DO_SCROLL } kind;
  int16_t x, y;
  int16_t dx, dy;    // tenths of a wheel notch
  uint16_t ago;      // ms since the gesture began
  uint8_t key;
} Action;

typedef struct {
  Pointer pointer;
  Gesture gesture;
  Mode mode;
  Playing playing;
  uint32_t n, since;            // samples; when the mode began
  float usual_pitch;            // of the arm while pointing, slowly following
  float from[2];                // where the arm was when pointing began
  float rest[2];                // where it came to rest
  uint32_t rest_since, low_since, edge_since, last_step, back_asked;
  float past_turned[10][2], past_pitch[10];  // every 100 ms, the last second
  bool keys;                    // the app on the TV shows no arrow: the arm moves its own selection, a click is OK
  bool linked;                  // the TV listens; until then nothing begins
  bool swung, moved, back_pending;
  float volume_pitch;
  // out
  Action actions[4];
  uint8_t num_actions;
  uint8_t tick;                 // vibrate shortly, this often
  bool leave;                   // the arm has been down for long: close the app
} Remote;

void remote_init(Remote *r, bool left_wrist);
// One sample. Fills actions, tick and leave; the caller empties them. `blind`: the motor runs.
void remote_sample(Remote *r, const int16_t acc[3], const int16_t gyro[3], bool blind);
// Something else took over: nothing counts until the arm is raised again.
void remote_pause(Remote *r);
// The TV listens, or no longer does. After a break nothing goes on by itself.
void remote_link(Remote *r, bool up);
bool remote_arrow_shown(const Remote *r);
