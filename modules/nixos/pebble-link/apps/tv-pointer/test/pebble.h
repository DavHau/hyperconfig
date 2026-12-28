#pragma once
// Just enough of the watch's SDK to run ../src/c/main.c on the host, driven by test_main.py.
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <time.h>

#define ARRAY_LENGTH(a) (sizeof(a) / sizeof((a)[0]))
typedef struct { int16_t x, y; } GPoint;
typedef struct { int16_t w, h; } GSize;
typedef struct { GPoint origin; GSize size; } GRect;
#define GPoint(a, b) ((GPoint){(a), (b)})
#define GRect(a, b, c, d) ((GRect){{(a), (b)}, {(c), (d)}})
typedef int GColor, GFont, GTextAlignment;
enum { GColorBlack, GColorWhite, GColorLightGray, GColorMintGreen, GColorPastelYellow, GColorClear };
enum { GCornerNone, GCornersAll, GTextAlignmentCenter };
typedef struct Window { int x; } Window;
typedef struct Layer { int x; } Layer;
typedef struct TextLayer { Layer layer; const char *text; } TextLayer;
typedef struct GContext GContext;
typedef struct AppTimer { void (*f)(void *); void *c; uint64_t at; } AppTimer;
typedef struct { const uint32_t *durations; uint32_t num_segments; } VibePattern;
typedef struct { int16_t x, y, z; bool did_vibrate; uint64_t timestamp; } AccelData;
typedef struct { void (*pebble_app_connection_handler)(bool); void (*pebblekit_connection_handler)(bool); } ConnectionHandlers;
typedef enum { APP_MSG_OK, APP_MSG_BUSY, APP_MSG_SEND_TIMEOUT } AppMessageResult;
typedef enum { TUPLE_BYTE_ARRAY } TupleType;
typedef struct { TupleType type; uint16_t length; union { uint8_t data[64]; } value[1]; } Tuple;
typedef struct { Tuple t; } DictionaryIterator;
typedef void *ClickRecognizerRef;
typedef int ButtonId;
enum { BUTTON_ID_BACK, BUTTON_ID_UP, BUTTON_ID_SELECT, BUTTON_ID_DOWN };
enum { SNIFF_INTERVAL_REDUCED, ACCEL_SAMPLING_100HZ = 100 };
#define FONT_KEY_GOTHIC_28_BOLD ""
#define FONT_KEY_GOTHIC_24 ""

// What the test sees and sets
typedef struct { uint8_t data[16]; uint8_t size; } Sent;
extern uint64_t f_ms;
extern bool f_stored[8], f_popped, f_no_gyro, f_no_phone;
extern Sent f_out[4096];
extern int f_light, f_lights;  // held on; short ones, as a button gives
extern int f_outs, f_vibes[512], f_nvibes;
extern AppTimer f_timers[8];
extern TextLayer f_texts[2];
extern struct { void (*in)(DictionaryIterator *, void *), (*ok)(DictionaryIterator *, void *); void (*no)(DictionaryIterator *, AppMessageResult, void *); void (*acc)(AccelData *, uint32_t); void (*focus)(bool); ConnectionHandlers link; void (*draw)(Layer *, GContext *); void (*button[4])(ClickRecognizerRef, void *); void (*held)(ClickRecognizerRef, void *); } f_on;

