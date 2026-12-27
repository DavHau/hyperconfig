#include "face.h"

#define HEART_RATE_MAX_AGE (20 * SECONDS_PER_MINUTE)
#define WEATHER_REFRESH (30 * SECONDS_PER_MINUTE)
#define WEATHER_RETRY (5 * SECONDS_PER_MINUTE)
#define WEATHER_MAX_AGE (3 * SECONDS_PER_HOUR)
#define WEATHER_KEY 1
#define HEART_RATE_KEY 2
#define WEATHER_VERSION 1
#define LOW_BATTERY 20

struct tm g_now;
const char *const DAY_SHORT[7] = {"SUN", "MON", "TUE", "WED", "THU", "FRI", "SAT"};
const char *const DAY_LONG[7] = {"Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"};
const char *const MONTH_SHORT[12] = {"JAN", "FEB", "MAR", "APR", "MAY", "JUN",
                                     "JUL", "AUG", "SEP", "OCT", "NOV", "DEC"};

static Window *s_window;
static Layer *s_layer;

// --- heart rate -----------------------------------------------------------------
static int s_bpm;
static time_t s_bpm_at;

int heart_rate(void) {
  const time_t age = time(NULL) - s_bpm_at;
  return s_bpm > 0 && age >= 0 && age < HEART_RATE_MAX_AGE ? s_bpm : 0;
}

// After a start (every return from a menu is one): the newest value known, no reading is
// needed first. The minute history alone is not enough, it can lack the latest reading.
typedef struct {
  int32_t bpm;
  int32_t at;
} SavedHeartRate;

static void heart_rate_save(void) {
  const SavedHeartRate saved = {.bpm = s_bpm, .at = (int32_t)s_bpm_at};
  if (s_bpm > 0) persist_write_data(HEART_RATE_KEY, &saved, sizeof(saved));
}

static void heart_rate_load(void) {
  SavedHeartRate saved;
  if (persist_get_size(HEART_RATE_KEY) == sizeof(saved)) {
    persist_read_data(HEART_RATE_KEY, &saved, sizeof(saved));
    s_bpm = saved.bpm;
    s_bpm_at = saved.at;
  }
  // A reading made while another app was open. The system gives no time for it, only 0 after
  // 15 minutes: count it as the oldest it can be.
  const int bpm = health_service_peek_current_value(HealthMetricHeartRateBPM);
  if (bpm > 0 && bpm != s_bpm) {
    const time_t oldest = time(NULL) - 15 * SECONDS_PER_MINUTE;
    s_bpm = bpm;
    if (s_bpm_at < oldest) s_bpm_at = oldest;
  }
}

static void heart_rate_from_history(void) {
  static HealthMinuteData minutes[HEART_RATE_MAX_AGE / SECONDS_PER_MINUTE];
  time_t end = time(NULL), start = end - HEART_RATE_MAX_AGE;
  const int n = health_service_get_minute_history(minutes, ARRAY_LENGTH(minutes), &start, &end);
  for (int i = n - 1; i >= 0; i--) {
    if (!minutes[i].is_invalid && minutes[i].heart_rate_bpm > 0) {
      if (start + i * SECONDS_PER_MINUTE <= s_bpm_at) return;  // the one we have is newer
      s_bpm = minutes[i].heart_rate_bpm;
      s_bpm_at = start + i * SECONDS_PER_MINUTE;
      return;
    }
  }
}

void __attribute__((weak)) face_heart_rate(int bpm) {}

static void on_health(HealthEventType event, void *context) {
  if (event != HealthEventHeartRateUpdate) return;
  const int bpm = health_service_peek_current_value(HealthMetricHeartRateRawBPM);
  if (bpm <= 0) return;  // not on the wrist: the last value stays until it is too old
  const bool changed = bpm != heart_rate();
  s_bpm = bpm;
  s_bpm_at = time(NULL);
  face_heart_rate(bpm);
  if (changed) layer_mark_dirty(s_layer);
}

// --- weather ----------------------------------------------------------------------
static Weather s_weather;
static time_t s_asked_at;

const Weather *weather(void) {
  const int32_t age = time(NULL) - s_weather.at;
  // A little ahead is fine: phone and watch clocks differ.
  return s_weather.version == WEATHER_VERSION && age > -SECONDS_PER_HOUR && age < WEATHER_MAX_AGE ? &s_weather
                                                                                                  : NULL;
}

