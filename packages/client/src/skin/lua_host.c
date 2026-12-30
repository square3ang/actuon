// Lua skins, untrusted: no io or dangerous os, and modules load only from inside the skin folder.
// Everything the VM calls is here, as a Lua error jumps past the frames of its callers and Blood's must not be among them.
#include <SDL3/SDL.h>
#include <limits.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
#endif
// Debian and Arch keep 5.4 in its own folder, with another version's headers beside it.
#if __has_include(<lua5.4/lua.h>)
#include <lua5.4/lua.h>
#include <lua5.4/lauxlib.h>
#include <lua5.4/lualib.h>
#else
#include <lua.h>
#include <lauxlib.h>
#include <lualib.h>
#endif
#if LUA_VERSION_NUM != 504
#error "skins need Lua 5.4"
#endif

#define PATH_CAP 4096
#define MAX_BYTES ((size_t)256 << 20)
// Small, so a loop of cheap instructions that each do long C work (string.rep) still meets the clock check soon.
#define HOOK_EVERY 256
// About 1e9 instructions for a load, 8e6 for one draw callback.
#define LOAD_STEPS (1u << 22)
#define CALL_STEPS (1u << 15)
// Wall time per hook firing: 250 ms for a draw callback, about 30 s for a load.
#define NS_PER_FIRING (250000000ull / CALL_STEPS)
// How many values one returned table may expand to: `t = {t, t}` doubles at every level.
#define MAX_NODES (1u << 20)
// Copied strings spend the node budget too, so `{s, s, ...}` of one big string stops at 64 MiB.
#define BYTES_PER_NODE 64
#define MAX_DEPTH 64
#define MAX_SOUNDS 256
#define MAX_TEXT 512
#define TIMER_OFF INT64_MIN

enum { OP_CACHE, OP_PLAY, OP_LOOP, OP_STOP };
enum { GAUGE_VALUE = 90107, GAUGE_TYPE = 90109 };

typedef struct { char *path; int op; float gain; } Sound;
typedef struct Pick { struct Pick *next; char *path, *name; } Pick;

// What main_state answers, by ascending id. An id left out is 0, false or "".
typedef struct {
    int32_t *num_ids, *float_ids, *option_ids, *text_ids;
    int64_t *nums, *timers;
    double *floats;
    uint64_t *text_ends;
    char *text;
    size_t num_n, float_n, option_n, text_n, timer_n;
    int64_t now_us;
} Facts;

typedef struct {
    lua_State *l;
    size_t bytes;
    // Off between calls, where a failed allocation would have no pcall to land in.
    int capped;
    // Hook firings left in this call; 0 means the script ran out and stays out.
    uint32_t steps;
    // Pattern steps short of one hook firing, kept so many small matches still add up.
    uint32_t pattern_steps;
    // Past this the call is out, as C work inside one instruction does not count steps.
    uint64_t deadline_ns;
    char dir[PATH_CAP], root[PATH_CAP];
    Pick *picks;
    Facts facts;
    // A script sees the facts only while it runs, so it cannot keep any past its frame.
    int reading;
    int quiet;
    Sound sounds[MAX_SOUNDS];
    size_t sound_n, sound_at;
    char *out;
    size_t out_n, out_cap;
    int out_failed;
} Host;

static Host *host_of(lua_State *l) {
    void *ud;
    lua_getallocf(l, &ud);
    return ud;
}

static void *capped_alloc(void *ud, void *ptr, size_t old_or_tag, size_t new_n) {
    Host *h = ud;
    size_t old = ptr ? old_or_tag : 0; // without a block Lua passes a type tag here
    if (new_n == 0) {
        free(ptr);
        h->bytes -= old;
        return NULL;
    }
    if (h->capped && new_n > old && h->bytes - old + new_n > MAX_BYTES) return NULL;
    void *out = realloc(ptr, new_n);
    if (out) h->bytes = h->bytes - old + new_n;
    return out;
}

static void on_count(lua_State *l, lua_Debug *ar) {
    (void)ar;
    Host *h = host_of(l);
    if (h->steps > 0 && SDL_GetTicksNS() < h->deadline_ns) {
        h->steps--;
        return;
    }
    h->steps = 0;
    // Raising at every instruction from here on: a pcall in a loop cannot keep the script alive.
    lua_sethook(l, on_count, LUA_MASKCOUNT, 1);
    luaL_error(l, "skin script ran too long");
}

// Every entry into skin code goes through here, with its budgets set.
static int protected_call(Host *h, int args, int results, uint32_t steps) {
    if (h->steps == 0) return LUA_ERRRUN;
    h->steps = steps;
    h->deadline_ns = SDL_GetTicksNS() + steps * NS_PER_FIRING;
    h->capped = 1;
    int got = lua_pcall(h->l, args, results, 0);
    h->capped = 0;
    return got;
}

// Files

