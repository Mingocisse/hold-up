// Pure gesture logic: turns raw finger positions into taps and slides.
// Coordinates are 0..1 across the trackpad, with y = 0 at the bottom.
#ifndef PAD_LOGIC_H
#define PAD_LOGIC_H
#include <stdbool.h>
#include <string.h>

enum { ZONE_NONE = -1, ZONE_LEFT = 100, ZONE_RIGHT = 101 };  // 0..5 = buttons, top-left to bottom-right
#define PAD_EDGE 0.13f          // width of each slider strip
#define PAD_SLIDE_GAIN 1.4f     // about 70% of the pad height covers the full range
#define PAD_REST_TIME 0.05      // a finger already on the pad when it opens is not a tap

typedef struct { int id; float x, y; } PadContact;
typedef struct {
    bool down, resting;
    int id, startZone, zone;
    float x, y;
} PadTracker;

typedef enum { PAD_IDLE, PAD_TAP, PAD_SLIDE } PadEventKind;
typedef struct { PadEventKind kind; int zone; float delta; } PadEvent;

static inline int pad_zone(float x, float y) {
    if (x < PAD_EDGE) return ZONE_LEFT;
    if (x > 1 - PAD_EDGE) return ZONE_RIGHT;
    int col = (int)((x - PAD_EDGE) / (1 - 2 * PAD_EDGE) * 3);
    if (col > 2) col = 2;
    return (y >= 0.5f ? 0 : 3) + col;
}

// Feed every frame. `elapsed` is seconds since the pad opened.
static inline PadEvent pad_update(PadTracker *t, const PadContact *c, int n, double elapsed) {
    PadEvent none = { PAD_IDLE, ZONE_NONE, 0 };
    if (!t->down) {
        if (n == 0) return none;
        t->down = true;
        t->resting = elapsed < PAD_REST_TIME;
        t->id = c[0].id; t->x = c[0].x; t->y = c[0].y;
        t->startZone = t->zone = pad_zone(t->x, t->y);
        return none;
    }
    const PadContact *f = NULL;
    for (int i = 0; i < n; i++) if (c[i].id == t->id) f = &c[i];
    if (!f) {                                       // lifted: fire whatever is under the finger
        PadTracker was = *t;
        memset(t, 0, sizeof *t);
        if (was.resting || was.startZone >= ZONE_LEFT || was.zone >= ZONE_LEFT) return none;
        return (PadEvent){ PAD_TAP, was.zone, 0 };
    }
    float dy = f->y - t->y;
    t->x = f->x; t->y = f->y;
    if (t->startZone >= ZONE_LEFT) {                // a slider keeps the finger until it lifts
        t->zone = t->startZone;
        if (dy == 0) return none;
        return (PadEvent){ PAD_SLIDE, t->startZone, dy * PAD_SLIDE_GAIN };
    }
    int z = pad_zone(t->x, t->y);
    if (z != t->zone) t->resting = false;           // a deliberate move makes a resting finger count
    t->zone = z;
    return none;
}
#endif
