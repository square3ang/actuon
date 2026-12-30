typedef struct Page {
    struct Page *next;
    Buffer buffer;
    uint8_t *data;
    size_t used, size;
} Page;

static bool map_page(Page *page);
static void free_buffer(Buffer buffer);

static void reset_pages(Page **pages, bool all) {
    while (*pages) {
        Page *p = *pages;
        if (all || !p->used) {
            *pages = p->next;
            free_buffer(p->buffer);
            SDL_free(p);
        } else {
            p->used = 0;
            pages = &p->next;
        }
    }
}

static Page *reserve(Page **pages, size_t size, size_t alignment, size_t *offset) {
    for (; *pages; pages = &(*pages)->next) {
        Page *p = *pages;
        *offset = (p->used + alignment - 1) & ~(alignment - 1);
        if (*offset + size <= p->size) {
            p->used = *offset + size;
            return p;
        }
    }
    Page *p = SDL_calloc(1, sizeof *p);
    if (!p) return NULL;
    p->size = SDL_max(size, 2u << 20);
    if (!map_page(p)) {
        free_buffer(p->buffer);
        SDL_free(p);
        return NULL;
    }
    *offset = 0;
    p->used = size;
    *pages = p;
    return p;
}