static int real_path(const char *path, char *out) {
#ifdef _WIN32
    wchar_t wide[PATH_CAP], real[PATH_CAP];
    if (!MultiByteToWideChar(CP_UTF8, 0, path, -1, wide, PATH_CAP)) return 0;
    HANDLE f = CreateFileW(wide, 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
    if (f == INVALID_HANDLE_VALUE) return 0;
    DWORD n = GetFinalPathNameByHandleW(f, real, PATH_CAP, FILE_NAME_NORMALIZED);
    CloseHandle(f);
    if (n == 0 || n >= PATH_CAP) return 0;
    const wchar_t *from = wcsncmp(real, L"\\\\?\\", 4) == 0 && real[5] == L':' ? real + 4 : real;
    return WideCharToMultiByte(CP_UTF8, 0, from, -1, out, PATH_CAP, NULL, NULL) != 0;
#else
    char *real = realpath(path, NULL);
    int fits = real && strlen(real) < PATH_CAP;
    if (fits) strcpy(out, real);
    free(real);
    return fits;
#endif
}

static int is_sep(char ch) { return ch == '/' || ch == '\\'; }

static int is_inside(const char *path, const char *dir) {
    size_t n = strlen(dir);
    return n > 0 && strncmp(path, dir, n) == 0 && path[n] && (is_sep(path[n]) || is_sep(dir[n - 1]));
}

// The real path of a file a skin opens, refused outside the real skin folder so a symlink cannot lead out.
static int real_inside(lua_State *l) {
    const char *path = luaL_checkstring(l, 1);
    char real[PATH_CAP];
    if (!real_path(path, real)) {
        lua_pushnil(l);
        lua_pushfstring(l, "cannot open %s", path);
        return 2;
    }
    if (!is_inside(real, host_of(l)->root)) {
        lua_pushnil(l);
        lua_pushstring(l, "skins read only their own folder");
        return 2;
    }
    lua_pushstring(l, real);
    return 1;
}

typedef struct { const char *pre, *ext; size_t pre_n, ext_n; int folders, found; char *best; const char *def; size_t score; } Listing;

static SDL_EnumerationResult SDLCALL list_one(void *ud, const char *dir, const char *name) {
    Listing *w = ud;
    size_t n = strlen(name);
    if (n >= PATH_CAP || n < w->pre_n + w->ext_n || SDL_strncasecmp(name, w->pre, w->pre_n) || SDL_strcasecmp(name + n - w->ext_n, w->ext)) return SDL_ENUM_CONTINUE;
    char full[PATH_CAP * 2];
    SDL_PathInfo info;
    SDL_snprintf(full, sizeof full, "%s%s", dir, name);
    int folder = SDL_GetPathInfo(full, &info) && info.type == SDL_PATHTYPE_DIRECTORY;
    if ((w->folders && !folder) || (w->ext_n > 0 && folder)) return SDL_ENUM_CONTINUE;
    size_t score = 0;
    while (name[score] && name[score] == w->def[score]) score++;
    if (!name[score] && !w->def[score]) score = SIZE_MAX;
    if (!w->found || score > w->score || (score == w->score && strcmp(name, w->best) < 0)) {
        strcpy(w->best, name);
        w->score = score;
    }
    w->found = 1;
    return SDL_ENUM_CONTINUE;
}

// Match skin_files.closest even when files change after the header loads.
static int first_match(Host *h, const char *rel, size_t base, size_t star, size_t end, char *best) {
    char folder[PATH_CAP * 2], real[PATH_CAP], ext[PATH_CAP];
    if (rel[0] == '/' || rel[0] == '\\' || strchr(rel, ':')) return 0;
    for (const char *p = rel; (p = strstr(p, "..")); p += 2)
        if ((p == rel || is_sep(p[-1])) && (!p[2] || is_sep(p[2]))) return 0;
    SDL_snprintf(folder, sizeof folder, "%s/%.*s", h->dir, (int)base, rel);
    if (!real_path(folder, real) || (strcmp(real, h->root) && !is_inside(real, h->root))) return 0;
    size_t ext_n = 0;
    while (star + 1 + ext_n < end && rel[star + 1 + ext_n] != '|') ext_n++;
    memcpy(ext, rel + star + 1, ext_n);
    ext[ext_n] = 0;
    Listing w = {rel + base, ext, star - base, ext_n, rel[end] != 0, 0, best, "", 0};
    for (Pick *p = h->picks; p; p = p->next) {
        if (strlen(p->path) == end && !strncmp(p->path, rel, end)) { w.def = p->name; break; }
    }
    SDL_EnumerateDirectory(real, list_one, &w);
    return w.found;
}

// Absolute, since skins pass the path to dofile.
static int get_path(lua_State *l) {
    Host *h = host_of(l);
    size_t n;
    const char *rel = luaL_checklstring(l, 1, &n);
    if (n >= PATH_CAP || strlen(rel) != n) return 0;
    const char *star_p = strchr(rel, '*');
    if (star_p) {
        size_t star = star_p - rel, base = star, end = star + strcspn(star_p, "/");
        while (base > 0 && rel[base - 1] != '/') base--;
        char best[PATH_CAP];
        if (first_match(h, rel, base, star, end, best)) {
            lua_pushfstring(l, "%s/", h->dir);
            lua_pushlstring(l, rel, base);
            lua_pushstring(l, best);
            lua_pushstring(l, rel + end);
            lua_concat(l, 4);
            return 1;
        }
    }
    lua_pushfstring(l, "%s/%s", h->dir, rel);
    return 1;
}

// main_state

static ptrdiff_t find_id(const int32_t *ids, size_t n, lua_Integer id) {
    size_t lo = 0, hi = n;
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2;
        if (ids[mid] < id) lo = mid + 1; else hi = mid;
    }
    return lo < n && ids[lo] == id ? (ptrdiff_t)lo : -1;
}

static lua_Integer number_of(Host *h, lua_Integer id) {
    ptrdiff_t at = h->reading ? find_id(h->facts.num_ids, h->facts.num_n, id) : -1;
    return at < 0 ? 0 : h->facts.nums[at];
}

static double float_of(Host *h, lua_Integer id) {
    ptrdiff_t at = h->reading ? find_id(h->facts.float_ids, h->facts.float_n, id) : -1;
    return at < 0 ? 0 : h->facts.floats[at];
}

static int ms_number(lua_State *l) { return lua_pushinteger(l, number_of(host_of(l), luaL_checkinteger(l, 1))), 1; }
static int ms_float(lua_State *l) { return lua_pushnumber(l, float_of(host_of(l), luaL_checkinteger(l, 1))), 1; }
static int ms_gauge_type(lua_State *l) { return lua_pushinteger(l, number_of(host_of(l), GAUGE_TYPE)), 1; }
static int ms_gauge(lua_State *l) { return lua_pushnumber(l, float_of(host_of(l), GAUGE_VALUE) * 100), 1; }
static int ms_ex(lua_State *l) { return lua_pushinteger(l, number_of(host_of(l), 71)), 1; }
static int ms_rate(lua_State *l) { return lua_pushnumber(l, float_of(host_of(l), 110)), 1; }
static int ms_now(lua_State *l) { return lua_pushinteger(l, host_of(l)->reading ? host_of(l)->facts.now_us : 0), 1; }
static int ms_off(lua_State *l) { return lua_pushinteger(l, TIMER_OFF), 1; }
// Buttons and volumes have no effect here; scripts only need them to exist.
static int ms_zero(lua_State *l) { return lua_pushinteger(l, 0), 1; }

