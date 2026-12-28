// Points at the TV with the forearm. remote.c decides what a movement means; this file brings the sensors in, sends the
// result to the phone, which passes it on to the TV, and shows the state. Messages: modules/nixos/tv-remote/pointer.
#include <pebble.h>

#include "gyro.h"
#include "practice.h"
#include "remote.h"

#define KEY_DATA 1
#define VERSION 1
#define SAMPLES 2           // per update: 20 ms
#define LATE_MS 500         // older clicks and keys are dropped, never delivered late
#define ALIVE_MS 700
#define ANSWER_MS 12000     // the TV's end needs a few seconds to start
#define SILENT_MS 1200      // nothing gets through to the phone
#define QUEUE 6
#define STIRS (10 * 32)         // 10 degrees a second: somebody wears it
#define NOBODY_MS (5 * 60000)   // the light is held and nothing moves: close
#define NOWHERE_MS (15 * 60000) // it moves, but nothing comes of it: started by accident
#define READ_MS 4000            // the first text after connecting
#define PERSIST_RIGHT_WRIST 1
#define PERSIST_PRACTISED 2

enum { HELLO = 1, MOVE, CLICK, SCROLL, KEY, STOP, ALIVE };
#define NO_FRAME 0x8000     // with x: the arm hasn't aimed yet, so the TV frames nothing
enum { STATE = 0x81, RESULT, PLAYS, STEERS };
enum { OFF, CONNECTING, READY_TV, TV_OFF, TV_GONE, REFUSED, OFFLINE, UNREACHABLE, NOT_ALLOWED, NO_PHONE };

typedef struct {
  uint8_t data[16];
  uint8_t size;
  uint32_t at;
} Message;

static Window *s_window;
static Layer *s_picture;
static TextLayer *s_word, *s_hint;
static AppTimer *s_dial_timer;
static Remote s_remote;
static Practice s_practice;
static bool s_practising;
static Message s_queue[QUEUE];
static uint8_t s_queued, s_session, s_link, s_clicks, s_tries;
static bool s_leaving, s_in_flight, s_in_flight_queued, s_gyro, s_focused = true, s_arrow_sent, s_vibrated, s_clicked;
static uint32_t s_gyro_next, s_dialled, s_last_sent, s_through, s_vibrated_at, s_blind_ms;
static uint16_t s_sent_x, s_sent_y;
static uint32_t s_ms, s_ready_at, s_no_gyro;  // s_ms counts samples: the clock may be set at any time
static bool s_gyro_lost;
static bool s_lit;
static uint32_t s_lit_at, s_progress, s_stirred;
static AppTimer *s_nobody_timer;

// Never runs backwards, also when the clock is set back: the TV's end would take what follows for late
static uint32_t now_ms(void) {
  static uint32_t last, ahead;
  time_t s;
  uint16_t ms;
  time_ms(&s, &ms);
  uint32_t now = (uint32_t)s * 1000 + ms + ahead;
  if (last && (int32_t)(now - last) < 0) {
    ahead += last - now;
    now = last;
  }
  return last = now;
}

static uint8_t *put16(uint8_t *p, uint16_t v) {
  p[0] = v;
  p[1] = v >> 8;
  return p + 2;
}

static uint8_t *head(uint8_t *p, uint8_t kind, uint32_t at) {
  *p++ = kind;
  *p++ = s_session;
  return put16(put16(p, at), at >> 16);
}

// 1: click, 2: back; long: the connection is gone. He looks at the TV, not at the watch.
static void vibrate(uint8_t times, uint32_t ms) {
  static uint32_t pulses[3];
  pulses[0] = pulses[2] = ms;
  pulses[1] = 90;
  vibes_enqueue_custom_pattern((VibePattern){.durations = pulses, .num_segments = times > 1 ? 3 : 1});
  s_vibrated = true;
  s_vibrated_at = now_ms();
  s_blind_ms = (times > 1 ? 2 * ms + 90 : ms) + 55;
}

// Unsigned, and never before the first time: the clock's upper half would look like a time to come
static bool motor_runs(uint32_t now) { return s_vibrated && now - s_vibrated_at < s_blind_ms; }

// ---- to the phone: one message at a time, the next after its confirmation