static void ask_for_weather(void) {
  const time_t now = time(NULL);
  const int32_t age = now - s_weather.at, asked = now - s_asked_at;
  if (s_weather.version == WEATHER_VERSION && age >= 0 && age < WEATHER_REFRESH) return;
  if (asked >= 0 && asked < WEATHER_RETRY) return;
  if (!connection_service_peek_pebble_app_connection()) return;
  DictionaryIterator *out;
  if (app_message_outbox_begin(&out) != APP_MSG_OK) return;
  dict_write_uint8(out, MESSAGE_KEY_ASK, 1);
  if (app_message_outbox_send() == APP_MSG_OK) s_asked_at = now;
}

static void on_message(DictionaryIterator *in, void *context) {
  const Tuple *now = dict_find(in, MESSAGE_KEY_NOW), *high = dict_find(in, MESSAGE_KEY_HIGH),
              *low = dict_find(in, MESSAGE_KEY_LOW), *sky = dict_find(in, MESSAGE_KEY_SKY),
              *at = dict_find(in, MESSAGE_KEY_AT), *from = dict_find(in, MESSAGE_KEY_HOURS_FROM),
              *temps = dict_find(in, MESSAGE_KEY_HOUR_TEMP), *skies = dict_find(in, MESSAGE_KEY_HOUR_SKY);
  if (!now || !high || !low || !sky || !at || !from || !temps || !skies) return;
  if (temps->type != TUPLE_BYTE_ARRAY || temps->length != WEATHER_HOURS || skies->type != TUPLE_BYTE_ARRAY ||
      skies->length != WEATHER_HOURS) return;
  s_weather = (Weather){
      .version = WEATHER_VERSION,
      .now = now->value->int32,
      .high = high->value->int32,
      .low = low->value->int32,
      .sky = sky->value->int32,
      .at = at->value->int32,
      .hours_from = from->value->int32,
  };
  memcpy(s_weather.hour_temp, temps->value->data, WEATHER_HOURS);
  memcpy(s_weather.hour_sky, skies->value->data, WEATHER_HOURS);
  persist_write_data(WEATHER_KEY, &s_weather, sizeof(s_weather));
  layer_mark_dirty(s_layer);
}

// --- battery ------------------------------------------------------------------------
int battery_percent(void) { return battery_state_service_peek().charge_percent; }
bool battery_low(void) { return battery_percent() <= LOW_BATTERY; }

static void on_battery(BatteryChargeState state) { layer_mark_dirty(s_layer); }

// --- drawing ------------------------------------------------------------------------
typedef struct {
  uint8_t ch, w, h;
  int8_t x, y;
  uint8_t advance;
  uint16_t offset;
} Glyph;

struct Font {
  uint8_t count, cap;
  uint16_t unused;
  Glyph glyphs[];  // the pixels follow
};

Font *font_load(uint32_t resource) {
  const ResHandle h = resource_get_handle(resource);
  const size_t n = resource_size(h);
  Font *f = malloc(n);
  if (f && resource_load(h, (uint8_t *)f, n) != n) {
    free(f);
    f = NULL;
  }
  if (!f) APP_LOG(APP_LOG_LEVEL_ERROR, "no memory for font %d", (int)resource);
  return f;
}

static const Glyph *find(const Font *f, char ch) {
  for (int i = 0; f && i < f->count; i++) {
    if (f->glyphs[i].ch == (uint8_t)ch) return &f->glyphs[i];
  }
  return NULL;
}

int font_cap(const Font *f) { return f ? f->cap : 0; }

static int advance(const Font *f, char ch) {
  if (ch == ' ') return f ? f->cap * 2 / 5 : 0;
  const Glyph *g = find(f, ch);
  return g ? g->advance : 0;
}

int text_width(const Font *f, const char *s) {
  int w = 0;
  for (; *s; s++) w += advance(f, *s);
  return w;
}

static int width_of_digits(const Font *f, const char *s) {
  const size_t n = strlen(s);
  return text_width(f, s) - (n && s[n - 1] == '*' ? advance(f, '*') : 0);
}

static uint8_t blend(uint8_t under, uint8_t over, int a) {
  uint8_t out = 0xc0;
  for (int shift = 0; shift < 6; shift += 2) {
    const int u = (under >> shift) & 3, o = (over >> shift) & 3;
    out |= ((u * (3 - a) + o * a + 1) / 3) << shift;
  }
  return out;
}

