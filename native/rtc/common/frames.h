// The writer of src/calls/FrameMailbox.zig: pictures of one track in memory that Zatrix shares. The
// memory has kTracks mailboxes, and the low byte of a track ID is the number of its mailbox.
#pragma once
#include <atomic>
#include <cstddef>
#include <cstdint>

namespace zatrix {

constexpr size_t kSlots = 3;
constexpr size_t kTracks = 8;
constexpr uint32_t kMaxSide = 4096;
constexpr size_t kFrameCapacity = 1920 * 1080 * 4;

enum SlotState : uint32_t { kFree, kWriting, kReady, kLeased };

struct Slot {
  std::atomic<uint32_t> state;
  uint32_t width;
  uint32_t height;
  uint32_t stride;  // Bytes per row.
  uint64_t generation;
  uint8_t reserved[40];
};
static_assert(sizeof(Slot) == 64 && std::atomic<uint32_t>::is_always_lock_free);

constexpr size_t align_up(size_t value, size_t to) { return (value + to - 1) / to * to; }
constexpr size_t kSlotBytes = align_up(kFrameCapacity, 64);
constexpr size_t kMailboxBytes = align_up(kSlots * (sizeof(Slot) + kSlotBytes), 64 * 1024);

class Mailbox {
 public:
  Mailbox() = default;
  explicit Mailbox(uint8_t* memory) : slots_(reinterpret_cast<Slot*>(memory)), pixels_(memory + kSlots * sizeof(Slot)) {}

  // Where to put a BGRA picture, or null to drop it: it does not fit, or Zatrix is behind.
  uint8_t* reserve(uint32_t width, uint32_t height) {
    if (!slots_ || width == 0 || height == 0 || width > kMaxSide || height > kMaxSide) return nullptr;
    if (static_cast<size_t>(width) * height * 4 > kFrameCapacity) return nullptr;
    index_ = claim();
    if (index_ == kSlots) return nullptr;
    slots_[index_].width = width;
    slots_[index_].height = height;
    slots_[index_].stride = width * 4;
    return pixels_ + index_ * kSlotBytes;
  }

  // Publishes what `reserve` gave out. Returns the generation for `frame_ready`.
  uint64_t commit() {
    slots_[index_].generation = ++written_;
    slots_[index_].state.store(kReady, std::memory_order_release);
    return written_;
  }

 private:
  size_t claim() {
    for (size_t i = 0; i < kSlots; i++) {
      uint32_t expected = kFree;
      if (slots_[i].state.compare_exchange_strong(expected, kWriting, std::memory_order_acq_rel)) return i;
    }
    size_t oldest = kSlots;
    for (size_t i = 0; i < kSlots; i++) {
      if (slots_[i].state.load(std::memory_order_acquire) != kReady) continue;
      if (oldest == kSlots || slots_[i].generation < slots_[oldest].generation) oldest = i;
    }
    if (oldest == kSlots) return kSlots;
    uint32_t expected = kReady;
    return slots_[oldest].state.compare_exchange_strong(expected, kWriting, std::memory_order_acq_rel) ? oldest : kSlots;
  }

  Slot* slots_ = nullptr;
  uint8_t* pixels_ = nullptr;
  size_t index_ = kSlots;
  uint64_t written_ = 0;
};

}  // namespace zatrix