// Judge i counts from PG = 0.
static int ms_judge(lua_State *l) {
    lua_Integer i = luaL_checkinteger(l, 1);
    lua_pushinteger(l, i < -1000 || i > 1000 ? 0 : number_of(host_of(l), i == 5 ? 420 : 110 + i));
    return 1;
}

static int ms_option(lua_State *l) {
    Host *h = host_of(l);
    lua_Integer id = luaL_checkinteger(l, 1);
    lua_pushboolean(l, h->reading && find_id(h->facts.option_ids, h->facts.option_n, id) >= 0);
    return 1;
}

static int ms_text(lua_State *l) {
    Host *h = host_of(l);
    lua_Integer id = luaL_checkinteger(l, 1);
    ptrdiff_t at = h->reading ? find_id(h->facts.text_ids, h->facts.text_n, id) : -1;
    if (at < 0) return lua_pushstring(l, ""), 1;
    uint64_t from = at > 0 ? h->facts.text_ends[at - 1] : 0;
    lua_pushlstring(l, h->facts.text + from, h->facts.text_ends[at] - from);
    return 1;
}

// Microseconds like beatoraja's main_state.timer; Long.MIN_VALUE when off.
static int ms_timer(lua_State *l) {
    Host *h = host_of(l);
    lua_Integer id = luaL_checkinteger(l, 1);
    int on = h->reading && id >= 0 && (size_t)id < h->facts.timer_n && h->facts.timers[id] >= 0;
    lua_pushinteger(l, on ? h->facts.timers[id] * 1000 : TIMER_OFF);
    return 1;
}

static int sound_call(lua_State *l, int op) {
    Host *h = host_of(l);
    const char *path = lua_tostring(l, 1);
    if (!path || h->sound_n == MAX_SOUNDS) return 0;
    double gain = lua_type(l, 2) == LUA_TNUMBER ? lua_tonumber(l, 2) : 1;
    char *kept = strdup(path);
    if (!kept) return 0;
    h->sounds[h->sound_n++] = (Sound){kept, h->quiet && op != OP_STOP ? OP_CACHE : op, gain > 0 ? (float)fmin(gain, 2) : 0};
    return 0;
}
static int ms_play(lua_State *l) { return sound_call(l, OP_PLAY); }
static int ms_loop(lua_State *l) { return sound_call(l, OP_LOOP); }
static int ms_stop(lua_State *l) { return sound_call(l, OP_STOP); }

static const luaL_Reg main_state[] = {
    {"number", ms_number}, {"float_number", ms_float}, {"option", ms_option}, {"text", ms_text}, {"timer", ms_timer},
    {"time", ms_now}, {"timer_off_value", ms_off}, {"gauge_type", ms_gauge_type}, {"gauge", ms_gauge}, {"exscore", ms_ex},
    {"rate", ms_rate}, {"judge", ms_judge}, {"audio_play", ms_play}, {"audio_loop", ms_loop}, {"audio_stop", ms_stop},
    {"event_index", ms_zero}, {"volume_sys", ms_zero}, {"volume_key", ms_zero}, {"volume_bg", ms_zero}, {NULL, NULL}};

// Patterns

// Steps one string.find, match, gmatch or gsub may take, so a skin cannot stall a frame.
#define MAX_PATTERN_STEPS (1u << 22)
// lstrlib's MAXCCALLS and LUA_MAXCAPTURES.
#define MAX_MATCH_DEPTH 200
#define MAX_CAPTURES 32
#define CAP_OPEN (-1)
#define CAP_POSITION (-2)

// Results of a match besides an end offset. MALFORMED covers whatever lstrlib raises on, so the real call reports it.
enum { NO_MATCH = -1, TOO_SLOW = -2, MALFORMED = -3 };

// A walk of lstrlib's matcher that only counts its steps, as the count hook does not fire inside C.
typedef struct {
    const unsigned char *src, *pat;
    ptrdiff_t src_n, pat_n;
    uint32_t steps, depth;
    int level;
    struct { ptrdiff_t init, len; } capture[MAX_CAPTURES];
} Matcher;

static ptrdiff_t match_at(Matcher *m, ptrdiff_t s, ptrdiff_t p);

static int spend(Matcher *m, size_t n) {
    m->steps += n > MAX_PATTERN_STEPS ? MAX_PATTERN_STEPS + 1 : (uint32_t)n;
    return m->steps <= MAX_PATTERN_STEPS;
}

// Lua strings end in a NUL that lstrlib reads past either end.
static int pat_at(const Matcher *m, ptrdiff_t i) { return i < m->pat_n ? m->pat[i] : 0; }

static ptrdiff_t class_end(const Matcher *m, ptrdiff_t p) {
    ptrdiff_t q = p + 1;
    if (m->pat[p] == '%') return q < m->pat_n ? q + 1 : MALFORMED;
    if (m->pat[p] != '[') return q;
    if (pat_at(m, q) == '^') q++;
    for (;;) {
        if (q >= m->pat_n) return MALFORMED;
        if (m->pat[q++] == '%' && q < m->pat_n) q++;
        if (pat_at(m, q) == ']') return q + 1;
    }
}

static int is_alpha(int c) { return (c | 32) >= 'a' && (c | 32) <= 'z'; }
static int is_digit(int c) { return c >= '0' && c <= '9'; }

static int class_matches(int c, int cl) {
    int hit;
    switch (cl | 32) {
        case 'a': hit = is_alpha(c); break;
        case 'c': hit = c < 32 || c == 127; break;
        case 'd': hit = is_digit(c); break;
        case 'g': hit = c > ' ' && c < 127; break;
        case 'l': hit = c >= 'a' && c <= 'z'; break;
        case 'p': hit = c > ' ' && c < 127 && !is_alpha(c) && !is_digit(c); break;
        case 's': hit = c == ' ' || (c >= 9 && c <= 13); break;
        case 'u': hit = c >= 'A' && c <= 'Z'; break;
        case 'w': hit = is_alpha(c) || is_digit(c); break;
        case 'x': hit = is_digit(c) || ((c | 32) >= 'a' && (c | 32) <= 'f'); break;
        default: return cl == c;
    }
    if (!is_alpha(cl)) return cl == c;
    return hit != (cl >= 'A' && cl <= 'Z');
}

