// A plain digital face to start from: time, date, heart rate, battery.
// Everything is drawn in draw(); change it there, then `pebble-workshop try example`.
#include <pebble.h>

#define BACKGROUND GColorBlack
#define INK GColorWhite
#define ACCENT GColorChromeYellow
#define LOW_BATTERY 20
#define HEART_RATE_KEY 1
#define HEART_RATE_MAX_AGE (20 * SECONDS_PER_MINUTE)

static Window *s_window;
static Layer *s_layer;

typedef struct {
  int32_t bpm;
  int32_t at;
} HeartRate;
static HeartRate s_heart;

static int heart_rate(void) {
  const int32_t age = time(NULL) - s_heart.at;
  return s_heart.bpm > 0 && age >= 0 && age < HEART_RATE_MAX_AGE ? s_heart.bpm : 0;
}

static void text(GContext *ctx, const char *s, const char *font, GRect box, GColor color, GTextAlignment align) {
  graphics_context_set_text_color(ctx, color);
  graphics_draw_text(ctx, s, fonts_get_system_font(font), box, GTextOverflowModeTrailingEllipsis, align, NULL);
}

static void draw(Layer *layer, GContext *ctx) {
  const GRect all = layer_get_bounds(layer);
  const int w = all.size.w;  // 200 x 228 on the Pebble Time 2
  graphics_context_set_fill_color(ctx, BACKGROUND);
  graphics_fill_rect(ctx, all, 0, GCornerNone);

  const time_t now = time(NULL);
  const struct tm *t = localtime(&now);
  char s[24];
  strftime(s, sizeof(s), clock_is_24h_style() ? "%H:%M" : "%I:%M", t);
  text(ctx, s, FONT_KEY_LECO_60_NUMBERS_AM_PM, GRect(0, 62, w, 70), INK, GTextAlignmentCenter);
  strftime(s, sizeof(s), "%a %d %b", t);
  text(ctx, s, FONT_KEY_GOTHIC_28_BOLD, GRect(0, 134, w, 36), ACCENT, GTextAlignmentCenter);

  // battery, top right: red when low, green with a plus on the charger
  const BatteryChargeState b = battery_state_service_peek();
  const GColor level = b.is_plugged ? GColorGreen : b.charge_percent <= LOW_BATTERY ? GColorRed : INK;
  snprintf(s, sizeof(s), "%s%d%%", b.is_plugged ? "+" : "", b.charge_percent);
  text(ctx, s, FONT_KEY_GOTHIC_24_BOLD, GRect(w - 88, 4, 80, 30), level, GTextAlignmentRight);

  // heart rate, bottom left
  if (heart_rate()) {
    snprintf(s, sizeof(s), "%d bpm", heart_rate());
  } else {
    strcpy(s, "- bpm");
  }
  text(ctx, s, FONT_KEY_GOTHIC_24_BOLD, GRect(8, all.size.h - 38, 110, 30), INK, GTextAlignmentLeft);
}

static void on_health(HealthEventType event, void *context) {
  if (event != HealthEventHeartRateUpdate) return;
  const int bpm = health_service_peek_current_value(HealthMetricHeartRateRawBPM);
  if (bpm <= 0) return;  // off the wrist: the last value stays until it is too old
  s_heart = (HeartRate){.bpm = bpm, .at = time(NULL)};
  layer_mark_dirty(s_layer);
}

static void on_minute(struct tm *now, TimeUnits units) { layer_mark_dirty(s_layer); }
static void on_battery(BatteryChargeState state) { layer_mark_dirty(s_layer); }

static void load(Window *window) {
  Layer *root = window_get_root_layer(window);
  s_layer = layer_create(layer_get_bounds(root));
  layer_set_update_proc(s_layer, draw);
  layer_add_child(root, s_layer);
}

static void unload(Window *window) { layer_destroy(s_layer); }

int main(void) {
  // A face starts anew after every menu, and the next reading can be ten minutes away: keep the last one.
  persist_read_data(HEART_RATE_KEY, &s_heart, sizeof(s_heart));
  s_window = window_create();
  window_set_window_handlers(s_window, (WindowHandlers){.load = load, .unload = unload});
  window_stack_push(s_window, false);
  tick_timer_service_subscribe(MINUTE_UNIT, on_minute);
  battery_state_service_subscribe(on_battery);
  health_service_events_subscribe(on_health, NULL);
  app_event_loop();
  persist_write_data(HEART_RATE_KEY, &s_heart, sizeof(s_heart));
  window_destroy(s_window);
}
