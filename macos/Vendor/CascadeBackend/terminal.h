#pragma once
#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>
// Layer handles are main-thread only. A stream has an independent lifetime,
// and accepts output from the serial PTY queue.
typedef struct OCView OCView;
typedef struct OCStream OCStream;
OCView *oc_new(float width, float height, float scale, const char *id);
void oc_drop(OCView *);
OCStream *oc_stream(OCView *);
void oc_stream_drop(OCStream *);
void oc_feed(OCStream *, const uint8_t *, size_t);
bool oc_wait(OCStream *);
bool oc_drain(OCStream *);
void oc_grid(OCStream *, uint16_t, uint16_t, uint32_t, uint32_t);
typedef struct OCCache OCCache;
OCCache *oc_cache_new(void);
void oc_cache_drop(OCCache *);
void oc_trim(OCView *, OCCache *);
void oc_style(OCView *, const char *, float, float, bool, const uint32_t *, bool thicken);
float oc_grid_inset(void);
void oc_clear_screen(OCView *);
void oc_scroll_to_edge(OCView *, bool bottom);
void oc_find(OCView *, const char *query);
void oc_find_step(OCView *, bool older);
void oc_cursor(OCView *, uint16_t *col, uint16_t *row);
void oc_layout(OCView *, float, float, float, bool, float *, float *);
bool oc_frame(OCView *, void *layer, OCCache *, bool capturing);
typedef struct OCCapture OCCapture;
OCCapture *oc_capture(OCView *);
const uint8_t *oc_captured(OCCapture *, size_t *);
void oc_capture_drop(OCCapture *);
void oc_raw(OCView *, const uint8_t *, size_t);
void oc_input(OCView *, void *, void (*)(void *, const uint8_t *, size_t));
void oc_key(OCView *, uint16_t, uint8_t, const char *, uint32_t);
void oc_paste(OCView *, const char *);
void oc_mouse(OCView *, int32_t, uint16_t, uint16_t, float, float, uint8_t);
bool oc_tracking(OCView *);
char *oc_text(OCView *, int32_t, uint16_t, uint16_t);
void oc_free(char *);