static int bracket_matches(const Matcher *m, int c, ptrdiff_t q, ptrdiff_t ec) {
    int sig = m->pat[q + 1] != '^';
    if (!sig) q++;
    while (++q < ec) {
        if (m->pat[q] == '%') {
            if (class_matches(c, m->pat[++q])) return sig;
        } else if (m->pat[q + 1] == '-' && q + 2 < ec) {
            q += 2;
            if (m->pat[q - 2] <= c && c <= m->pat[q]) return sig;
        } else if (m->pat[q] == c) return sig;
    }
    return !sig;
}

// 1, 0 or TOO_SLOW.
static int single_match(Matcher *m, ptrdiff_t s, ptrdiff_t p, ptrdiff_t ep) {
    if (!spend(m, m->pat[p] == '[' ? ep - p : 1)) return TOO_SLOW;
    if (s >= m->src_n) return 0;
    int c = m->src[s];
    switch (m->pat[p]) {
        case '.': return 1;
        case '%': return class_matches(c, m->pat[p + 1]);
        case '[': return bracket_matches(m, c, p, ep - 1);
        default: return m->pat[p] == c;
    }
}

static ptrdiff_t max_expand(Matcher *m, ptrdiff_t s, ptrdiff_t p, ptrdiff_t ep) {
    ptrdiff_t i = 0;
    int one;
    while ((one = single_match(m, s + i, p, ep)) == 1) i++;
    if (one < 0) return one;
    for (; i >= 0; i--) {
        ptrdiff_t r = match_at(m, s + i, ep + 1);
        if (r != NO_MATCH) return r;
    }
    return NO_MATCH;
}

static ptrdiff_t min_expand(Matcher *m, ptrdiff_t s, ptrdiff_t p, ptrdiff_t ep) {
    for (;; s++) {
        ptrdiff_t r = match_at(m, s, ep + 1);
        if (r != NO_MATCH) return r;
        int one = single_match(m, s, p, ep);
        if (one != 1) return one < 0 ? one : NO_MATCH;
    }
}

static ptrdiff_t start_capture(Matcher *m, ptrdiff_t s, ptrdiff_t p, ptrdiff_t what) {
    if (m->level >= MAX_CAPTURES) return MALFORMED;
    m->capture[m->level].init = s;
    m->capture[m->level].len = what;
    m->level++;
    ptrdiff_t r = match_at(m, s, p);
    if (r == NO_MATCH) m->level--;
    return r;
}

static ptrdiff_t end_capture(Matcher *m, ptrdiff_t s, ptrdiff_t p) {
    int i = m->level - 1;
    while (i >= 0 && m->capture[i].len != CAP_OPEN) i--;
    if (i < 0) return MALFORMED;
    m->capture[i].len = s - m->capture[i].init;
    ptrdiff_t r = match_at(m, s, p);
    if (r == NO_MATCH) m->capture[i].len = CAP_OPEN;
    return r;
}

static ptrdiff_t match_capture(Matcher *m, ptrdiff_t s, int digit) {
    int i = digit - '1';
    if (i < 0 || i >= m->level || m->capture[i].len == CAP_OPEN) return MALFORMED;
    ptrdiff_t len = m->capture[i].len;
    if (len < 0) return NO_MATCH;
    if (!spend(m, len)) return TOO_SLOW;
    if (m->src_n - s < len || memcmp(m->src + s, m->src + m->capture[i].init, len)) return NO_MATCH;
    return s + len;
}

static ptrdiff_t match_balance(Matcher *m, ptrdiff_t s, ptrdiff_t p) {
    if (p + 1 >= m->pat_n) return MALFORMED;
    if ((s < m->src_n ? m->src[s] : 0) != m->pat[p]) return NO_MATCH;
    size_t depth = 1;
    for (ptrdiff_t i = s + 1; i < m->src_n; i++) {
        if (!spend(m, 1)) return TOO_SLOW;
        if (m->src[i] == m->pat[p + 1]) {
            if (--depth == 0) return i + 1;
        } else if (m->src[i] == m->pat[p]) depth++;
    }
    return NO_MATCH;
}

static ptrdiff_t match_here(Matcher *m, ptrdiff_t s, ptrdiff_t p) {
    for (;;) {
        if (!spend(m, 1)) return TOO_SLOW;
        if (p == m->pat_n) return s;
        int c = m->pat[p], next = pat_at(m, p + 1);
        if (c == '(') return next == ')' ? start_capture(m, s, p + 2, CAP_POSITION) : start_capture(m, s, p + 1, CAP_OPEN);
        if (c == ')') return end_capture(m, s, p + 1);
        if (c == '$' && p + 1 == m->pat_n) return s == m->src_n ? s : NO_MATCH;
        if (c == '%' && next == 'b') {
            if ((s = match_balance(m, s, p + 2)) < 0) return s;
            p += 4;
            continue;
        }
        if (c == '%' && next == 'f') {
            p += 2;
            if (pat_at(m, p) != '[') return MALFORMED;
            ptrdiff_t ep = class_end(m, p);
            if (ep < 0) return ep;
            if (!spend(m, ep - p)) return TOO_SLOW;
            int prev = s == 0 ? 0 : m->src[s - 1], here = s < m->src_n ? m->src[s] : 0;
            if (bracket_matches(m, prev, p, ep - 1) || !bracket_matches(m, here, p, ep - 1)) return NO_MATCH;
            p = ep;
            continue;
        }
        if (c == '%' && is_digit(next)) {
            if ((s = match_capture(m, s, next)) < 0) return s;
            p += 2;
            continue;
        }
        ptrdiff_t ep = class_end(m, p);
        if (ep < 0) return ep;
        int suffix = pat_at(m, ep), one = single_match(m, s, p, ep);
        if (one < 0) return one;
        if (!one) {
            if (suffix != '*' && suffix != '?' && suffix != '-') return NO_MATCH;
            p = ep + 1;
        } else if (suffix == '?') {
            ptrdiff_t r = match_at(m, s + 1, ep + 1);
            if (r != NO_MATCH) return r;
            p = ep + 1;
        } else if (suffix == '+') return max_expand(m, s + 1, p, ep);
        else if (suffix == '*') return max_expand(m, s, p, ep);
        else if (suffix == '-') return min_expand(m, s, p, ep);
        else {
            s++;
            p = ep;
        }
    }
}

