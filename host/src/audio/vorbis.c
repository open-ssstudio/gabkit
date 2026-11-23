// The only translation unit of the vendored stb_vorbis. The decoder reads from memory only, takes all its memory
// from a caller-provided arena, and supports mono and stereo; src/audio/ogg.zig declares the few entry points it uses.
#define STB_VORBIS_NO_STDIO
#define STB_VORBIS_NO_PUSHDATA_API
#define STB_VORBIS_NO_INTEGER_CONVERSION
#define STB_VORBIS_NO_COMMENTS
#define STB_VORBIS_MAX_CHANNELS 2

#include <limits.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
// stb_vorbis guards some internal invariants, such as the seek bookkeeping, with assert. Keep them in release builds: a
// violated one aborts instead of continuing past an out-of-range index. The decode benchmark shows no measurable cost.
#undef NDEBUG
#include <assert.h>
#if defined(_MSC_VER) || defined(__MINGW32__)
#include <malloc.h>
#endif
#if defined(__linux__) || defined(__linux) || defined(__sun__) || defined(__EMSCRIPTEN__) || defined(__NEWLIB__)
#include <alloca.h>
#endif

// With an arena stb_vorbis never allocates; its malloc, free and alloca call sites are the fallbacks for decoding
// without one. Turn them into traps so the mixer's "no allocation on the audio thread" holds by construction.
#undef alloca
static void *gk_vorbis_forbidden(void) { __builtin_trap(); }
#define malloc(size) gk_vorbis_forbidden()
#define free(ptr) ((void)gk_vorbis_forbidden())
#define alloca(size) gk_vorbis_forbidden()

#include "../../third_party/stb_vorbis/stb_vorbis.c"
