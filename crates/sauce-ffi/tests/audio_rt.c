/* Link against the same library used by the generated bindings. */
#include "sauce_audio_rt.h"

int main(void) {
    float buffer[4] = {1, 2, 3, 4};
    if (sauce_rt_is_playing(0) ||
        sauce_rt_render_interleaved(0, buffer, 2, 48000) != 0) {
        return 1;
    }
    for (size_t i = 0; i < 4; ++i) {
        if (buffer[i] != 0.0f) {
            return 2;
        }
    }
    return 0;
}