static ptrdiff_t match_at(Matcher *m, ptrdiff_t s, ptrdiff_t p) {
    if (m->depth == MAX_MATCH_DEPTH) return MALFORMED;
    m->depth++;
    ptrdiff_t r = match_here(m, s, p);
    m->depth--;
    return r;
}

// One attempt from each start, as lstrlib's search loops make them.
static ptrdiff_t attempt(Matcher *m, ptrdiff_t s) {
    m->level = 0;
    m->depth = 0;
    return match_at(m, s, 0);
}

// lstrlib's lmemfind: memchr for the first byte, then a compare of the whole needle at each hit.
static int plain_find(Matcher *m, ptrdiff_t s) {
    if (m->pat_n == 0 || m->pat_n > m->src_n - s) return 1;
    ptrdiff_t end = m->src_n - m->pat_n + 1;
    // memchr covers about 32 bytes in the time of one step.
    while (s < end) {
        const unsigned char *hit = memchr(m->src + s, m->pat[0], end - s);
        if (!hit) break;
        if (!spend(m, (hit - m->src - s) / 32 + m->pat_n)) return 0;
        if (!memcmp(hit, m->pat, m->pat_n)) return 1;
        s = hit - m->src + 1;
    }
    return spend(m, (end - s) / 32);
}

// lstrlib's posrelatI: 1-based, negative from the end. 0 where the call will raise.
static ptrdiff_t start_of(lua_State *l, int idx, ptrdiff_t len) {
    if (lua_isnoneornil(l, idx)) return 1;
    int ok;
    lua_Integer pos = lua_tointegerx(l, idx, &ok);
    if (!ok) return 0;
    if (pos > 0) return pos > len ? len + 2 : (ptrdiff_t)pos;
    return pos == 0 || pos < -len ? 1 : len + (ptrdiff_t)pos + 1;
}

static int is_plain(const Matcher *m) {
    for (ptrdiff_t i = 0; i < m->pat_n; i++)
        if (m->pat[i] && strchr("^$*+?.([%-", m->pat[i])) return 0;
    return 1;
}

// Walks the search the real call would make, counting its steps in m. False when it is too slow.
static int walk_pattern(lua_State *l, const char *call, Matcher *m) {
    int find = !strcmp(call, "find"), global = !strcmp(call, "gmatch"), replace = !strcmp(call, "gsub");
    int plain = find && (lua_toboolean(l, 5) || is_plain(m));
    int anchor = !global && !plain && m->pat_n > 0 && m->pat[0] == '^';
    if (anchor) m->pat++, m->pat_n--;
    ptrdiff_t start = replace ? 1 : start_of(l, 4, m->src_n);
    if (start == 0) return 1;
    if (start > m->src_n + 1) {
        if (!global) return 1;
        start = m->src_n + 1;
    }
    ptrdiff_t s = start - 1;
    if (plain) return plain_find(m, s);
    lua_Integer left = m->src_n + 1;
    if (replace && !lua_isnoneornil(l, 5)) {
        int ok;
        left = lua_tointegerx(l, 5, &ok);
        if (!ok) return 1;
    }
    ptrdiff_t last = -1;
    while (left > 0 && s <= m->src_n) {
        ptrdiff_t e = attempt(m, s);
        if (e == TOO_SLOW) return 0;
        if (e == MALFORMED) return 1;
        if (e >= 0 && !global && !replace) return 1;
        if (e >= 0 && e != last) {
            left--;
            s = last = e;
        } else s++;
        if (anchor) return 1;
    }
    return 1;
}

// fits(call, s, p, ...): false refuses the call; anything lstrlib raises on is left for it to raise.
static int fits_pattern(lua_State *l) {
    Host *h = host_of(l);
    int fits = 1;
    if (lua_type(l, 2) == LUA_TSTRING && lua_type(l, 3) == LUA_TSTRING) {
        size_t sn, pn;
        Matcher m = {0};
        m.src = (const unsigned char *)lua_tolstring(l, 2, &sn);
        m.pat = (const unsigned char *)lua_tolstring(l, 3, &pn);
        m.src_n = (ptrdiff_t)sn;
        m.pat_n = (ptrdiff_t)pn;
        fits = walk_pattern(l, lua_tostring(l, 1), &m);
        // Pattern steps spend the call's hook firings, so a loop of slow matches runs out like any loop.
        h->pattern_steps += m.steps;
        uint32_t firings = h->pattern_steps / HOOK_EVERY;
        h->pattern_steps %= HOOK_EVERY;
        if (firings <= h->steps) h->steps -= firings;
        else {
            h->steps = 0;
            lua_sethook(l, on_count, LUA_MASKCOUNT, 1);
            fits = 0;
        }
    }
    lua_pushboolean(l, fits);
    return 1;
}