static void draw_glyph(GBitmap *fb, const Font *f, const Glyph *g, int x, int y, GColor c) {
  const uint8_t *pixels = (const uint8_t *)&f->glyphs[f->count] + g->offset;
  const int stride = (g->w + 3) / 4, height = gbitmap_get_bounds(fb).size.h;
  x += g->x;
  y += g->y;
  for (int j = 0; j < g->h; j++) {
    if (y + j < 0 || y + j >= height) continue;
    const GBitmapDataRowInfo row = gbitmap_get_data_row_info(fb, y + j);
    const uint8_t *src = pixels + j * stride;
    for (int i = 0; i < g->w; i++) {
      const int a = (src[i / 4] >> (6 - 2 * (i % 4))) & 3;
      const int px = x + i;
      if (a == 0 || px < row.min_x || px > row.max_x) continue;
      row.data[px] = a == 3 ? c.argb : blend(row.data[px], c.argb, a);
    }
  }
}

int text_left(GContext *ctx, const Font *f, const char *s, int x, int y, GColor c) {
  GBitmap *fb = graphics_capture_frame_buffer(ctx);
  if (!fb) return x;
  for (; *s; s++) {
    const Glyph *g = find(f, *s);
    if (g) draw_glyph(fb, f, g, x, y, c);
    x += advance(f, *s);
  }
  graphics_release_frame_buffer(ctx, fb);
  return x;
}

int text_right(GContext *ctx, const Font *f, const char *s, int x, int y, GColor c) {
  return text_left(ctx, f, s, x - width_of_digits(f, s), y, c);
}

int text_center(GContext *ctx, const Font *f, const char *s, int x, int y, GColor c) {
  return text_left(ctx, f, s, x - width_of_digits(f, s) / 2, y, c);
}

void draw_sky(GContext *ctx, const Font *icons, int sky, int x, int y, GColor sun, GColor cloud, GColor drops) {
  const GColor colors[3] = {sun, cloud, drops};
  for (int layer = 0; layer < 3; layer++) {
    const char s[2] = {'A' + 3 * sky + layer, 0};
    text_left(ctx, icons, s, x, y, colors[layer]);
  }
}

void draw_no_sky(GContext *ctx, const Font *icons, int x, int y, GColor c) {
  draw_sky(ctx, icons, Cloudy, x, y, c, c, c);
}

int draw_battery(GContext *ctx, const Font *icons, const Font *f, int x, int y, GColor c) {
  char s[8];
  snprintf(s, sizeof(s), "%d%%", battery_percent());
  x -= text_width(f, s);
  text_left(ctx, f, s, x, y, c);
  x -= text_width(icons, "b") + 4;
  text_left(ctx, icons, "b", x, y + (font_cap(f) - font_cap(icons)) / 2, c);
  return x;
}

const char *degrees(char *buf, size_t n, bool known, int value) {
  if (known) {
    snprintf(buf, n, "%d*", value);
  } else {
    snprintf(buf, n, NO_DATA);
  }
  return buf;
}

const char *number_or_dash(char *buf, size_t n, int value) {
  if (value > 0) {
    snprintf(buf, n, "%d", value);
  } else {
    snprintf(buf, n, NO_DATA);
  }
  return buf;
}

// --- frame ----------------------------------------------------------------------------
static void on_draw(Layer *layer, GContext *ctx) {
  const time_t now = time(NULL);  // not the tick's: the clock may have been set since
  g_now = *localtime(&now);
  graphics_context_set_fill_color(ctx, face_background);
  graphics_fill_rect(ctx, layer_get_bounds(layer), 0, GCornerNone);
  face_draw(ctx, layer_get_unobstructed_bounds(layer));
}

static void on_minute(struct tm *now, TimeUnits changed) {
  layer_mark_dirty(s_layer);
  ask_for_weather();
}

static void on_area_changed(void *context) { layer_mark_dirty(s_layer); }

int main(void) {
  if (persist_get_size(WEATHER_KEY) == sizeof(s_weather)) {
    persist_read_data(WEATHER_KEY, &s_weather, sizeof(s_weather));
  }

  s_window = window_create();
  s_layer = window_get_root_layer(s_window);
  layer_set_update_proc(s_layer, on_draw);
  heart_rate_load();
  heart_rate_from_history();
  face_load();
  window_stack_push(s_window, false);

  tick_timer_service_subscribe(MINUTE_UNIT, on_minute);
  battery_state_service_subscribe(on_battery);
  health_service_events_subscribe(on_health, NULL);
  unobstructed_area_service_subscribe((UnobstructedAreaHandlers){.did_change = on_area_changed}, NULL);
  app_message_register_inbox_received(on_message);
  app_message_open(256, 32);
  // The phone sends the weather by itself when its script starts; see weather.js.

  app_event_loop();

  heart_rate_save();
  health_service_events_unsubscribe();
  battery_state_service_unsubscribe();
  tick_timer_service_unsubscribe();
  window_destroy(s_window);
}