static inline void time_ms(time_t *s, uint16_t *ms) { *s = f_ms / 1000; *ms = f_ms % 1000; }
static inline void vibes_enqueue_custom_pattern(VibePattern p) { if (f_nvibes < 512) f_vibes[f_nvibes++] = p.durations[0] > 100 ? 9 : p.num_segments == 3 ? 2 : 1; }
static DictionaryIterator f_dict;
static inline AppMessageResult app_message_outbox_begin(DictionaryIterator **i) { *i = &f_dict; return APP_MSG_OK; }
static inline int dict_write_data(DictionaryIterator *i, uint32_t k, const uint8_t *d, uint16_t n) { (void)i; (void)k; memcpy(f_out[f_outs].data, d, n); f_out[f_outs].size = n; return 0; }
static inline AppMessageResult app_message_outbox_send(void) { f_outs++; return APP_MSG_OK; }
static inline Tuple *dict_find(DictionaryIterator *i, uint32_t k) { return k == 1 ? &i->t : NULL; }
static inline void app_message_register_inbox_received(void (*f)(DictionaryIterator *, void *)) { f_on.in = f; }
static inline void app_message_register_outbox_sent(void (*f)(DictionaryIterator *, void *)) { f_on.ok = f; }
static inline void app_message_register_outbox_failed(void (*f)(DictionaryIterator *, AppMessageResult, void *)) { f_on.no = f; }
static inline void app_message_open(int a, int b) { (void)a; (void)b; }
static inline void app_comm_set_sniff_interval(int v) { (void)v; }
static inline AppTimer *app_timer_register(uint32_t ms, void (*f)(void *), void *c) { for (int i = 0; i < 8; i++) if (!f_timers[i].f) { f_timers[i] = (AppTimer){f, c, f_ms + ms}; return &f_timers[i]; } __builtin_trap(); }
static inline void app_timer_cancel(AppTimer *t) { t->f = NULL; }
static inline bool persist_read_bool(uint32_t k) { return f_stored[k]; }
static inline int persist_write_bool(uint32_t k, bool v) { f_stored[k] = v; return 0; }
static inline void light_enable(bool on) { f_light = on; }
static inline void light_enable_interaction(void) { f_lights++; }
static inline void window_stack_pop_all(bool a) { (void)a; f_popped = true; }
static inline Window *window_create(void) { static Window w; return &w; }
static inline void window_destroy(Window *w) { (void)w; }
static inline Layer *window_get_root_layer(Window *w) { (void)w; return NULL; }
static inline void window_stack_push(Window *w, bool a) { (void)w; (void)a; }
static inline void window_set_click_config_provider(Window *w, void (*f)(void *)) { (void)w; f(NULL); }
static inline void window_single_click_subscribe(ButtonId b, void (*f)(ClickRecognizerRef, void *)) { f_on.button[b] = f; }
static inline void window_single_repeating_click_subscribe(ButtonId b, int ms, void (*f)(ClickRecognizerRef, void *)) { (void)ms; f_on.button[b] = f; }
static inline void window_long_click_subscribe(ButtonId b, int ms, void (*f)(ClickRecognizerRef, void *), void (*u)(ClickRecognizerRef, void *)) { (void)b; (void)ms; (void)u; f_on.held = f; }
static inline ButtonId click_recognizer_get_button_id(ClickRecognizerRef r) { return (ButtonId)(intptr_t)r; }
static inline Layer *layer_create(GRect r) { static Layer l; (void)r; return &l; }
static inline void layer_destroy(Layer *l) { (void)l; }
static inline void layer_set_update_proc(Layer *l, void (*f)(Layer *, GContext *)) { (void)l; f_on.draw = f; }
static inline void layer_add_child(Layer *a, Layer *b) { (void)a; (void)b; }
static inline void layer_mark_dirty(Layer *l) { f_on.draw(l, NULL); }
static inline TextLayer *text_layer_create(GRect r) { static int n; (void)r; return &f_texts[n++ % 2]; }
static inline void text_layer_destroy(TextLayer *t) { (void)t; }
// Reads the text, as the real one does when it draws: a wild pointer shows up here
static inline void text_layer_set_text(TextLayer *t, const char *s) { t->text = s; if (strlen(s) > 90) __builtin_trap(); }
static inline void text_layer_set_font(TextLayer *t, const char *f) { (void)t; (void)f; }
static inline void text_layer_set_background_color(TextLayer *t, int c) { (void)t; (void)c; }
static inline void text_layer_set_text_alignment(TextLayer *t, int a) { (void)t; (void)a; }
static inline Layer *text_layer_get_layer(TextLayer *t) { return &t->layer; }
static inline const char *fonts_get_system_font(const char *k) { return k; }
static inline GPoint grect_center_point(const GRect *r) { return GPoint(r->origin.x + r->size.w / 2, r->origin.y + r->size.h / 2); }
static inline void graphics_context_set_stroke_width(GContext *c, int w) { (void)c; (void)w; }
static inline void graphics_context_set_stroke_color(GContext *c, int v) { (void)c; (void)v; }
static inline void graphics_context_set_fill_color(GContext *c, int v) { (void)c; (void)v; }
static inline void graphics_fill_rect(GContext *c, GRect r, int q, int m) { (void)c; (void)r; (void)q; (void)m; }
static inline void graphics_draw_rect(GContext *c, GRect r) {}
static inline void graphics_draw_round_rect(GContext *c, GRect r, int q) { (void)c; (void)r; (void)q; }
static inline void graphics_fill_circle(GContext *c, GPoint p, int r) { (void)c; (void)p; (void)r; }
static inline void graphics_draw_circle(GContext *c, GPoint p, int r) { (void)c; (void)p; (void)r; }
static inline void graphics_draw_line(GContext *c, GPoint a, GPoint b) { (void)c; (void)a; (void)b; }
static inline void accel_data_service_subscribe(uint32_t n, void (*f)(AccelData *, uint32_t)) { (void)n; f_on.acc = f; }
static inline void accel_data_service_unsubscribe(void) {}
static inline void accel_service_set_sampling_rate(int r) { (void)r; }
static inline void app_focus_service_subscribe(void (*f)(bool)) { f_on.focus = f; }
static inline void app_focus_service_unsubscribe(void) {}
static inline void connection_service_subscribe(ConnectionHandlers h) { f_on.link = h; }
static inline void connection_service_unsubscribe(void) {}
static inline bool connection_service_peek_pebble_app_connection(void) { return !f_no_phone; }
static inline void app_event_loop(void) {}
