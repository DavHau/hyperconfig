#include "remote.h"

#include <string.h>

// Times in samples
#define S(t) ((uint32_t)((t) * POINTER_RATE))
#define REST_RANGE 1.5f       // degrees: within this the arm rests, tremor included
#define PAUSE_DROP 25.0f
#define EDGE_GRIP 3.0f
#define EDGE_FULL 15.0f
#define SCROLL_EVERY S(0.1)
#define VOLUME_STEP 4.0f      // degrees

static float absf(float v) { return v < 0 ? -v : v; }
static float maxf(float a, float b) { return a > b ? a : b; }
static float apart(const float a[2], const float b[2]) { return maxf(absf(a[0] - b[0]), absf(a[1] - b[1])); }

static void enter(Remote *r, Mode mode) {
  r->mode = mode;
  r->since = r->n;
  r->low_since = r->edge_since = r->n;
}

static void start_pointing(Remote *r) {
  pointer_centre(&r->pointer);
  memcpy(r->from, r->pointer.turned, sizeof(r->from));
  // The swing that led here is over: seen again it would begin anew, and amid a flick end that
  for (int i = 0; i < 10; i++) memcpy(r->past_turned[i], r->pointer.turned, sizeof(r->from));
  r->usual_pitch = r->pointer.pitch;
  r->swung = r->moved = r->back_pending = false;
  r->rest_since = r->n;
  r->tick = 1;
  enter(r, POINTING);
  gesture_settle(&r->gesture);
}

void remote_init(Remote *r, bool left_wrist) {
  memset(r, 0, sizeof(*r));
  pointer_init(&r->pointer, left_wrist);
  gesture_init(&r->gesture);
  r->playing = UNKNOWN;
}

void remote_pause(Remote *r) {
  r->swung = false;
  // Paused already: the time until the app closes must go on, however often this comes
  if (r->mode != WAITING && r->mode != PAUSED) enter(r, PAUSED);
}

void remote_link(Remote *r, bool up) {
  r->linked = up;
  if (!up && r->mode != WAITING) remote_pause(r);
}

bool remote_arrow_shown(const Remote *r) { return r->mode == POINTING || r->mode == VOLUME || r->mode == SCROLLING; }

static void act(Remote *r, Action a) {
  if (r->num_actions < 4) r->actions[r->num_actions++] = a;
}

static void press(Remote *r, Key key) { act(r, (Action){.kind = DO_KEY, .key = key}); }

static bool film(const Remote *r) { return r->playing == PLAYING || r->playing == HALTED; }

static void stop_scrolling(Remote *r) {
  r->pointer.past_edge[0] = r->pointer.past_edge[1] = 0;
  r->tick = 1;
  enter(r, POINTING);
}

static void click(Remote *r) {
  r->back_pending = false;  // he did something else: the question is over
  if (r->mode == SCROLLING) {  // only stops it
    stop_scrolling(r);
    return;
  }
  if (r->mode != POINTING && r->mode != IDLE) return;
  r->tick = 1;
  if (r->keys) {  // he sees what is selected, so also without aiming and after a rest
    act(r, (Action){.kind = DO_CLICK, .x = r->pointer.x, .y = r->pointer.y, .ago = gesture_ago(&r->gesture) * 1000 / POINTER_RATE});
    return;
  }
  if (film(r) && (r->mode == IDLE || !r->moved)) {
    press(r, KEY_PLAY_PAUSE);
    return;
  }
  if (r->mode == IDLE) {  // he can't see what he would hit
    r->rest_since = r->n;
    enter(r, POINTING);
    return;
  }
  // Not moved yet: the TV frames nothing, so it clicks nothing and shakes the arrow
  float x, y;
  const uint32_t ago = gesture_ago(&r->gesture);
  if (!pointer_aim(&r->pointer, ago, &x, &y)) return;
  pointer_put(&r->pointer, x, y);
  act(r, (Action){.kind = DO_CLICK, .x = x, .y = y, .ago = ago * 1000 / POINTER_RATE});
}

static void back(Remote *r) {
  if (r->mode == SCROLLING) stop_scrolling(r);
  if (r->mode != POINTING && r->mode != IDLE) return;
  r->tick = 2;
  // His decision: once is enough everywhere, only a film that really plays takes two. Not known counts as not playing.
  if (r->playing == PLAYING && !(r->back_pending && r->n - r->back_asked < S(3))) {
    r->back_pending = true;
    r->back_asked = r->n;
    press(r, NOTE_AGAIN);
    return;
  }
  r->back_pending = false;
  press(r, KEY_BACK);
}

static void volume(Remote *r) {
  const float d = r->pointer.pitch - r->volume_pitch;
  if (r->n - r->last_step >= S(0.25) && absf(d) >= VOLUME_STEP) {
    press(r, d > 0 ? KEY_LOUDER : KEY_QUIETER);
    r->volume_pitch += d > 0 ? VOLUME_STEP : -VOLUME_STEP;
    r->last_step = r->n;
    r->tick = 1;
  }
  // With a steep arm gravity no longer tells whether the palm was turned back
  if (r->n - r->last_step > S(5) || absf(r->pointer.pitch) > 60) {
    gesture_settle(&r->gesture);  // the palm stays up: from now on that is how he holds it
    r->rest_since = r->n;
    enter(r, POINTING);
  }
}

static int16_t push(float past) {
  const float v = absf(past) < EDGE_GRIP ? 0 : 2 + (absf(past) - EDGE_GRIP) / (EDGE_FULL - EDGE_GRIP) * 8;
  return past < 0 ? -v : v;
}