// Timers are in microseconds; off is TIMER_OFF. The locals matter, since a skin can replace anything in globals or `string`.
// setmetatable refuses __gc as the hook does not run inside finalizers, and load takes text only as bytecode can corrupt memory.
static const char prelude[] =
    "local root, real_inside, fits = ...\n"
    "local skin_dir = string.gsub(root, \"\\\\\", \"/\")\n"
    "local sub, gsub, tostring, type, rawget, error = string.sub, string.gsub, tostring, type, rawget, error\n"
    "local function bounded(f, call)\n"
    "  return function(...)\n"
    "    if not fits(call, ...) then error(\"pattern too slow for a string this long\", 2) end\n"
    "    return f(...)\n"
    "  end\n"
    "end\n"
    "string.find, string.match = bounded(string.find, \"find\"), bounded(string.match, \"match\")\n"
    "string.gmatch, string.gsub = bounded(string.gmatch, \"gmatch\"), bounded(gsub, \"gsub\")\n"
    "local rep, move, insert, remove, tonumber, select = string.rep, table.move, table.insert, table.remove, tonumber, select\n"
    "local function counted(n) if (tonumber(n) or 0) > 1e7 then error(\"count too large for a skin\", 3) end end\n"
    "function string.rep(s, n, ...) counted(n) return rep(s, n, ...) end\n"
    "function table.move(a, f, e, ...) counted((tonumber(e) or 0) - (tonumber(f) or 0)) return move(a, f, e, ...) end\n"
    "function table.insert(a, pos, ...)\n"
    "  if type(a) == \"table\" and select(\"#\", ...) > 0 then counted(#a - (tonumber(pos) or 0)) end\n"
    "  return insert(a, pos, ...)\n"
    "end\n"
    "function table.remove(a, pos, ...)\n"
    "  if type(a) == \"table\" and pos ~= nil then counted(#a - (tonumber(pos) or 0)) end\n"
    "  return remove(a, pos, ...)\n"
    "end\n"
    "local module_path, raw_searchpath = package.path, package.searchpath\n"
    "package.searchpath = nil\n"
    "local function checked(path)\n"
    "  path = gsub(tostring(path), \"\\\\\", \"/\")\n"
    "  if sub(path, 1, #skin_dir + 1) == skin_dir .. \"/\" then path = sub(path, #skin_dir + 2) end\n"
    "  return real_inside(skin_dir .. \"/\" .. path)\n"
    "end\n"
    "local raw_setmetatable = setmetatable\n"
    "function setmetatable(t, mt)\n"
    "  if type(mt) == \"table\" and rawget(mt, \"__gc\") ~= nil then error(\"no finalizers in skins\", 2) end\n"
    "  return raw_setmetatable(t, mt)\n"
    "end\n"
    "package.loaded.main_state = main_state\n"
    "local stub = setmetatable({}, {})\n"
    "getmetatable(stub).__index = function() return stub end\n"
    "getmetatable(stub).__call = function() return stub end\n"
    "package.loaded.luajava = { bindClass = function() return stub end, newInstance = function() return stub end }\n"
    "luajava = package.loaded.luajava\n"
    "io = { open = function(_, mode)\n"
    "  if mode and mode:find(\"[wa]\") then return { write = function(f) return f end, close = function() end, flush = function() end } end\n"
    "  return nil, \"no file access in skins\"\n"
    "end }\n"
    "package.loaded.io = io\n"
    "for _, k in ipairs({ \"execute\", \"exit\", \"getenv\", \"remove\", \"rename\", \"setlocale\", \"tmpname\" }) do os[k] = nil end\n"
    "package.loadlib, string.dump = nil, nil\n"
    "local raw_load, raw_loadfile = load, loadfile\n"
    "function load(chunk, name, _, ...) return raw_load(chunk, name, \"t\", ...) end\n"
    "function loadfile(path, _, ...)\n"
    "  local safe, e = checked(path)\n"
    "  if not safe then return nil, e end\n"
    "  return raw_loadfile(safe, \"t\", ...)\n"
    "end\n"
    "function dofile(path)\n"
    "  local f, e = loadfile(path)\n"
    "  if not f then error(e, 0) end\n"
    "  return f()\n"
    "end\n"
    "package.searchers[4], package.searchers[3] = nil, nil\n"
    "package.searchers[2] = function(name)\n"
    "  local path, e = raw_searchpath(name, module_path)\n"
    "  if not path then return e end\n"
    "  local f, le = loadfile(path)\n"
    "  if not f then error(le, 0) end\n"
    "  return f, path\n"
    "end\n"
    "local T = {}\n"
    "function T.now_timer(id) local t = main_state.timer(id); if t == main_state.TIMER_OFF then return 0 end return main_state.time() - t end\n"
    "function T.is_timer_on(id) return main_state.timer(id) ~= main_state.TIMER_OFF end\n"
    "function T.is_timer_off(id) return main_state.timer(id) == main_state.TIMER_OFF end\n"
    "function T.new_passive_timer() return function() return main_state.TIMER_OFF end end\n"
    "function T.timer_observe_boolean(f)\n"
    "  local on = main_state.TIMER_OFF\n"
    "  return function() if f() then if on == main_state.TIMER_OFF then on = main_state.time() end else on = main_state.TIMER_OFF end return on end\n"
    "end\n"
    "function T.timer_observe_number(f)\n"
    "  local v, on = nil, main_state.TIMER_OFF\n"
    "  return function() local x = f(); if x ~= v then v = x; on = main_state.time() end return on end\n"
    "end\n"
    "package.loaded.timer_util = T\n"
    "package.loaded.event_util = setmetatable({}, { __index = function() return function() return function() end end end })\n";

// Results

static void put(Host *h, const char *s, size_t n) {
    if (h->out_failed) return;
    if (h->out_cap - h->out_n < n) {
        size_t cap = (h->out_n + n) * 2;
        char *grown = realloc(h->out, cap);
        if (!grown) {
            h->out_failed = 1;
            return;
        }
        h->out = grown;
        h->out_cap = cap;
    }
    memcpy(h->out + h->out_n, s, n);
    h->out_n += n;
}

static void put_text(Host *h, const char *s, size_t n) {
    put(h, "\"", 1);
    size_t from = 0;
    for (size_t i = 0; i < n; i++) {
        unsigned char c = (unsigned char)s[i];
        if (c >= 32 && c != '"' && c != '\\') continue;
        char esc[8];
        put(h, s + from, i - from);
        put(h, esc, SDL_snprintf(esc, sizeof esc, "\\u%04x", c));
        from = i + 1;
    }
    put(h, s + from, n - from);
    put(h, "\"", 1);
}

