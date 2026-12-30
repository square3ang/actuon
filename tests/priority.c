#include "../packages/client/src/input/native_keys.c"
#include <assert.h>
#include <stdio.h>

int main(void) {
    assert(SDL_Init(0));
    int raised = 0;
    for (int i = 0; i < 7; i++) {
        uint64_t state = actuon_priority_begin();
        raised += state != 0;
        actuon_priority_end(state);
        assert((sched_getscheduler(0) & ~SCHED_RESET_ON_FORK) == SCHED_OTHER);
    }
    printf("raised %d/7, normal on return 7/7\n", raised);
    SDL_Quit();
}
