// What the four faces share: clock tick, heart rate, weather, battery, drawing.
// A face has its own src/c/<name>.c with face_load() and face_draw().
#pragma once
#include <pebble.h>

// --- to be written by the face ---
void face_load(void);
// `area`: the part of the screen that no timeline peek covers.
void face_draw(GContext *ctx, GRect area);
extern const GColor8 face_background;

// --- state ---
extern struct tm g_now;
extern const char *const DAY_SHORT[7], *const DAY_LONG[7], *const MONTH_SHORT[12];

// Newest heart rate, 0 when there is none or it is too old.
int heart_rate(void);

typedef enum { Clear, Partly, Cloudy, Fog, Rain, Snow, Thunder, ClearNight, PartlyNight } Sky;

#define WEATHER_HOURS 24
typedef struct {
  uint8_t version;
  int8_t now, high, low;  // Celsius
  uint8_t sky;
  int32_t at;                       // when it was measured, UTC
  int32_t hours_from;               // time of hour_temp[0], UTC
  int8_t hour_temp[WEATHER_HOURS];
  uint8_t hour_sky[WEATHER_HOURS];
} Weather;
// NULL when there is none or it is too old to be shown.
const Weather *weather(void);

int battery_percent(void);
bool battery_low(void);

// --- drawing; y is the top of the capitals ---
typedef struct Font Font;
Font *font_load(uint32_t resource);
int text_width(const Font *f, const char *s);
int font_cap(const Font *f);
// All three return the x behind the text. For right and centre a degree sign at
// the end does not count: digits line up, the sign hangs over.
int text_left(GContext *ctx, const Font *f, const char *s, int x, int y, GColor c);
int text_right(GContext *ctx, const Font *f, const char *s, int x, int y, GColor c);
int text_center(GContext *ctx, const Font *f, const char *s, int x, int y, GColor c);
void draw_sky(GContext *ctx, const Font *icons, int sky, int x, int y, GColor sun, GColor cloud, GColor drops);
// A quiet cloud where the weather would be
void draw_no_sky(GContext *ctx, const Font *icons, int x, int y, GColor c);
// Outline and percentage, ending at x; returns where it starts.
int draw_battery(GContext *ctx, const Font *icons, const Font *f, int x, int y, GColor c);
// "31*" or "--"
const char *degrees(char *buf, size_t n, bool known, int value);
const char *number_or_dash(char *buf, size_t n, int value);

#define NO_DATA "--"
