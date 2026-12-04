// stb's decoder (PNG and JPEG) and PNG writer, private to this tool: the asset baker already links another stb build, so every stb symbol is static here.
#define STBI_ONLY_PNG
#define STBI_ONLY_JPEG
#define STBI_NO_STDIO
#define STBI_NO_FAILURE_STRINGS
#define STBI_MAX_DIMENSIONS 16384
#define STB_IMAGE_STATIC
#define STB_IMAGE_IMPLEMENTATION
#include "stb_image.h"

#define STBI_WRITE_NO_STDIO
#define STB_IMAGE_WRITE_STATIC
#define STB_IMAGE_WRITE_IMPLEMENTATION
#include "stb_image_write.h"

unsigned char *impostor_decode(const unsigned char *bytes, int len, int *w, int *h) {
    int channels;
    return stbi_load_from_memory(bytes, len, w, h, &channels, 4);
}

void impostor_free(void *p) { stbi_image_free(p); }

unsigned char *impostor_encode_png(const unsigned char *rgba, int w, int h, int *len) {
    return stbi_write_png_to_mem(rgba, w * 4, w, h, 4, len);
}
