// The window, its events and the clock: SDL's structs flattened for Blood.
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include <SDL3/SDL.h>

#include "../../../../third_party/sokol_gfx.h"
#include "render_backend.h"

const uint8_t *actuon_ui_asset(uint32_t which, uint64_t *len);
void *actuon_image_decode(const uint8_t *bytes, uint64_t len);

enum { ASSET_ICON = 5 };

void *actuon_window_open(int32_t w, int32_t h, bool fullscreen) {
    if (!SDL_Init(SDL_INIT_VIDEO | SDL_INIT_JOYSTICK | SDL_INIT_EVENTS)) return NULL;
    SDL_WindowFlags flags = rb_window_flags() | SDL_WINDOW_RESIZABLE | SDL_WINDOW_HIGH_PIXEL_DENSITY;
    SDL_Window *win = SDL_CreateWindow("actuon", w, h, flags | (fullscreen ? SDL_WINDOW_FULLSCREEN : 0));
    if (!win) return NULL;
    uint64_t len = 0;
    const uint8_t *png = actuon_ui_asset(ASSET_ICON, &len);
    SDL_Surface *icon = actuon_image_decode(png, len);
    if (icon) SDL_SetWindowIcon(win, icon);
    SDL_DestroySurface(icon);
    return win;
}

// In the order of `EventKind` in window.blood.
enum { EV_OTHER, EV_QUIT, EV_FOCUS, EV_KEY, EV_TEXT, EV_MOVE, EV_BUTTON, EV_WHEEL, EV_PAD_BUTTON, EV_PAD_AXIS };

typedef struct {
    uint32_t kind, code;
    uint64_t ns;
    float x, y;
    int32_t value;
    uint32_t down, repeat, text_len;
} Event;

// False when none is waiting. `text` takes what was typed, cut to its size.
bool actuon_window_event(Event *out, uint8_t *text, uint64_t text_cap) {
    SDL_Event ev;
    if (!SDL_PollEvent(&ev)) return false;
    *out = (Event){.kind = EV_OTHER, .ns = ev.common.timestamp};
    switch (ev.type) {
        case SDL_EVENT_QUIT: out->kind = EV_QUIT; break;
        case SDL_EVENT_WINDOW_FOCUS_GAINED:
        case SDL_EVENT_WINDOW_FOCUS_LOST:
            out->kind = EV_FOCUS;
            out->down = ev.type == SDL_EVENT_WINDOW_FOCUS_GAINED;
            break;
        case SDL_EVENT_KEY_DOWN:
        case SDL_EVENT_KEY_UP:
            out->kind = EV_KEY;
            out->code = ev.key.scancode;
            out->down = ev.key.down;
            out->repeat = ev.key.repeat;
            break;
        case SDL_EVENT_TEXT_INPUT: {
            out->kind = EV_TEXT;
            uint64_t len = strlen(ev.text.text);
            if (len > text_cap) len = 0;
            memcpy(text, ev.text.text, len);
            out->text_len = (uint32_t)len;
            break;
        }
        case SDL_EVENT_MOUSE_MOTION:
            out->kind = EV_MOVE;
            out->x = ev.motion.x;
            out->y = ev.motion.y;
            break;
        case SDL_EVENT_MOUSE_BUTTON_DOWN:
        case SDL_EVENT_MOUSE_BUTTON_UP:
            out->kind = EV_BUTTON;
            out->code = ev.button.button;
            out->down = ev.button.down;
            out->x = ev.button.x;
            out->y = ev.button.y;
            break;
        case SDL_EVENT_MOUSE_WHEEL:
            out->kind = EV_WHEEL;
            out->y = ev.wheel.y;
            break;
        case SDL_EVENT_JOYSTICK_ADDED: SDL_OpenJoystick(ev.jdevice.which); break;
        case SDL_EVENT_JOYSTICK_BUTTON_DOWN:
        case SDL_EVENT_JOYSTICK_BUTTON_UP:
            out->kind = EV_PAD_BUTTON;
            out->code = ev.jbutton.button;
            out->down = ev.jbutton.down;
            break;
        case SDL_EVENT_JOYSTICK_AXIS_MOTION:
            out->kind = EV_PAD_AXIS;
            out->code = ev.jaxis.axis;
            out->value = ev.jaxis.value;
            break;
        default: break;
    }
    return true;
}

// Year, month, day, hour, minute, second and millisecond, in local time.
bool actuon_local_time(int32_t *out, uint64_t len) {
    SDL_Time now;
    SDL_DateTime t;
    if (len < 7 || !SDL_GetCurrentTime(&now) || !SDL_TimeToDateTime(now, &t, true)) return false;
    memcpy(out, (int32_t[]){t.year, t.month, t.day, t.hour, t.minute, t.second, t.nanosecond / 1000000}, 7 * sizeof *out);
    return true;
}

int64_t actuon_wall_seconds(void) {
    SDL_Time now = 0;
    SDL_GetCurrentTime(&now);
    return now / SDL_NS_PER_SECOND;
}

// The folder dialog answers on any thread, so what it picked waits here for the UI to take it.
static SDL_AtomicInt picked_ready;
static char *picked;

static void SDLCALL on_picked(void *ud, const char *const *files, int filter) {
    (void)ud;
    (void)filter;
    SDL_free(picked);
    picked = SDL_strdup(!files ? "\n" : files[0] ? files[0] : "");
    SDL_SetAtomicInt(&picked_ready, 1);
}

static const SDL_DialogFileFilter db_files[] = {{"Database", "db;sqlite;sqlite3"}, {"All files", "*"}};

void actuon_pick_path(SDL_Window *win, bool folder) {
    SDL_SetAtomicInt(&picked_ready, 0);
    if (folder) SDL_ShowOpenFolderDialog(on_picked, NULL, win, NULL, false);
    else SDL_ShowOpenFileDialog(on_picked, NULL, win, db_files, SDL_arraysize(db_files), NULL, false);
}

// Null while the dialog is open; empty when it was closed without a choice. Valid until the next dialog.
const char *actuon_picked_path(void) {
    return SDL_CompareAndSwapAtomicInt(&picked_ready, 1, 0) ? picked : NULL;
}

// Skips every destructor: a task may still be stuck on a dead connection.
void actuon_exit_now(int32_t code) {
    _Exit(code);
}
