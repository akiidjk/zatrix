// What leaves the helper: messages for the app, pictures in the shared memory and the sound devices.
// The layouts are those of src/calls/Protocol.zig (version 1) and src/calls/FrameMailbox.zig.
#pragma once
#include <livekit/livekit.h>
#include <livekit/platform_audio.h>
#include <livekit/video_stream.h>
#include <unistd.h>

#include <cerrno>
#include <cstdint>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace zatrix {

constexpr std::uint8_t kVersion = 1;
constexpr std::size_t kHeader = 8;
constexpr std::size_t kMaxPayload = 256 * 1024;

enum class DeviceKind : std::uint8_t { microphone, speaker, camera };
enum class TrackKind : std::uint8_t { microphone, camera, screen };
enum class ConnectionState : std::uint8_t { connecting, connected, disconnected, failed };
enum class FailureReason : std::uint8_t { unavailable, media, negotiation, transport };

// The place in MediaEngine.Event.
enum class EventTag : std::uint8_t {
  devices = 0,
  permission_denied = 2,
  connection = 5,
  failed = 7,
  track_added = 8,
  track_removed = 9,
  frame_ready = 10,
  participant_joined = 11,
  participant_left = 12,
  active_speakers = 13,
};

class Message {
 public:
  explicit Message(EventTag tag) : bytes_{0, 0, 0, 0, kVersion, 2, static_cast<std::uint8_t>(tag), 0} {}
  static Message hello() {
    Message message(EventTag::devices);
    message.bytes_[5] = 3;
    return message;
  }
  Message& u8(std::uint8_t v) { bytes_.push_back(v); return *this; }
  template <class E> Message& tag(E v) { return u8(static_cast<std::uint8_t>(v)); }
  Message& u32(std::uint32_t v) { for (int i = 0; i < 4; i++) u8(static_cast<std::uint8_t>(v >> (8 * i))); return *this; }
  Message& u64(std::uint64_t v) { for (int i = 0; i < 8; i++) u8(static_cast<std::uint8_t>(v >> (8 * i))); return *this; }
  Message& text(const std::string& v) {
    u32(static_cast<std::uint32_t>(v.size()));
    bytes_.insert(bytes_.end(), v.begin(), v.end());
    return *this;
  }
  // From any thread. A message that is too large is dropped, as the app would end the helper for it.
  void send() {
    static std::mutex mutex;
    if (bytes_.size() - kHeader > kMaxPayload) return;
    const auto len = static_cast<std::uint32_t>(bytes_.size() - kHeader);
    for (int i = 0; i < 4; i++) bytes_[i] = static_cast<std::uint8_t>(len >> (8 * i));
    std::lock_guard<std::mutex> lock(mutex);
    for (std::size_t done = 0; done < bytes_.size();) {
      const ssize_t n = ::write(STDOUT_FILENO, bytes_.data() + done, bytes_.size() - done);
      if (n < 0 && errno == EINTR) continue;
      if (n <= 0) ::_exit(0);  // The app is gone, and nobody may listen on.
      done += static_cast<std::size_t>(n);
    }
  }

 private:
  std::vector<std::uint8_t> bytes_;
};

// Mailboxes: three slots of 64 bytes, then the pixels of each.
constexpr std::size_t kTrackSlots = 8;
constexpr std::size_t kCapacity = 1920 * 1080 * 4;
constexpr std::uint8_t kNoMailbox = 0xff;

struct Slot {
  std::uint32_t state, width, height, stride;
  std::uint64_t generation;
  std::uint8_t reserved[40];
};
static_assert(sizeof(Slot) == 64);

constexpr std::size_t align(std::size_t v, std::size_t to) { return (v + to - 1) / to * to; }
constexpr std::size_t kMailboxBytes = align(3 * (sizeof(Slot) + align(kCapacity, 64)), 64 * 1024);

class Mailbox {
 public:
  explicit Mailbox(std::uint8_t* memory) : memory_(memory) {}

