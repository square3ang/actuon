// The game's own sounds, in the binary. The order is that of Sfx in menu_sound.blood, then the music.
#include <stddef.h>
#include <stdint.h>

#pragma GCC diagnostic ignored "-Wpragmas"
#pragma GCC diagnostic ignored "-Wunknown-warning-option"
#pragma GCC diagnostic ignored "-Wc23-extensions"
#pragma GCC diagnostic ignored "-Wpedantic"

static const uint8_t move[] = {
#embed "../../../../assets/audio/move.flac"
};
static const uint8_t adjust[] = {
#embed "../../../../assets/audio/adjust.flac"
};
static const uint8_t confirm[] = {
#embed "../../../../assets/audio/confirm.flac"
};
static const uint8_t back[] = {
#embed "../../../../assets/audio/back.flac"
};
static const uint8_t start[] = {
#embed "../../../../assets/audio/start.flac"
};
static const uint8_t clear[] = {
#embed "../../../../assets/audio/clear.flac"
};
static const uint8_t fail[] = {
#embed "../../../../assets/audio/fail.flac"
};
static const uint8_t music[] = {
#embed "../../../../assets/audio/select.ogg"
};

static const struct {
    const uint8_t *data;
    size_t len;
} sounds[] = {
    {move, sizeof move}, {adjust, sizeof adjust}, {confirm, sizeof confirm}, {back, sizeof back}, {start, sizeof start}, {clear, sizeof clear}, {fail, sizeof fail}, {music, sizeof music},
};

const uint8_t *actuon_menu_sound(uint32_t which, uint64_t *len) {
    if (which >= sizeof sounds / sizeof *sounds) return NULL;
    *len = sounds[which].len;
    return sounds[which].data;
}