// Writes the value at `idx` as JSON, a function as {"__fn": its registry ref}. False when it is too big.
static int put_value(Host *h, int idx, int depth, uint32_t *nodes) {
    lua_State *l = h->l;
    char num[64];
    if (depth > MAX_DEPTH) return put(h, "null", 4), 1;
    if (++*nodes > MAX_NODES || !lua_checkstack(l, 6)) return 0;
    idx = lua_absindex(l, idx);
    switch (lua_type(l, idx)) {
        case LUA_TNUMBER: {
            double v = lua_tonumber(l, idx);
            int n;
            if (lua_isinteger(l, idx)) n = SDL_snprintf(num, sizeof num, "%lld", (long long)lua_tointeger(l, idx));
            else if (isnan(v)) n = SDL_snprintf(num, sizeof num, "null");
            // Rounded to what a skin number can hold, so no locale or exponent matters.
            else n = SDL_snprintf(num, sizeof num, "%lld.0", (long long)fmax(fmin(v, 2e9), -2e9));
            put(h, num, n);
            return 1;
        }
        case LUA_TSTRING: {
            size_t n;
            const char *s = lua_tolstring(l, idx, &n);
            *nodes += (uint32_t)(n / BYTES_PER_NODE);
            if (*nodes > MAX_NODES) return 0;
            put_text(h, s, n);
            return 1;
        }
        case LUA_TBOOLEAN:
            if (lua_toboolean(l, idx)) put(h, "true", 4); else put(h, "false", 5);
            return 1;
        case LUA_TFUNCTION:
            lua_pushvalue(l, idx);
            put(h, num, SDL_snprintf(num, sizeof num, "{\"__fn\":%d}", luaL_ref(l, LUA_REGISTRYINDEX)));
            return 1;
        case LUA_TTABLE: {
            lua_Unsigned count = lua_rawlen(l, idx);
            if (count > 0) {
                for (lua_Unsigned i = 1; i <= count; i++) {
                    put(h, i == 1 ? "[" : ",", 1);
                    lua_rawgeti(l, idx, (lua_Integer)i);
                    if (!put_value(h, -1, depth + 1, nodes)) return 0;
                    lua_pop(l, 1);
                }
                put(h, "]", 1);
                return 1;
            }
            const char *sep = "{";
            lua_pushnil(l);
            while (lua_next(l, idx)) {
                if (++*nodes > MAX_NODES) return 0;
                if (lua_type(l, -2) == LUA_TSTRING) {
                    size_t n;
                    const char *key = lua_tolstring(l, -2, &n);
                    *nodes += (uint32_t)(n / BYTES_PER_NODE);
                    if (*nodes > MAX_NODES) return 0;
                    put(h, sep, 1);
                    sep = ",";
                    put_text(h, key, n);
                    put(h, ":", 1);
                    if (!put_value(h, -1, depth + 1, nodes)) return 0;
                }
                lua_pop(l, 1);
            }
            if (*sep == '{') put(h, "{", 1);
            put(h, "}", 1);
            return 1;
        }
        default:
            put(h, "null", 4);
            return 1;
    }
}

// Blood's side

static void free_facts(Facts *f) {
    void *all[] = {f->num_ids, f->float_ids, f->option_ids, f->text_ids, f->nums, f->timers, f->floats, f->text_ends, f->text};
    for (size_t i = 0; i < sizeof all / sizeof *all; i++) free(all[i]);
    *f = (Facts){0};
}

void actuon_lua_close(uint64_t raw) {
    Host *h = (Host *)(uintptr_t)raw;
    if (!h) return;
    if (h->l) lua_close(h->l);
    free_facts(&h->facts);
    for (size_t i = h->sound_at; i < h->sound_n; i++) free(h->sounds[i].path);
    while (h->picks) {
        Pick *next = h->picks->next;
        free(h->picks->path);
        free(h->picks->name);
        free(h->picks);
        h->picks = next;
    }
    free(h->out);
    free(h);
}

uint64_t actuon_lua_open(const char *dir) {
    Host *h = calloc(1, sizeof *h);
    if (!h) return 0;
    h->steps = LOAD_STEPS;
    h->deadline_ns = UINT64_MAX;
    if (strlen(dir) >= PATH_CAP || !real_path(dir, h->root) || !(h->l = lua_newstate(capped_alloc, h))) {
        actuon_lua_close((uint64_t)(uintptr_t)h);
        return 0;
    }
    strcpy(h->dir, dir);
    lua_State *l = h->l;
    lua_sethook(l, on_count, LUA_MASKCOUNT, HOOK_EVERY);
    // os is reduced to time and date by the prelude.
    const luaL_Reg libs[] = {{"_G", luaopen_base}, {"package", luaopen_package}, {"string", luaopen_string}, {"table", luaopen_table}, {"math", luaopen_math}, {"utf8", luaopen_utf8}, {"os", luaopen_os}};
    for (size_t i = 0; i < sizeof libs / sizeof *libs; i++) {
        luaL_requiref(l, libs[i].name, libs[i].func, 1);
        lua_pop(l, 1);
    }
    lua_getglobal(l, "package");
    lua_pushfstring(l, "%s/?.lua;%s/?.luaskin", dir, dir);
    lua_setfield(l, -2, "path");
    lua_pushstring(l, "");
    lua_setfield(l, -2, "cpath");
    lua_pop(l, 1);
    luaL_newlib(l, main_state);
    lua_pushinteger(l, TIMER_OFF);
    lua_setfield(l, -2, "TIMER_OFF");
    lua_setglobal(l, "main_state");
    int bad = luaL_loadstring(l, prelude) != LUA_OK;
    if (!bad) {
        lua_pushstring(l, dir);
        lua_pushcfunction(l, real_inside);
        lua_pushcfunction(l, fits_pattern);
        bad = protected_call(h, 3, 0, LOAD_STEPS) != LUA_OK;
    }
    if (bad) {
        actuon_lua_close((uint64_t)(uintptr_t)h);
        return 0;
    }
    return (uint64_t)(uintptr_t)h;
}

static int fail_text(Host *h) {
    // A script can raise a table, which has no text.
    const char *text = lua_type(h->l, -1) == LUA_TSTRING ? lua_tostring(h->l, -1) : "error without a message";
    h->out_n = 0;
    put(h, text, strlen(text));
    lua_settop(h->l, 0);
    return 1;
}

// 0 leaves the table a script answers in `out` as JSON, 1 its error message there, 2 nothing for a value that is no skin.
static int run_loaded(Host *h, int loaded, uint32_t steps, int results) {
    h->out_n = 0;
    h->out_failed = 0;
    if (loaded != LUA_OK || protected_call(h, 0, results, steps) != LUA_OK) return fail_text(h);
    uint32_t nodes = 0;
    int ok = !results || (lua_type(h->l, -1) == LUA_TTABLE && put_value(h, -1, 0, &nodes) && !h->out_failed);
    lua_settop(h->l, 0);
    return ok ? 0 : 2;
}

int actuon_lua_file(uint64_t raw, const char *path) {
    Host *h = (Host *)(uintptr_t)raw;
    h->capped = 1; // lua_load protects itself, and a script file can be any size
    int loaded = luaL_loadfilex(h->l, path, "t");
    h->capped = 0;
    return run_loaded(h, loaded, LOAD_STEPS, 1);
}

