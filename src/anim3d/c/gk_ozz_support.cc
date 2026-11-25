// Replacements for ozz's two global-state translation units, so linking ozz adds no static constructors, no iostream
// initialisation and no leak check at exit (docs/3d.md "Animation"):
//  - base/memory/allocator.cc: ozz's default heap allocator is a global object with a leak assert in its destructor. This
//    one is built on first use in static storage, never destroyed, and counts allocations for the zero-allocation tests.
//  - base/log.cc: ozz logs through std::clog/cout/cerr, which drags the C++ standard streams into the program. Here every
//    logger writes to a private string stream that is dropped; the wrapper reports failures through return codes.

#include <atomic>
#include <cstdlib>
#include <new>
#include <sstream>

#include "gk_ozz.h"
#include "ozz/base/log.h"
#include "ozz/base/maths/math_ex.h"
#include "ozz/base/memory/allocator.h"

namespace ozz {
namespace memory {
namespace {

struct Header {
  void* unaligned;
  size_t size;
};

std::atomic<size_t> g_live{0};
std::atomic<size_t> g_total{0};

class CountingAllocator : public Allocator {
 public:
  void* Allocate(size_t _size, size_t _alignment) override {
    const size_t to_allocate = _size + sizeof(Header) + _alignment - 1;
    char* unaligned = reinterpret_cast<char*>(std::malloc(to_allocate));
    if (!unaligned) {
      return nullptr;
    }
    char* aligned = ozz::Align(unaligned + sizeof(Header), _alignment);
    Header* header = reinterpret_cast<Header*>(aligned - sizeof(Header));
    header->unaligned = unaligned;
    header->size = _size;
    g_live.fetch_add(1, std::memory_order_relaxed);
    g_total.fetch_add(1, std::memory_order_relaxed);
    return aligned;
  }

  void Deallocate(void* _block) override {
    if (_block) {
      Header* header = reinterpret_cast<Header*>(reinterpret_cast<char*>(_block) - sizeof(Header));
      std::free(header->unaligned);
      g_live.fetch_sub(1, std::memory_order_relaxed);
    }
  }
};

// Built on first use in static storage and never destroyed (no guard variable, no atexit entry).
alignas(CountingAllocator) unsigned char g_storage[sizeof(CountingAllocator)];
std::atomic<int> g_state{0};
std::atomic<Allocator*> g_override{nullptr};

Allocator* BuiltIn() {
  int expected = 0;
  if (g_state.compare_exchange_strong(expected, 1)) {
    new (g_storage) CountingAllocator();
    g_state.store(2);
  } else {
    while (g_state.load() != 2) {
    }
  }
  return reinterpret_cast<CountingAllocator*>(g_storage);
}

}  // namespace

Allocator* default_allocator() {
  Allocator* o = g_override.load();
  return o ? o : BuiltIn();
}

Allocator* SetDefaulAllocator(Allocator* _allocator) {
  Allocator* previous = g_override.exchange(_allocator);
  return previous ? previous : BuiltIn();
}

}  // namespace memory

namespace log {
namespace {
Level g_level = kStandard;
}

Level SetLevel(Level _level) {
  const Level previous = g_level;
  g_level = _level;
  return previous;
}

Level GetLevel() { return g_level; }

namespace {
// The base class takes ownership of the string stream the derived constructors hand it. When the allocator has none to give
// (out of memory), the logger writes to a shared stream that has no buffer: it discards everything and is never freed.
std::ostream& NewLogStream() {
  if (std::ostringstream* s = ozz::New<std::ostringstream>()) return *s;
  static std::ostream discard(nullptr);
  return discard;
}
}  // namespace

LogV::LogV() : Logger(NewLogStream(), kVerbose) {}
Log::Log() : Logger(NewLogStream(), kStandard) {}
Out::Out() : Logger(NewLogStream(), kStandard) {}
Err::Err() : Logger(NewLogStream(), kStandard) {}

Logger::Logger(std::ostream& _stream, Level) : stream_(_stream), local_stream_(_stream.rdbuf() != nullptr) {}
Logger::~Logger() {
  if (local_stream_) {
    ozz::Delete(static_cast<std::ostringstream*>(&stream_));
  }
}

FloatPrecision::FloatPrecision(const Logger& _logger, int _precision)
    : precision_(_logger.stream().precision(_precision)),
      format_(_logger.stream().setf(std::ios_base::fixed, std::ios_base::floatfield)),
      stream_(_logger.stream()) {}
FloatPrecision::~FloatPrecision() {
  stream_.precision(precision_);
  stream_.setf(format_, std::ios_base::floatfield);
}

}  // namespace log
}  // namespace ozz

extern "C" void gk_ozz_alloc_stats(size_t* live, size_t* total) {
  if (live) *live = ozz::memory::g_live.load();
  if (total) *total = ozz::memory::g_total.load();
}
