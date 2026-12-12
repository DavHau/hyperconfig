// Voice Unlock for the Pebble Time 2 (platform emery; basalt/diorite build
// too). The phone app (../../android) forwards an open unlock request over
// PebbleKit's AppMessage: it launches this app and sends the one-time code.
// The app vibrates, shows the six digits large with the asking device and a
// countdown, and closes itself when the code expires or the phone says the
// request is over (KEY_DISMISS). Dave reads the code out to the satellite.
//
// Keys (package.json messageKeys, same order as the phone's Pebble.kt):
//   0 Code (string, 6 digits)  1 Device (string)  2 ExpiresIn (int32, s)
//   3 Dismiss (uint8)
// Nothing is stored on the watch: the code lives in RAM until it expires.

#include <pebble.h>

#define KEY_CODE 0
#define KEY_DEVICE 1
#define KEY_EXPIRES_IN 2
#define KEY_DISMISS 3

static Window *s_window;
static TextLayer *s_title, *s_code, *s_device, *s_count;
static char s_code_buf[8] = "";
static char s_code_show[12] = "";
static char s_device_buf[32] = "";
static char s_count_buf[24] = "";
static int s_left = 0;
static bool s_have = false;

static void exit_app(void) {
  s_have = false;
  memset(s_code_buf, 0, sizeof(s_code_buf));
  memset(s_code_show, 0, sizeof(s_code_show));
  window_stack_pop_all(true);
}

static void render(void) {
  if (!s_have) {
    text_layer_set_text(s_title, "Voice Unlock");
    text_layer_set_text(s_code, "");
    text_layer_set_text(s_device, "Waiting for a request");
    text_layer_set_text(s_count, "");
    return;
  }
  text_layer_set_text(s_title, "Admin code");
  text_layer_set_text(s_code, s_code_show);
  text_layer_set_text(s_device, s_device_buf);
  snprintf(s_count_buf, sizeof(s_count_buf), "%d s", s_left);
  text_layer_set_text(s_count, s_count_buf);
}

static void tick(struct tm *t, TimeUnits u) {
  if (!s_have) return;
  s_left--;
  if (s_left <= 0) {
    exit_app();
    return;
  }
  render();
}

static bool valid_code(const char *c) {
  if (strlen(c) != 6) return false;
  for (int i = 0; i < 6; i++) {
    if (c[i] < '0' || c[i] > '9') return false;
  }
  return true;
}

static void inbox(DictionaryIterator *it, void *ctx) {
  if (dict_find(it, KEY_DISMISS)) {
    exit_app();
    return;
  }
  Tuple *code = dict_find(it, KEY_CODE);
  Tuple *dev = dict_find(it, KEY_DEVICE);
  Tuple *exp = dict_find(it, KEY_EXPIRES_IN);
  if (!code || code->type != TUPLE_CSTRING || !valid_code(code->value->cstring)) return;
  strncpy(s_code_buf, code->value->cstring, sizeof(s_code_buf) - 1);
  // "407 219": two groups read easier aloud.
  snprintf(s_code_show, sizeof(s_code_show), "%.3s %.3s", s_code_buf, s_code_buf + 3);
  if (dev && dev->type == TUPLE_CSTRING) {
    strncpy(s_device_buf, dev->value->cstring, sizeof(s_device_buf) - 1);
  } else {
    strncpy(s_device_buf, "voice satellite", sizeof(s_device_buf) - 1);
  }
  int left = exp ? (int)exp->value->int32 : 60;
  s_left = left < 1 ? 1 : (left > 120 ? 120 : left);
  s_have = true;
  light_enable_interaction();
  static const uint32_t segs[] = {300, 150, 300};
  VibePattern pat = {.durations = segs, .num_segments = ARRAY_LENGTH(segs)};
  vibes_enqueue_custom_pattern(pat);
  render();
}

static TextLayer *layer(Layer *root, GRect r, const char *font, GTextAlignment a) {
  TextLayer *t = text_layer_create(r);
  text_layer_set_background_color(t, GColorClear);
  text_layer_set_text_color(t, GColorWhite);
  text_layer_set_font(t, fonts_get_system_font(font));
  text_layer_set_text_alignment(t, a);
  layer_add_child(root, text_layer_get_layer(t));
  return t;
}

static void window_load(Window *w) {
  Layer *root = window_get_root_layer(w);
  GRect b = layer_get_bounds(root);
  int h = b.size.h, wd = b.size.w;
  window_set_background_color(w, PBL_IF_COLOR_ELSE(GColorOxfordBlue, GColorBlack));
  s_title = layer(root, GRect(0, h / 10, wd, 30), FONT_KEY_GOTHIC_24_BOLD, GTextAlignmentCenter);
  s_code = layer(root, GRect(0, h / 2 - 34, wd, 56), FONT_KEY_LECO_38_BOLD_NUMBERS, GTextAlignmentCenter);
  s_device = layer(root, GRect(4, h / 2 + 30, wd - 8, 30), FONT_KEY_GOTHIC_18, GTextAlignmentCenter);
  s_count = layer(root, GRect(0, h - h / 6, wd, 30), FONT_KEY_GOTHIC_24_BOLD, GTextAlignmentCenter);
  render();
}

static void window_unload(Window *w) {
  text_layer_destroy(s_title);
  text_layer_destroy(s_code);
  text_layer_destroy(s_device);
  text_layer_destroy(s_count);
}

#ifdef VOICE_UNLOCK_DEMO
// Emulator screenshot build only: shows a sample code without a phone.
static void demo(void *ctx) {
  strncpy(s_code_buf, "407219", sizeof(s_code_buf) - 1);
  snprintf(s_code_show, sizeof(s_code_show), "%.3s %.3s", s_code_buf, s_code_buf + 3);
  strncpy(s_device_buf, "Living room", sizeof(s_device_buf) - 1);
  s_left = 57;
  s_have = true;
  render();
}
#endif

int main(void) {
  s_window = window_create();
  window_set_window_handlers(s_window, (WindowHandlers){.load = window_load, .unload = window_unload});
  window_stack_push(s_window, true);
  app_message_register_inbox_received(inbox);
  app_message_open(128, 16);
  tick_timer_service_subscribe(SECOND_UNIT, tick);
#ifdef VOICE_UNLOCK_DEMO
  app_timer_register(200, demo, NULL);
#endif
  app_event_loop();
  tick_timer_service_unsubscribe();
  window_destroy(s_window);
  return 0;
}