static bool transmit(const uint8_t *data, size_t size) {
  DictionaryIterator *out;
  if (app_message_outbox_begin(&out) != APP_MSG_OK) return false;
  dict_write_data(out, KEY_DATA, data, size);
  s_in_flight = app_message_outbox_send() == APP_MSG_OK;
  if (s_in_flight) s_last_sent = now_ms();
  return s_in_flight;
}

static void send(void) {
  if (s_in_flight || (s_link == OFF && !s_queued)) return;
  const uint32_t now = now_ms();
  while (s_queued && s_queue[0].data[0] != HELLO && s_queue[0].data[0] != STOP && now - s_queue[0].at > LATE_MS) {
    memmove(s_queue, s_queue + 1, --s_queued * sizeof(Message));
  }
  if (s_queued) {
    s_in_flight_queued = transmit(s_queue[0].data, s_queue[0].size);
    return;
  }
  if (s_link == CONNECTING && !s_leaving && now - s_last_sent >= ALIVE_MS) {
    uint8_t m[16];  // the phone and the TV's end take silence for a watch that is gone
    transmit(m, head(m, ALIVE, now) - m);
  }
  if (s_link != READY_TV || s_leaving) return;
  const bool arrow = s_focused && remote_arrow_shown(&s_remote);
  const uint16_t x = arrow ? (uint16_t)s_remote.pointer.x | (s_remote.moved ? 0 : NO_FRAME) : 0xffff, y = arrow ? s_remote.pointer.y : 0xffff;
  // Unchanged ones now and then as well: silence means the watch is gone
  if (arrow == s_arrow_sent && x == s_sent_x && y == s_sent_y && now - s_last_sent < ALIVE_MS) return;
  uint8_t m[16], *p = head(m, MOVE, now);
  p = put16(put16(p, x), y);
  if (transmit(m, p - m)) {
    s_arrow_sent = arrow;
    s_sent_x = x;
    s_sent_y = y;
  }
}

static void queue(const uint8_t *data, size_t size) {
  if (s_queued == QUEUE) return;
  Message *m = &s_queue[s_queued++];
  memcpy(m->data, data, size);
  m->size = size;
  m->at = now_ms();
  send();
}

static void next_message(void) {
  s_in_flight = false;
  if (s_leaving && s_in_flight_queued && s_queued && s_queue[0].data[0] == STOP) window_stack_pop_all(true);
  if (s_in_flight_queued && s_queued) memmove(s_queue, s_queue + 1, --s_queued * sizeof(Message));
  s_in_flight_queued = false;
  send();
}

static void sent(DictionaryIterator *it, void *context) {
  s_through = s_ms;
  next_message();
}

static void failed(DictionaryIterator *it, AppMessageResult reason, void *context) {
  // Not again at once; the next samples come here in 20 ms. A click may have arrived, so it doesn't go out twice.
  next_message();
}

static void act(const Action *a) {
  if (s_link != READY_TV) return;
  uint8_t m[16], *p;
  switch (a->kind) {
    case DO_CLICK:
      p = head(m, CLICK, now_ms());
      *p++ = ++s_clicks;
      p = put16(put16(put16(p, a->x), a->y), a->ago);
      break;
    case DO_KEY:
      p = head(m, KEY, now_ms());
      *p++ = ++s_clicks;
      *p++ = a->key;
      break;
    default:
      for (int i = 0; i < s_queued; i++) {
        if (s_queue[i].data[0] == SCROLL) return;  // the link is slower than the wheel
      }
      p = head(m, SCROLL, now_ms());
      p = put16(put16(p, a->x), a->y);
      *p++ = a->dx;
      *p++ = a->dy;
  }
  queue(m, p - m);
}

// ---- the link

static void show(void);
static void dial(void *context);

static void dial(void *context) {
  if (s_dial_timer && context != &s_dial_timer) app_timer_cancel(s_dial_timer);
  s_dial_timer = NULL;
  if (s_link == READY_TV || s_link == CONNECTING || s_leaving || s_practising || !s_gyro) return;
  if (!connection_service_peek_pebble_app_connection()) {  // phone() dials when it is back
    s_link = NO_PHONE;
    show();
    return;
  }
  s_session++;
  s_queued = 0;
  s_in_flight_queued = false;  // or its confirmation would take the greeting out of the queue
  s_link = CONNECTING;
  s_dialled = s_through = s_ms;
  s_remote.playing = UNKNOWN;
  s_remote.keys = false;
  s_arrow_sent = false;
  s_sent_x = 0;
  const uint8_t m[] = {HELLO, s_session, VERSION};
  queue(m, sizeof(m));
  show();
}

