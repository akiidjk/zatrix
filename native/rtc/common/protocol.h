// The messages between Zatrix and this helper. src/calls/Protocol.zig describes the layout and wins if
// the two differ. All numbers are little-endian. Tags follow the order of the fields in
// src/calls/MediaEngine.zig, so a change there needs a new kVersion here and there.
#pragma once
#include <cstdint>
#include <string>
#include <utility>
#include <vector>

namespace zatrix {

constexpr uint8_t kVersion = 1;
constexpr size_t kHeaderLen = 8;
constexpr uint32_t kMaxPayload = 256 * 1024;
constexpr uint32_t kMaxItems = 256;

enum class Kind : uint8_t { command = 1, event = 2, hello = 3 };

enum class Command : uint8_t {
  enumerate, select_device, preview, open_peer, create_offer, create_answer, remote_description,
  remote_candidate, restart_ice, set_enabled, set_hold, start_share, stop_share, connect_sfu,
  disconnect_sfu, set_subscription, install_media_key, close, count,
};

enum class Event : uint8_t {
  devices, device_lost, permission_denied, local_description, local_candidate, connection,
  negotiation_needed, failed, track_added, track_removed, frame_ready, participant_joined,
  participant_left, active_speakers, encryption_status, closed,
};

enum class FailureReason : uint8_t { unavailable, media, negotiation, transport };

// Reads one payload. After the first mistake everything is zero and `ok` is false.
class Reader {
 public:
  Reader(const uint8_t* data, size_t len) : at_(data), left_(len) {}
  uint8_t u8() { return static_cast<uint8_t>(number(1)); }
  uint32_t u32() { return static_cast<uint32_t>(number(4)); }
  uint64_t u64() { return number(8); }
  bool boolean() {
    const uint8_t value = u8();
    if (value > 1) ok = false;
    return value == 1;
  }
  std::string text() {
    const uint32_t len = u32();
    if (!ok || len > left_) return ok = false, std::string();
    std::string out(reinterpret_cast<const char*>(at_), len);
    at_ += len;
    left_ -= len;
    return out;
  }
  // The number of items of a list.
  uint32_t items() {
    const uint32_t count = u32();
    if (count > kMaxItems) ok = false;
    return ok ? count : 0;
  }
  bool done() const { return ok && left_ == 0; }
  bool ok = true;

 private:
  uint64_t number(size_t size) {
    if (!ok || left_ < size) return ok = false, 0;
    uint64_t value = 0;
    for (size_t i = 0; i < size; i++) value |= static_cast<uint64_t>(at_[i]) << (8 * i);
    at_ += size;
    left_ -= size;
    return value;
  }
  const uint8_t* at_;
  size_t left_;
};

// Builds one event.
class Writer {
 public:
  explicit Writer(Event event) : bytes_{0, 0, 0, 0, kVersion, static_cast<uint8_t>(Kind::event), static_cast<uint8_t>(event), 0} {}
  Writer& u8(uint8_t value) { return number(value, 1); }
  Writer& u32(uint32_t value) { return number(value, 4); }
  Writer& u64(uint64_t value) { return number(value, 8); }
  Writer& text(const std::string& value) {
    u32(static_cast<uint32_t>(value.size()));
    bytes_.insert(bytes_.end(), value.begin(), value.end());
    return *this;
  }
  // Empty if it is larger than Zatrix takes.
  std::vector<uint8_t> finish() {
    const size_t len = bytes_.size() - kHeaderLen;
    if (len > kMaxPayload) return {};
    for (size_t i = 0; i < 4; i++) bytes_[i] = static_cast<uint8_t>(len >> (8 * i));
    return std::move(bytes_);
  }

 private:
  Writer& number(uint64_t value, size_t size) {
    for (size_t i = 0; i < size; i++) bytes_.push_back(static_cast<uint8_t>(value >> (8 * i)));
    return *this;
  }
  std::vector<uint8_t> bytes_;
};

}  // namespace zatrix
