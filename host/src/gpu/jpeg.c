#include <SDL3/SDL_stdinc.h>

#define STB_IMAGE_STATIC
#define STB_IMAGE_IMPLEMENTATION
#define STBI_ONLY_JPEG
#define STBI_NO_STDIO
#define STBI_NO_HDR
#define STBI_NO_LINEAR
#define STBI_MALLOC SDL_malloc
#define STBI_REALLOC SDL_realloc
#define STBI_FREE SDL_free
#include "stb_image.h"

__attribute__((visibility("hidden")))
unsigned char *gk_host_decode_jpeg(const unsigned char *bytes, int len, int *width, int *height)
{
    return stbi_load_from_memory(bytes, len, width, height, NULL, STBI_rgb_alpha);
}