static void lost(uint8_t state) {
  static const uint16_t after[] = {1000, 3000, 6000, 12000, 30000};
  const bool was = s_link == READY_TV;
  s_link = state;
  s_queued = 0;
  s_in_flight_queued = false;
  remote_link(&s_remote, false);
  if (was) vibrate(1, 300);
  if (was && s_ms - s_ready_at > 10000) s_tries = 0;  // one that dies at once is not dialled ever again quickly
  // He is about to switch the TV on: never let him point at nothing for long
  const uint16_t pause = state == TV_OFF && after[s_tries] > 5000 ? 5000 : after[s_tries];
  if (!s_dial_timer) s_dial_timer = app_timer_register(pause, dial, &s_dial_timer);
  // Just switched on it may answer something else for a moment: no long wait then either
  if (s_tries + 1u < ARRAY_LENGTH(after)) s_tries++;
  if (state == TV_OFF && s_tries > 2) s_tries = 2;
  show();
}

static void phone(bool there) {
  if (s_leaving || s_practising) return;
  if (!there && (s_link == CONNECTING || s_link == READY_TV)) lost(NO_PHONE);
  if (there && s_link == NO_PHONE) dial(NULL);
}

static void received(DictionaryIterator *it, void *context) {
  const Tuple *t = dict_find(it, KEY_DATA);
  if (!t || t->type != TUPLE_BYTE_ARRAY || t->length < 3) return;
  const uint8_t *m = t->value->data;
  if (m[1] != s_session) return;
  if (m[0] == RESULT && t->length == 4 && m[3] == 0) s_clicked = true;
  if (m[0] == PLAYS && m[2] <= UNKNOWN) s_remote.playing = m[2];
  if (m[0] == STEERS) s_remote.keys = m[2] == 1;
  // The first word about an end is the reason, what follows only its consequence
  if (m[0] != STATE || (s_link != CONNECTING && s_link != READY_TV) || m[2] == s_link || m[2] > NOT_ALLOWED) return;
  if (m[2] == READY_TV) {
    s_link = READY_TV;
    s_ready_at = s_ms;
    remote_link(&s_remote, true);
    show();
  } else if (m[2] != CONNECTING) {
    lost(m[2]);
  }
}

static void gone(void *context) { window_stack_pop_all(true); }
static void light(bool news);

// Says goodbye first; without an answer the phone and the TV's end notice the silence
static void leave(void) {
  if (s_leaving) return;
  s_leaving = true;
  light(false);
  app_timer_register(400, gone, NULL);
  if (s_in_flight_queued) s_queued = 1;  // that one is on its way
  else s_queued = 0;
  const uint8_t m[] = {STOP, s_session};
  if (s_link != OFF) queue(m, sizeof(m));
}

// ---- the light: on as long as there is something to read. While pointing he looks at the TV, so there only a new text
// lights it, as the watch's settings say. If the app crashes, the firmware takes the light back.

static void nobody(void *context) {
  s_nobody_timer = NULL;
  leave();
}

static bool stirs(int16_t v) { return v > STIRS || v < -STIRS; }

// A timer, not a count of samples: they may stop coming
static void somebody(void) {
  if (s_nobody_timer) app_timer_cancel(s_nobody_timer);
  s_nobody_timer = s_lit ? app_timer_register(NOBODY_MS, nobody, NULL) : NULL;
  s_stirred = s_ms;
}

static void light(bool news) {
  static bool waiting;
  const bool hold = !s_leaving && (s_practising || !s_gyro || s_link != READY_TV || s_ms - s_ready_at < READ_MS);
  if (hold != s_lit) {
    s_lit = hold;
    waiting = false;
    s_progress = s_ms;
    somebody();
  } else if (!hold) {
    // The firmware measures the room's light first and stops the app for up to 200 ms: never amid a movement, it would lose a flick
    waiting = (waiting && s_remote.mode == PAUSED) || news;  // he points again: too late to be news
    const Remote *r = &s_remote;
    if (waiting && r->gesture.turn == FLAT && r->gesture.state == READY && r->n - r->rest_since >= POINTER_RATE * 3 / 10) {
      waiting = false;
      light_enable_interaction();
    }
    return;
  } else if (s_ms - s_lit_at < 2000) {
    return;
  }
  s_lit_at = s_ms;
  light_enable(hold);  // again now and then: a palm on the glass switches it off
}

