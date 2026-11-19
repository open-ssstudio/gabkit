#include <freetype/config/public-macros.h>

/* FreeType's public declarations override -fvisibility=hidden. */
#undef FT_PUBLIC_FUNCTION_ATTRIBUTE
#define FT_PUBLIC_FUNCTION_ATTRIBUTE __attribute__((visibility("hidden")))
