// Ahead: the time, and what the weather does for the rest of the day.
#include "common/face.h"

const GColor8 face_background = {.argb = GColorWhiteARGB8};
#define INK GColorBlack
#define QUIET GColorDarkGray
#define COLUMNS 5
#define STEP 3  // hours

static Font *s_time, *s_num, *s_text, *s_sky, *s_sky_small, *s_signs;

void face_load(void) {
  s_time = font_load(RESOURCE_ID_TIME);
  s_num = font_load(RESOURCE_ID_NUM);
  s_text = font_load(RESOURCE_ID_TEXT);
  s_sky = font_load(RESOURCE_ID_WEATHER);
  s_sky_small = font_load(RESOURCE_ID_WEATHER_SMALL);
  s_signs = font_load(RESOURCE_ID_SIGNS);
}

// Forecast for the next hours that divide by three: 12, 15, 18, ...
static void draw_strip(GContext *ctx, const Weather *w, int width, int top) {
  char s[8];
  int temp[COLUMNS], sky[COLUMNS], hour[COLUMNS], n = 0, min = 127, max = -128;
  const int32_t now = time(NULL);
  for (int i = 0; i < WEATHER_HOURS && n < COLUMNS; i++) {
    const time_t at = w->hours_from + i * SECONDS_PER_HOUR;
    const int h = localtime(&at)->tm_hour;
    if (at <= now || h % STEP) continue;
    temp[n] = w->hour_temp[i];
    sky[n] = w->hour_sky[i];
    hour[n] = h;
    if (temp[n] < min) min = temp[n];
    if (temp[n] > max) max = temp[n];
    n++;
  }
  const int cell = (width - 8) / COLUMNS, range = max - min > 8 ? max - min : 8;
  GPoint dot[COLUMNS];
  for (int i = 0; i < n; i++) {
    dot[i] = GPoint(4 + cell * i + cell / 2, 201 - (temp[i] - min) * 16 / range);
  }
  graphics_context_set_stroke_color(ctx, GColorOrange);
  graphics_context_set_stroke_width(ctx, 3);
  for (int i = 1; i < n; i++) graphics_draw_line(ctx, dot[i - 1], dot[i]);
  graphics_context_set_fill_color(ctx, GColorOrange);
  for (int i = 0; i < n; i++) {
    graphics_fill_circle(ctx, dot[i], 4);
    draw_sky(ctx, s_sky_small, sky[i], dot[i].x - 12, top, GColorChromeYellow, QUIET, GColorBlue);
    snprintf(s, sizeof(s), "%d", temp[i]);
    text_center(ctx, s_text, s, dot[i].x, dot[i].y - 22, INK);
    snprintf(s, sizeof(s), "%02d", hour[i]);
    text_center(ctx, s_text, s, dot[i].x, 210, QUIET);
  }
}

// Battery filled to its level and the number (no % sign: "Wed 30 Sep" needs the
// room), ending at x; returns where it starts.
static int draw_level(GContext *ctx, int x, int y) {
  char s[8];
  const int percent = battery_percent(), h = font_cap(s_text), body = 20;
  const bool plugged = battery_state_service_peek().is_plugged;  // stays true when full
  const GColor c = plugged ? GColorIslamicGreen : battery_low() ? GColorRed : QUIET;
  snprintf(s, sizeof(s), "%d", percent);
  x -= text_width(s_text, s);
  text_left(ctx, s_text, s, x, y, c);
  x -= body + 7;
  graphics_context_set_fill_color(ctx, c);
  graphics_fill_rect(ctx, GRect(x, y, body, h), 2, GCornersAll);
  graphics_fill_rect(ctx, GRect(x + body, y + h / 2 - 2, 2, 5), 0, GCornerNone);
  graphics_context_set_fill_color(ctx, face_background);
  graphics_fill_rect(ctx, GRect(x + 2, y + 2, body - 4, h - 4), 0, GCornerNone);
  graphics_context_set_fill_color(ctx, c);
  graphics_fill_rect(ctx, GRect(x + 3, y + 3, ((body - 6) * percent + 50) / 100, h - 6), 0, GCornerNone);
  if (plugged) {
    // A bolt over the filling: per row its first column and width, white around black.
    static const uint8_t BOLT[][2] = {{5, 2}, {4, 3}, {3, 3}, {2, 4}, {1, 7}, {3, 4}, {3, 3}, {2, 3}, {2, 2}};
    const int rows = ARRAY_LENGTH(BOLT), left = x + body / 2 - 5, up = y + (h - rows) / 2;
    graphics_context_set_fill_color(ctx, face_background);
    for (int i = 0; i < rows; i++) {
      graphics_fill_rect(ctx, GRect(left + BOLT[i][0] - 1, up + i - 1, BOLT[i][1] + 2, 3), 0, GCornerNone);
    }
    graphics_context_set_fill_color(ctx, INK);
    for (int i = 0; i < rows; i++) {
      graphics_fill_rect(ctx, GRect(left + BOLT[i][0], up + i, BOLT[i][1], 1), 0, GCornerNone);
    }
  }
  return x;
}

void face_draw(GContext *ctx, GRect area) {
  char s[24];
  const int w = area.size.w, margin = 8;

  const int battery = draw_level(ctx, w - margin, 9);
  char day[12];
  snprintf(day, sizeof(day), "%s", DAY_LONG[g_now.tm_wday]);
  for (int i = 0; i < 2; i++) {
    snprintf(s, sizeof(s), "%s %d %c%c%c", day, g_now.tm_mday, MONTH_SHORT[g_now.tm_mon][0],
             MONTH_SHORT[g_now.tm_mon][1] + 32, MONTH_SHORT[g_now.tm_mon][2] + 32);
    if (margin + text_width(s_text, s) + 8 <= battery) break;
    day[3] = 0;  // Wednesday does not fit beside the battery: Wed
  }
  text_left(ctx, s_text, s, margin, 9, INK);

  snprintf(s, sizeof(s), "%02d:%02d", g_now.tm_hour, g_now.tm_min);
  text_center(ctx, s_time, s, w / 2, 37, INK);

  const int y = 100;
  const Weather *we = weather();
  int x = margin;
  if (we) {
    draw_sky(ctx, s_sky, we->sky, x - 2, y - 5, GColorChromeYellow, QUIET, GColorBlue);
  } else {
    draw_no_sky(ctx, s_sky, x - 2, y - 5, GColorLightGray);
  }
  x += 34;
  const int bpm = heart_rate();
  number_or_dash(s, sizeof(s), bpm);
  const int heart = w - margin - text_width(s_num, s) - 25;
  text_left(ctx, s_num, s, heart + 25, y, INK);
  degrees(s, sizeof(s), we, we ? we->now : 0);
  if (we && x + text_width(s_num, s) + 8 > heart) s[strlen(s) - 1] = 0;  // -12 and 148: no room for the sign
  text_left(ctx, s_num, s, x, y, INK);
  text_left(ctx, s_signs, "h", heart, y + 1, bpm ? GColorRed : GColorLightGray);

  if (area.size.h < 220) return;  // a timeline peek covers the forecast
  graphics_context_set_fill_color(ctx, GColorLightGray);
  graphics_fill_rect(ctx, GRect(margin, 128, w - 2 * margin, 1), 0, GCornerNone);
  if (we) {
    draw_strip(ctx, we, w, 133);
  } else {
    text_center(ctx, s_text, "No weather", w / 2, 170, QUIET);
  }
}