// ---- samples

static void learned(void) {
  if (!s_practice.taken) {  // started by accident
    leave();
    return;
  }
  const bool left = s_practice.left;
  persist_write_bool(PERSIST_RIGHT_WRIST, !left);
  persist_write_bool(PERSIST_PRACTISED, true);
  s_practising = false;
  remote_init(&s_remote, left);
  dial(NULL);
}

static void goodbye(void) {
  if (s_link == CONNECTING || s_link == READY_TV) {
    s_queued = s_in_flight_queued ? 1 : 0;
    const uint8_t m[] = {STOP, s_session};
    queue(m, sizeof(m));
  }
  s_link = OFF;
  remote_link(&s_remote, false);
}

static void gyro_lost(void) {
  s_gyro = false;
  s_gyro_lost = true;
  s_practising = false;
  s_no_gyro = s_ms;
  goodbye();
  show();
}

static void moved(AccelData *acc, uint32_t n) {
  if (s_leaving) return;
  s_ms += n * 1000 / POINTER_RATE;
  if (s_lit && s_ms - s_progress > NOWHERE_MS) {
    leave();
    return;
  }
  if (!s_gyro) {  // long enough to read it
    if (s_ms - s_no_gyro > 30000) leave();
    return;
  }
  if (s_link == CONNECTING && s_ms - s_dialled > ANSWER_MS) lost(UNREACHABLE);
  // Not confirmed for so long: out of reach, before Bluetooth itself says so
  if ((s_link == CONNECTING || s_link == READY_TV) && s_ms - s_through > SILENT_MS) lost(NO_PHONE);
  GyroRawData gyro[SAMPLES + 4];
  uint32_t first = s_gyro_next;
  uint32_t got = gyro_service_read(s_gyro_next, gyro, SAMPLES + 4, &first);
  s_gyro_next = first + got;
  if (!got) {
    if (s_ms - s_no_gyro > 3000) gyro_lost();
    return;
  }
  s_no_gyro = s_ms;
  for (uint32_t i = 0; s_lit && i < got; i++) {
    if (s_ms - s_stirred >= 1000 && (stirs(gyro[i].x) || stirs(gyro[i].y) || stirs(gyro[i].z))) somebody();
  }
  const uint32_t now = now_ms();
  for (uint32_t i = 0; i < n; i++) {
    const int16_t a[3] = {acc[i].x, acc[i].y, acc[i].z};
    // The newest belong together; one too many or too few is spread
    const uint32_t k = got * (i + 1) / n;
    int32_t sum[3] = {0, 0, 0};
    const uint32_t from = got * i / n, count = k > from ? k - from : 1;
    for (uint32_t j = 0; j < count; j++) {
      const GyroRawData *g = &gyro[from + j < got ? from + j : got - 1];
      sum[0] += g->x;
      sum[1] += g->y;
      sum[2] += g->z;
    }
    const int16_t g[3] = {sum[0] / (int32_t)count, sum[1] / (int32_t)count, sum[2] / (int32_t)count};
    const bool blind = acc[i].did_vibrate || motor_runs(now);
    if (s_practising) practice_sample(&s_practice, a, g, blind);
    else remote_sample(&s_remote, a, g, blind);
  }
  if (s_practising) {
    if (s_practice.tick) {
      vibrate(1, 35);
      s_progress = s_ms;
    }
    s_practice.tick = false;
    if (practice_over(&s_practice)) learned();
    show();
    return;
  }
  if (s_focused) {
    for (int i = 0; i < s_remote.num_actions; i++) act(&s_remote.actions[i]);
    if (s_remote.tick && s_link == READY_TV) vibrate(s_remote.tick, 35);
  }
  s_remote.num_actions = 0;
  s_remote.tick = 0;
  if (s_remote.leave) {
    leave();
    return;
  }
  send();
  show();
}

static void focus(bool in) {
  s_focused = in;  // a notification or a call covers the app
  remote_pause(&s_remote);  // and when it closes as well: he raised the arm to read it
  send();
}

// ---- the picture

static const char *const s_words[] = {"Point at the TV", "Pointing", "Arrow hidden", "Pointer paused", "Volume", "Scrolling"};
static const char *const s_hints[] = {
    "Forearm there, then hold still.", "Burst open: click\nPalm flick: Back", "Move to show it.", "",
    "Arm up: louder\nArm down: quieter\nPalm down: done", "Move back to stop."};