  // True if the app has to be told: it took the picture before this one.
  bool write(const livekit::VideoFrame& frame, std::uint64_t& generation) {
    const auto w = static_cast<std::uint32_t>(frame.width()), h = static_cast<std::uint32_t>(frame.height());
    const std::size_t size = std::size_t{w} * 4 * h;
    if (w == 0 || h == 0 || w > 4096 || h > 4096 || size > kCapacity || frame.dataSize() < size) return false;
    auto* slots = reinterpret_cast<Slot*>(memory_);
    bool waits = false;
    int oldest = -1;
    for (int i = 0; i < 3; i++) {
      if (__atomic_load_n(&slots[i].state, __ATOMIC_ACQUIRE) != kReady) continue;
      waits = true;
      if (oldest < 0 || slots[i].generation < slots[oldest].generation) oldest = i;
    }
    int index = -1;
    for (int i = 0; i < 3 && index < 0; i++) if (claim(slots[i], kFree)) index = i;
    if (index < 0 && oldest >= 0 && claim(slots[oldest], kReady)) index = oldest;
    if (index < 0) return false;
    Slot& slot = slots[index];
    slot.width = w;
    slot.height = h;
    slot.stride = w * 4;
    std::memcpy(memory_ + 3 * sizeof(Slot) + index * align(kCapacity, 64), frame.data(), size);
    slot.generation = generation = ++written_;
    __atomic_store_n(&slot.state, kReady, __ATOMIC_RELEASE);
    return !waits;
  }

 private:
  static constexpr std::uint32_t kFree = 0, kWriting = 1, kReady = 2;
  static bool claim(Slot& slot, std::uint32_t from) {
    return __atomic_compare_exchange_n(&slot.state, &from, kWriting, false, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED);
  }
  std::uint8_t* memory_;
  std::uint64_t written_ = 0;
};

// Copies the pictures of one subscribed track until it is destroyed.
class VideoReader {
 public:
  VideoReader(const std::shared_ptr<livekit::Track>& track, Mailbox& mailbox, std::uint64_t session, std::uint64_t id) {
    livekit::VideoStream::Options options;
    options.capacity = 1;  // A late picture is worth nothing.
    options.format = livekit::VideoBufferType::BGRA;
    stream_ = livekit::VideoStream::fromTrack(track, options);
    if (!stream_) return;
    thread_ = std::thread([stream = stream_, &mailbox, session, id] {
      livekit::VideoFrameEvent event;
      std::uint64_t generation = 0;
      while (stream->read(event)) {
        // ponytail: event.rotation is ignored, so a phone held upright can lie on its side. Turn it here.
        if (mailbox.write(event.frame, generation)) Message(EventTag::frame_ready).u64(session).u64(id).u64(generation).send();
      }
    });
  }
  ~VideoReader() {
    if (stream_) stream_->close();
    if (thread_.joinable()) thread_.join();
  }
  VideoReader(const VideoReader&) = delete;
  VideoReader& operator=(const VideoReader&) = delete;

 private:
  std::shared_ptr<livekit::VideoStream> stream_;
  std::thread thread_;
};

// The microphone and the speakers, through the audio module of WebRTC, which also plays what is subscribed.
class Audio {
 public:
  void sendDevices() {
    const auto inputs = audio().recordingDevices(), outputs = audio().playoutDevices();
    Message message(EventTag::devices);
    message.u32(static_cast<std::uint32_t>(inputs.size() + outputs.size()));
    for (const auto& d : inputs) message.tag(DeviceKind::microphone).text(d.id).text(d.name).u8(&d == &inputs.front());
    for (const auto& d : outputs) message.tag(DeviceKind::speaker).text(d.id).text(d.name).u8(&d == &outputs.front());
    message.send();
  }
  void select(DeviceKind kind, const std::string& id) {
    if (id.empty()) return;
    if (kind == DeviceKind::microphone) audio().setRecordingDevice(id);
    if (kind == DeviceKind::speaker) audio().setPlayoutDevice(id);
  }
  std::shared_ptr<livekit::PlatformAudioSource> microphone() { return audio().createAudioSource(); }

 private:
  // Not before something needs it, as it opens the devices.
  livekit::PlatformAudio& audio() {
    if (!audio_) audio_ = std::make_unique<livekit::PlatformAudio>();
    return *audio_;
  }
  std::unique_ptr<livekit::PlatformAudio> audio_;
};

}  // namespace zatrix
