#include <stddef.h>
#include <stdint.h>

typedef struct {
    void *context;
    void *(*alloc)(void *, size_t);
    void *(*realloc)(void *, void *, size_t);
    void (*free)(void *, void *);
} GkImageAllocator;

static _Thread_local const GkImageAllocator *active_allocator;

static unsigned char *inflate_png(const unsigned char *data, int len, uint32_t *raw_len,
                                  uint32_t width, uint32_t height, int bits_per_pixel, int interlace);

#define STB_IMAGE_STATIC
#define STB_IMAGE_IMPLEMENTATION
#define STBI_ONLY_JPEG
#define STBI_ONLY_PNG
#define STBI_NO_STDIO
#define STBI_NO_HDR
#define STBI_NO_LINEAR
// The private stb instance has no configuration setters in use and never writes a failure reason.
#define STBI_NO_THREAD_LOCALS
#define STBI_NO_FAILURE_STRINGS
#define STBI_MAX_DIMENSIONS 16384
#define STBI_MALLOC(size) active_allocator->alloc(active_allocator->context, size)
#define STBI_REALLOC(ptr, size) active_allocator->realloc(active_allocator->context, ptr, size)
#define STBI_FREE(ptr) active_allocator->free(active_allocator->context, ptr)
#include "stb_image.h"

static uint32_t adler32(const unsigned char *data, uint32_t len)
{
    uint32_t a = 1, b = 0;
    while (len != 0) {
        // 5552 bytes keep both sums within uint32_t before reducing modulo 65521.
        uint32_t count = len < 5552 ? len : 5552;
        len -= count;
        for (uint32_t i = 0; i < count; ++i) {
            a += *data++;
            b += a;
        }
        a %= 65521;
        b %= 65521;
    }
    return (b << 16) | a;
}

static unsigned char *inflate_png(const unsigned char *data, int len, uint32_t *raw_len,
                                  uint32_t width, uint32_t height, int bits_per_pixel, int interlace)
{
    if (len < 6 || data[0] >> 4 > 7) return NULL;
    static const unsigned char x_start[] = {0, 4, 0, 2, 0, 1, 0};
    static const unsigned char y_start[] = {0, 0, 4, 0, 2, 0, 1};
    static const unsigned char x_step[] = {8, 8, 4, 4, 2, 2, 1};
    static const unsigned char y_step[] = {8, 8, 8, 4, 4, 2, 2};
    uint32_t size = ((width * bits_per_pixel + 7) / 8 + 1) * height;
    if (interlace) {
        size = 0;
        for (int pass = 0; pass < 7; ++pass) {
            if (width <= x_start[pass] || height <= y_start[pass]) continue;
            uint32_t cols = (width - x_start[pass] + x_step[pass] - 1) / x_step[pass];
            uint32_t rows = (height - y_start[pass] + y_step[pass] - 1) / y_step[pass];
            size += ((cols * bits_per_pixel + 7) / 8 + 1) * rows;
        }
    }

    // Use stb's fixed-size inflater so an oversized DEFLATE stream cannot grow the buffer.
    unsigned char *raw = STBI_MALLOC(size);
    if (raw == NULL) return NULL;
    const unsigned char *footer = data + len - 4;
    uint32_t expected = (uint32_t)footer[0] << 24 | (uint32_t)footer[1] << 16 |
                        (uint32_t)footer[2] << 8 | footer[3];
    stbi__zbuf stream;
    stream.zbuffer = (unsigned char *)data;
    stream.zbuffer_end = (unsigned char *)data + len;
    if (stbi__do_zlib(&stream, (char *)raw, (int)size, 0, 1) &&
        stream.zout == (char *)raw + size) {
        // Allow Huffman lookahead into the footer, but require all 32 footer bits
        // and at most seven alignment bits to remain unread.
        int buffered = stream.num_bits - stream.implicit_bits - (stream.hit_zeof_once ? 16 : 0);
        int64_t unread = (int64_t)(stream.zbuffer_end - stream.zbuffer) * 8 + buffered;
        if (unread >= 32 && unread < 40 && adler32(raw, size) == expected) {
            *raw_len = size;
            return raw;
        }
    }
    STBI_FREE(raw);
    return NULL;
}

__attribute__((visibility("hidden")))
unsigned char *gk_host_decode_image(const unsigned char *bytes, int len, int *width, int *height,
                                    const GkImageAllocator *allocator)
{
    const GkImageAllocator *previous = active_allocator;
    active_allocator = allocator;
    unsigned char *pixels = stbi_load_from_memory(bytes, len, width, height, NULL, STBI_rgb_alpha);
    active_allocator = previous;
    return pixels;
}