static const char *const s_paused[] = {"Raise your arm to go on.\nPalm up, hold: volume", "Raise your arm to go on.\nPush past edge: scroll"};
static const char *const s_link_words[] = {"", "Connecting", "", "TV is off", "No TV", "TV refused", "Phone offline", "No server", "Not allowed", "No phone"};
static const char *const s_link_hints[] = {
    "", "Point your forearm at the TV.", "", "Switch it on, I'll keep trying.", "It doesn't answer. Trying again.", "It doesn't know our key. Tell Hermes.",
    "The phone has no network.", "som doesn't answer. Trying again.", "This phone isn't approved. Tell Hermes.", "Out of reach. Trying again."};

static const char *const s_lessons[] = {"Practice 1/4", "Practice 2/4", "Practice 3/4", "Practice 4/4", "Done"};
static const char *const s_lesson_texts[] = {
    "Let your arm hang down until it buzzes.", "Rest your elbow. Move the dot into the circle with your forearm.",
    "Hand loose, like holding an egg. Now burst it open.", "Palm flick: palm up and back, quickly.", ""};
static const char *const s_lesson_tips[] = {
    "Straight down, for a second.\nMiddle button: skip", "Bending the wrist does nothing.\nMiddle button: skip",
    "All fingers, fast and wide.\nMiddle button: skip", "The whole forearm, in one go.\nMiddle button: skip", ""};

static void draw_practice(GContext *ctx, GRect tv) {
  const int left = tv.origin.x + 8, top = tv.origin.y + 8;
  if (s_practice.lesson == LEARN_WRIST || s_practice.lesson >= LEARNED) {
    const GPoint c = grect_center_point(&tv);  // an arm pointing down
    graphics_draw_line(ctx, GPoint(c.x, c.y - 24), GPoint(c.x, c.y + 24));
    graphics_fill_circle(ctx, GPoint(c.x, c.y + 24), 6);
    return;
  }
  if (s_practice.lesson == LEARN_AIM) {
    int x, y;
    practice_circle(&s_practice, &x, &y);
    graphics_draw_circle(ctx, GPoint(left + x * 124 / SCREEN_W, top + y * 64 / SCREEN_H), 12);
    graphics_fill_circle(ctx, GPoint(left + (int)s_practice.pointer.x * 124 / SCREEN_W, top + (int)s_practice.pointer.y * 64 / SCREEN_H), 5);
    return;
  }
  const int n = s_practice.lesson == LEARN_BURST ? PRACTICE_BURSTS : PRACTICE_FLICKS;
  for (int i = 0; i < n; i++) {
    const GPoint c = GPoint(tv.origin.x + tv.size.w / 2 + 34 * i - 17 * (n - 1), tv.origin.y + tv.size.h / 2);
    if (i < s_practice.done) graphics_fill_circle(ctx, c, 12);
    else graphics_draw_circle(ctx, c, 12);
  }
}