static void scroll(Remote *r) {
  const Pointer *p = &r->pointer;
  const int16_t dx = push(p->past_edge[0]), dy = push(p->past_edge[1]);
  if (!dx && !dy) {
    enter(r, POINTING);
  } else if ((r->n - r->since) % SCROLL_EVERY == 0) {
    act(r, (Action){.kind = DO_SCROLL, .x = p->x, .y = p->y, .dx = dx, .dy = dy});
  }
}

void remote_sample(Remote *r, const int16_t acc[3], const int16_t gyro[3], bool blind) {
  Pointer *p = &r->pointer;
  // The hand shakes the arm: the cursor waits until a gesture and its way back are over
  const Gesture *h = &r->gesture;
  const bool after = h->state == LOCKED && h->strong && gesture_ago(h) < S(0.55);
  const bool free = (r->mode == POINTING || r->mode == SCROLLING) && h->state != CANDIDATE && h->turn == FLAT && !after;
  pointer_sample(p, acc, gyro, !free);
  const GestureKind g = gesture_sample(&r->gesture, p, acc, blind);
  r->n++;
  if (!p->level) return;

  // What the arm did lately
  const uint32_t slot = r->n / S(0.1) % 10;
  const float swing = r->n >= S(1) ? apart(p->turned, r->past_turned[slot]) : 0;
  const float raised = r->n >= S(1) ? p->pitch - r->past_pitch[slot] : 0;
  const float *lately = r->past_turned[(slot + 7) % 10];
  if (r->n % S(0.1) == 0) {
    memcpy(r->past_turned[slot], p->turned, sizeof(p->turned));
    r->past_pitch[slot] = p->pitch;
  }
  if (apart(p->turned, r->rest) > REST_RANGE) {
    memcpy(r->rest, p->turned, sizeof(r->rest));
    r->rest_since = r->n;
  }
  const uint32_t rested = r->n - r->rest_since;
  const bool still = rested >= S(0.3);

  switch (r->mode) {
    case WAITING:  // the forearm still lies across his chest: only after the swing to the TV
      if (apart(p->turned, r->from) > 30) r->swung = true;
      if (r->linked && still && (r->swung || r->n - r->since > S(2))) start_pointing(r);
      else if (r->n - r->since > S(180)) r->leave = true;
      return;
    case PAUSED:
      if (raised > 15) r->swung = true;
      if (!r->linked) r->swung = false;
      if (r->swung && rested > S(1.5)) r->swung = false;
      if (r->swung && still) start_pointing(r);
      if (r->n - r->since > (film(r) ? S(60) : S(180))) r->leave = true;
      return;
    default:
      break;
  }

  if (g == GESTURE_CLICK) {
    click(r);
    return;
  } else if (g == GESTURE_TURN) {
    back(r);
    return;
  } else if (g == GESTURE_TURN_HELD && r->moved && (r->mode == POINTING || r->mode == IDLE)) {
    r->volume_pitch = p->pitch;
    r->last_step = r->n;
    r->tick = 1;
    enter(r, VOLUME);
    return;
  } else if (g == GESTURE_TURN_HELD) {
    if (r->mode == SCROLLING) stop_scrolling(r);
    gesture_settle(&r->gesture);  // or the arrow would stand still until the palm is back
    return;
  } else if (g == GESTURE_TURN_END && r->mode == VOLUME) {
    r->rest_since = r->n;
    enter(r, POINTING);
    return;
  }
  if (r->mode == VOLUME) {
    volume(r);
    return;
  }

  if (h->turn == FLAT && apart(p->turned, r->from) > 5) r->moved = true;  // a turn of the palm is no aiming
  // Arm down: measured from where he pointed lately, not from the horizon
  if (p->pitch > r->usual_pitch - 10) r->usual_pitch += (p->pitch - r->usual_pitch) * (1.0f / S(3));
  if (p->pitch > r->usual_pitch - PAUSE_DROP) r->low_since = r->n;
  if (r->n - r->low_since >= S(0.4) || (r->mode != SCROLLING && rested >= S(8) && p->pitch < r->usual_pitch - 10) ||
      (r->mode == IDLE && r->n - r->since >= S(30))) {
    r->swung = false;
    enter(r, PAUSED);
    return;
  }

  if (r->mode == IDLE) {
    if (apart(p->turned, lately) > 3) {
      if (film(r)) {
        memcpy(r->from, lately, sizeof(r->from));
        r->moved = false;
      }
      enter(r, POINTING);
    }
    return;
  }
  if (swing > 60) r->swung = true;
  if (r->swung && still) {
    start_pointing(r);
    return;
  }
  if (r->mode == SCROLLING) {
    // Put down past the edge, or he reads: the arrow hides next, and a small movement brings it back
    if (rested >= S(15)) {
      r->usual_pitch = p->pitch;  // at the lower edge this is no arm put down
      stop_scrolling(r);
    } else {
      scroll(r);
    }
    return;
  }
  if (rested >= (r->playing == PLAYING ? S(3) : S(5))) {
    enter(r, IDLE);
    return;
  }
  // An arm on its way down passes the lower edge: that is no scrolling
  if (maxf(absf(p->past_edge[0]), absf(p->past_edge[1])) < EDGE_GRIP || r->low_since != r->n) r->edge_since = r->n;
  if (r->n - r->edge_since >= S(0.3)) {
    r->tick = 1;
    enter(r, SCROLLING);
  }
}
