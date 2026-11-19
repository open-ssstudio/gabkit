#include "SDL_internal.h"

/* SDL_malloc.c uses dlmalloc when HAVE_MALLOC is absent. The text-stress
 * allocator hooks use libc to query the sizes of SDL's original allocations. */
#ifndef HAVE_MALLOC
#error "GabKit text-stress requires SDL to use the libc allocator"
#endif