static void draw(Layer *layer, GContext *ctx) {
  const GRect tv = GRect(30, 4, 140, 80);
  const bool on = s_practising || s_link == READY_TV;
  const Mode mode = s_remote.mode;
  graphics_context_set_stroke_width(ctx, 3);
  graphics_context_set_stroke_color(ctx, GColorBlack);
  graphics_context_set_fill_color(ctx, !on || s_practising ? GColorWhite : mode == POINTING ? GColorMintGreen : mode == VOLUME || mode == SCROLLING ? GColorPastelYellow : GColorWhite);
  graphics_fill_rect(ctx, tv, 6, GCornersAll);
  graphics_draw_round_rect(ctx, tv, 6);
  graphics_context_set_fill_color(ctx, GColorBlack);
  const GPoint c = grect_center_point(&tv);
  if (s_practising) {
    draw_practice(ctx, tv);
  } else if (!on) {
    if (s_link == CONNECTING) {
      for (int i = -1; i <= 1; i++) graphics_fill_circle(ctx, GPoint(c.x + 20 * i, c.y), 4);
    } else {  // crossed out
      graphics_draw_line(ctx, GPoint(c.x - 18, c.y - 18), GPoint(c.x + 18, c.y + 18));
      graphics_draw_line(ctx, GPoint(c.x - 18, c.y + 18), GPoint(c.x + 18, c.y - 18));
    }
  } else if (mode == PAUSED) {
    graphics_fill_rect(ctx, GRect(c.x - 16, c.y - 18, 10, 36), 0, GCornerNone);
    graphics_fill_rect(ctx, GRect(c.x + 6, c.y - 18, 10, 36), 0, GCornerNone);
  } else if (mode == VOLUME) {
    for (int i = 0; i < 4; i++) graphics_fill_rect(ctx, GRect(c.x - 24 + 13 * i, c.y + 16 - 9 * (i + 1), 9, 9 * (i + 1)), 0, GCornerNone);
  } else if (mode == SCROLLING) {
    const float *e = s_remote.pointer.past_edge;
    const int dx = e[0] > 1 ? 1 : e[0] < -1 ? -1 : 0, dy = dx ? 0 : e[1] < 0 ? -1 : 1;
    const GPoint tip = GPoint(c.x + 26 * dx, c.y + 26 * dy);
    graphics_draw_line(ctx, GPoint(c.x - 26 * dx, c.y - 26 * dy), tip);
    graphics_draw_line(ctx, tip, GPoint(tip.x - 12 * dx - 12 * dy, tip.y - 12 * dy - 12 * dx));
    graphics_draw_line(ctx, tip, GPoint(tip.x - 12 * dx + 12 * dy, tip.y - 12 * dy + 12 * dx));
  } else if (s_remote.keys && (mode == POINTING || mode == IDLE)) {  // a frame that moves four ways
    graphics_draw_rect(ctx, GRect(c.x - 14, c.y - 9, 28, 18));
    for (int i = 0; i < 4; i++) {
      const int dx = i == 0 ? 1 : i == 1 ? -1 : 0, dy = i == 2 ? 1 : i == 3 ? -1 : 0;
      const GPoint tip = GPoint(c.x + 32 * dx, c.y + 27 * dy);
      graphics_draw_line(ctx, tip, GPoint(tip.x - 7 * dx - 7 * dy, tip.y - 7 * dy - 7 * dx));
      graphics_draw_line(ctx, tip, GPoint(tip.x - 7 * dx + 7 * dy, tip.y - 7 * dy + 7 * dx));
    }
  } else if (mode == POINTING) {
    graphics_fill_circle(ctx, GPoint(tv.origin.x + 8 + (int)s_remote.pointer.x * 124 / SCREEN_W, tv.origin.y + 8 + (int)s_remote.pointer.y * 64 / SCREEN_H), 6);
  } else {
    graphics_draw_circle(ctx, c, 10);
  }
}

static void show(void) {
  static const char *shown_word, *shown_hint;
  static uint8_t slow, shown_done;
  const char *word, *hint;
  uint8_t done = 0;
  bool lively = false;
  if (!s_gyro) {
    word = "No gyroscope";
    hint = s_gyro_lost ? "It stopped. Restart the watch." : "This needs our own firmware.";
  } else if (s_practising) {
    const Lesson l = s_practice.lesson;
    word = practice_says_skipped(&s_practice) ? "Skipped" : s_lessons[l];
    hint = practice_says_skipped(&s_practice) ? "You can repeat it: hold the middle button." : (practice_needs_hint(&s_practice) ? s_lesson_tips : s_lesson_texts)[l];
    done = 1 + l * 8 + s_practice.done;
    lively = l == LEARN_AIM;
  } else if (s_link != READY_TV) {
    word = s_link_words[s_link];
    hint = s_link_hints[s_link];
  } else {
    const Mode mode = s_remote.mode;
    const bool film = s_remote.playing == PLAYING || s_remote.playing == HALTED;
    const bool selecting = s_remote.keys && (mode == POINTING || mode == IDLE);
    word = selecting ? "Selecting" : s_words[mode];
    hint = selecting ? "Arm: move selection\nBurst open: OK\nPalm flick: Back"
           : mode == PAUSED ? s_paused[(s_remote.n - s_remote.since) / (3 * POINTER_RATE) % ARRAY_LENGTH(s_paused)]
           : mode != POINTING ? s_hints[mode]
           : film ? (s_remote.playing == PLAYING ? "Burst open: play/pause\nPalm flick twice: Back" : "Burst open: play/pause\nPalm flick: Back") : s_clicked ? s_hints[mode] : "Burst on something.";
    lively = remote_arrow_shown(&s_remote);
    done = selecting ? 99 : 100 + mode;
  }
  const bool changed = word != shown_word || hint != shown_hint || done != shown_done;
  // While the TV listens he looks there: only the end of pointing is news. Not its beginning, which buzzes: lighting up
  // stops the app for a moment, and a quick flick would be lost.
  light(word != shown_word && (s_link != READY_TV || s_practising || word == s_words[PAUSED]));
  if (word != shown_word) text_layer_set_text(s_word, word);
  if (hint != shown_hint) text_layer_set_text(s_hint, hint);
  shown_word = word;
  shown_hint = hint;
  shown_done = done;
  if (changed || (lively && ++slow % (s_practising ? 4 : 10) == 0)) layer_mark_dirty(s_picture);
}