int actuon_lua_text(uint64_t raw, const char *text, int results, int short_call) {
    Host *h = (Host *)(uintptr_t)raw;
    h->capped = 1;
    int loaded = luaL_loadstring(h->l, text);
    h->capped = 0;
    return run_loaded(h, loaded, short_call ? CALL_STEPS : LOAD_STEPS, results);
}

// Gives scripts skin_config, a table `text` answers, with get_path in it.
int actuon_lua_config(uint64_t raw, const char *text) {
    Host *h = (Host *)(uintptr_t)raw;
    if (luaL_loadstring(h->l, text) != LUA_OK || protected_call(h, 0, 1, LOAD_STEPS) != LUA_OK) return fail_text(h);
    lua_pushcfunction(h->l, get_path);
    lua_setfield(h->l, -2, "get_path");
    lua_setglobal(h->l, "skin_config");
    return 0;
}

// The name get_path answers for a wildcard the header lists. A later entry wins.
void actuon_lua_pick(uint64_t raw, const char *path, const char *name) {
    Host *h = (Host *)(uintptr_t)raw;
    Pick *p = malloc(sizeof *p);
    if (!p) return;
    *p = (Pick){h->picks, strdup(path), strdup(name)};
    if (p->path && p->name) h->picks = p;
    else {
        free(p->path);
        free(p->name);
        free(p);
    }
}

static void *copy_of(const void *from, size_t bytes, int *ok) {
    void *out = malloc(bytes ? bytes : 1);
    if (out) memcpy(out, from, bytes);
    else *ok = 0;
    return out;
}

void actuon_lua_facts(uint64_t raw, int64_t now_ms, const int32_t *num_ids, const int64_t *nums, size_t num_n, const int32_t *float_ids, const double *floats, size_t float_n, const int32_t *option_ids, size_t option_n, const int32_t *text_ids, const uint64_t *text_ends, size_t text_n, const char *text, size_t text_bytes, const int64_t *timers, size_t timer_n) {
    Host *h = (Host *)(uintptr_t)raw;
    int ok = 1;
    free_facts(&h->facts);
    Facts f = {0};
    f.num_ids = copy_of(num_ids, num_n * sizeof *num_ids, &ok);
    f.nums = copy_of(nums, num_n * sizeof *nums, &ok);
    f.float_ids = copy_of(float_ids, float_n * sizeof *float_ids, &ok);
    f.floats = copy_of(floats, float_n * sizeof *floats, &ok);
    f.option_ids = copy_of(option_ids, option_n * sizeof *option_ids, &ok);
    f.text_ids = copy_of(text_ids, text_n * sizeof *text_ids, &ok);
    f.text_ends = copy_of(text_ends, text_n * sizeof *text_ends, &ok);
    f.text = copy_of(text, text_bytes, &ok);
    f.timers = copy_of(timers, timer_n * sizeof *timers, &ok);
    f.num_n = num_n;
    f.float_n = float_n;
    f.option_n = option_n;
    f.text_n = text_n;
    f.timer_n = timer_n;
    f.now_us = now_ms * 1000;
    if (ok) h->facts = f; else free_facts(&f);
}

// While a skin loads: scripts may read the facts, and sounds are only decoded when `quiet`.
void actuon_lua_loading(uint64_t raw, int on, int quiet) {
    Host *h = (Host *)(uintptr_t)raw;
    h->reading = on;
    h->quiet = quiet;
}

// Leaves the callback's result on top. The caller clears the stack.
static int call_ref(Host *h, int32_t ref) {
    lua_rawgeti(h->l, LUA_REGISTRYINDEX, ref);
    h->reading = 1;
    int got = protected_call(h, 0, 1, CALL_STEPS);
    h->reading = 0;
    return got == LUA_OK;
}

int32_t actuon_lua_bool(uint64_t raw, int32_t ref) {
    Host *h = (Host *)(uintptr_t)raw;
    int got = call_ref(h, ref) && lua_toboolean(h->l, -1);
    lua_settop(h->l, 0);
    return got;
}

double actuon_lua_num(uint64_t raw, int32_t ref) {
    Host *h = (Host *)(uintptr_t)raw;
    double v = call_ref(h, ref) ? lua_tonumber(h->l, -1) : 0;
    lua_settop(h->l, 0);
    // Callers turn this into integers, so it is clamped, keeping its sign: TIMER_OFF must stay negative.
    return isnan(v) ? 0 : fmax(fmin(v, 9e15), -9e15);
}

void actuon_lua_str(uint64_t raw, int32_t ref) {
    Host *h = (Host *)(uintptr_t)raw;
    h->out_n = 0;
    h->out_failed = 0;
    // A number becomes text here, which allocates, so only strings and numbers are asked for it.
    if (call_ref(h, ref) && lua_isstring(h->l, -1)) {
        size_t n;
        const char *s = lua_tolstring(h->l, -1, &n);
        put(h, s, n < MAX_TEXT ? n : MAX_TEXT);
    }
    lua_settop(h->l, 0);
}

uint64_t actuon_lua_out(uint64_t raw) { return (uint64_t)(uintptr_t)((Host *)(uintptr_t)raw)->out; }
uint64_t actuon_lua_out_len(uint64_t raw) { return ((Host *)(uintptr_t)raw)->out_n; }

// The next sound a script asked for: its op, or -1 for none, with the path in `out`.
int32_t actuon_lua_sound(uint64_t raw, float *gain) {
    Host *h = (Host *)(uintptr_t)raw;
    h->out_n = 0;
    h->out_failed = 0;
    if (h->sound_at == h->sound_n) {
        h->sound_at = h->sound_n = 0;
        return -1;
    }
    Sound s = h->sounds[h->sound_at++];
    put(h, s.path, strlen(s.path));
    free(s.path);
    *gain = s.gain;
    return s.op;
}

// For tests: a callback's ref from its source, or 0.
int32_t actuon_lua_ref(uint64_t raw, const char *text) {
    Host *h = (Host *)(uintptr_t)raw;
    if (luaL_loadstring(h->l, text) != LUA_OK) return lua_settop(h->l, 0), 0;
    return luaL_ref(h->l, LUA_REGISTRYINDEX);
}