// ---- buttons: extras, nothing needs them

static void practise(void) {
  goodbye();  // nothing here may reach the TV
  s_tries = 0;
  practice_init(&s_practice, !persist_read_bool(PERSIST_RIGHT_WRIST));
  s_practising = true;
  s_progress = s_ms;
  show();
}

static void select(ClickRecognizerRef recognizer, void *context) {
  if (s_practising) {  // skip a lesson
    s_practice.taken = true;
    practice_skip(&s_practice);
    s_progress = s_ms;
    somebody();
    show();
    return;
  }
  if (s_remote.mode != POINTING || !s_remote.moved) return;
  act(&(Action){.kind = DO_CLICK, .x = s_remote.pointer.x, .y = s_remote.pointer.y});
}

static void back_button(ClickRecognizerRef recognizer, void *context) { leave(); }

static void up_down(ClickRecognizerRef recognizer, void *context) {
  act(&(Action){.kind = DO_KEY, .key = click_recognizer_get_button_id(recognizer) == BUTTON_ID_UP ? KEY_LOUDER : KEY_QUIETER});
}

static void hold_select(ClickRecognizerRef recognizer, void *context) {
  if (s_gyro && !s_practising) practise();
}

static void clicks(void *context) {
  window_single_click_subscribe(BUTTON_ID_SELECT, select);
  window_single_click_subscribe(BUTTON_ID_BACK, back_button);
  window_long_click_subscribe(BUTTON_ID_SELECT, 1000, hold_select, NULL);
  window_single_repeating_click_subscribe(BUTTON_ID_UP, 250, up_down);
  window_single_repeating_click_subscribe(BUTTON_ID_DOWN, 250, up_down);
}

static TextLayer *text(int y, int h, const char *font) {
  TextLayer *t = text_layer_create(GRect(4, y, 192, h));
  text_layer_set_font(t, fonts_get_system_font(font));
  text_layer_set_background_color(t, GColorClear);
  text_layer_set_text_alignment(t, GTextAlignmentCenter);
  layer_add_child(window_get_root_layer(s_window), text_layer_get_layer(t));
  return t;
}

int main(void) {
  remote_init(&s_remote, !persist_read_bool(PERSIST_RIGHT_WRIST));
  s_session = now_ms();
  s_window = window_create();
  s_picture = layer_create(GRect(0, 12, 200, 90));
  layer_set_update_proc(s_picture, draw);
  layer_add_child(window_get_root_layer(s_window), s_picture);
  s_word = text(104, 36, FONT_KEY_GOTHIC_28_BOLD);
  s_hint = text(142, 84, FONT_KEY_GOTHIC_24);
  window_set_click_config_provider(s_window, clicks);
  window_stack_push(s_window, true);

  app_message_register_inbox_received(received);
  app_message_register_outbox_sent(sent);
  app_message_register_outbox_failed(failed);
  app_message_open(64, 64);
  app_comm_set_sniff_interval(SNIFF_INTERVAL_REDUCED);
  accel_data_service_subscribe(SAMPLES, moved);
  accel_service_set_sampling_rate(ACCEL_SAMPLING_100HZ);
  s_gyro = gyro_service_enable(true);
  app_focus_service_subscribe(focus);
  connection_service_subscribe((ConnectionHandlers){.pebble_app_connection_handler = phone});
  if (s_gyro && persist_read_bool(PERSIST_PRACTISED)) dial(NULL);
  else if (s_gyro) practise();
  show();
  app_event_loop();

  if (s_lit) light_enable(false);
  gyro_service_enable(false);
  accel_data_service_unsubscribe();
  connection_service_unsubscribe();
  app_focus_service_unsubscribe();
  text_layer_destroy(s_word);
  text_layer_destroy(s_hint);
  layer_destroy(s_picture);
  window_destroy(s_window);
}
