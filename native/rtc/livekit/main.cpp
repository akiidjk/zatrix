// zatrix-rtc-sfu: the media of a call room, over the LiveKit SDK for C++. `zig build` does not build it.
//
//   c++ -std=c++17 -O2 main.cpp -I$LIVEKIT/include -L$LIVEKIT/lib -llivekit -o zatrix-rtc-sfu
//
// Zatrix starts it as `zatrix-rtc-sfu <protocol version> <handle of the shared memory>` and talks over its
// standard input and output, as src/calls/Protocol.zig describes. The token of the SFU comes only that way:
// arguments and the environment of a process are visible to others. Nothing here logs it.
//
// ponytail: Linux only, and neither camera nor screen are captured, as the SDK has no capture for them. Both
// are refused, so the app shows them as off. Take the capture of the helper for direct calls once it is here.
#include <sys/mman.h>

#include <algorithm>
#include <cstdlib>
#include <exception>

#include "room.cpp"

namespace zatrix {
namespace {

// The place in MediaEngine.Command.
enum class CommandTag : std::uint8_t {
  enumerate = 0,
  select_device = 1,
  preview = 2,
  set_enabled = 9,
  start_share = 11,
  stop_share = 12,
  connect_sfu = 13,
  disconnect_sfu = 14,
  set_subscription = 15,
  close = 17,
};

void wipe(void* data, std::size_t size) {
  volatile auto* bytes = static_cast<volatile std::uint8_t*>(data);
  while (size > 0) bytes[--size] = 0;
}

bool readExactly(std::uint8_t* out, std::size_t size) {
  while (size > 0) {
    const ssize_t n = ::read(STDIN_FILENO, out, size);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) return false;
    out += n;
    size -= static_cast<std::size_t>(n);
  }
  return true;
}

struct Malformed : std::exception {};

class Payload {
 public:
  Payload(const std::uint8_t* data, std::size_t size) : data_(data), size_(size) {}
  std::uint8_t u8() { return *take(1); }
  bool flag() {
    const auto v = u8();
    if (v > 1) throw Malformed();
    return v == 1;
  }
  template <class E> E tag(E last) {
    const auto v = u8();
    if (v > static_cast<std::uint8_t>(last)) throw Malformed();
    return static_cast<E>(v);
  }
  std::uint32_t u32() { return static_cast<std::uint32_t>(number(4)); }
  std::uint64_t u64() { return number(8); }
  std::string text() {
    const std::size_t size = u32();
    const auto* bytes = take(size);
    return std::string(reinterpret_cast<const char*>(bytes), size);
  }
  void end() const { if (size_ != 0) throw Malformed(); }

 private:
  std::uint64_t number(int bytes) {
    const auto* from = take(static_cast<std::size_t>(bytes));
    std::uint64_t v = 0;
    for (int i = 0; i < bytes; i++) v |= std::uint64_t{from[i]} << (8 * i);
    return v;
  }
  const std::uint8_t* take(std::size_t count) {
    if (count > size_) throw Malformed();
    const auto* from = data_;
    data_ += count;
    size_ -= count;
    return from;
  }
  const std::uint8_t* data_;
  std::size_t size_;
};

class Helper {
 public:
  explicit Helper(std::uint8_t* memory) {
    for (std::size_t i = 0; i < kTrackSlots; i++) mailboxes_.emplace_back(memory + i * kMailboxBytes);
  }

  void run(CommandTag tag, Payload in) {
    switch (tag) {
      case CommandTag::enumerate: {
        in.end();
        return guard(0, TrackKind::microphone, [&] { audio_.sendDevices(); });
      }
      case CommandTag::select_device: {
        const auto kind = in.tag(DeviceKind::camera);
        const auto id = in.text();
        in.end();
        return guard(0, TrackKind::microphone, [&] { audio_.select(kind, id); });
      }
      case CommandTag::preview: {
        const bool enabled = in.flag();
        in.end();
        if (enabled) deny(0, TrackKind::camera);
        return;
      }
      case CommandTag::connect_sfu: {
        const auto session = in.u64();
        const auto url = in.text();
        auto token = in.text();
        in.end();
        call_.reset();
        call_ = std::make_unique<Call>(session, audio_, mailboxes_);
        bool connected = false;
        try {
          connected = call_->connect(url, token);
        } catch (const std::exception&) {
        }
        wipe(token.data(), token.size());
        if (connected) return;
        call_.reset();
        Message(EventTag::failed).u64(session).tag(FailureReason::transport).send();
        return;
      }
      default: break;
    }
    const auto session = in.u64();
    // Of a call that is over.
    if (!call_ || call_->session() != session) return;
    switch (tag) {
      case CommandTag::set_enabled: {
        const auto kind = in.tag(TrackKind::screen);
        const bool enabled = in.flag();
        in.end();
        if (kind != TrackKind::microphone) {
          if (enabled) deny(session, kind);
          return;
        }
        return guard(session, kind, [&] { call_->setMicrophone(enabled); });
      }
      case CommandTag::start_share: return deny(session, TrackKind::screen);
      case CommandTag::set_subscription: {
        const auto participant = in.text();
        const auto kind = in.tag(TrackKind::screen);
        const bool subscribed = in.flag();
        in.end();
        return call_->setSubscribed(participant, kind, subscribed);
      }
      case CommandTag::disconnect_sfu:
      case CommandTag::close: call_.reset(); return;
      default: return;
    }
  }

 private:
  static void deny(std::uint64_t session, TrackKind kind) { Message(EventTag::permission_denied).u64(session).tag(kind).send(); }

  // A device that does not open ends its track and not the call.
  template <class F> static void guard(std::uint64_t session, TrackKind kind, F&& run) {
    try {
      run();
    } catch (const std::exception&) {
      deny(session, kind);
    }
  }

  Audio audio_;
  std::vector<Mailbox> mailboxes_;
  std::unique_ptr<Call> call_;
};

int serve(int handle) {
  const std::size_t size = kMailboxBytes * kTrackSlots;
  void* memory = ::mmap(nullptr, size, PROT_READ | PROT_WRITE, MAP_SHARED, handle, 0);
  ::close(handle);
  if (memory == MAP_FAILED) return 1;
  Helper helper(static_cast<std::uint8_t*>(memory));
  Message::hello().send();
  std::uint8_t header[kHeader];
  while (readExactly(header, sizeof header)) {
    const std::uint32_t len = std::uint32_t{header[0]} | std::uint32_t{header[1]} << 8 | std::uint32_t{header[2]} << 16 | std::uint32_t{header[3]} << 24;
    if (len > kMaxPayload || header[4] != kVersion || header[5] != 1 || header[7] != 0) return 1;
    std::vector<std::uint8_t> payload(len);
    if (!readExactly(payload.data(), len)) return 0;
    try {
      helper.run(static_cast<CommandTag>(header[6]), Payload(payload.data(), payload.size()));
    } catch (const Malformed&) {
      return 1;
    }
    wipe(payload.data(), payload.size());
  }
  return 0;
}

}  // namespace
}  // namespace zatrix

int main(int argc, char** argv) {
  if (argc != 3 || std::atoi(argv[1]) != zatrix::kVersion) return 2;
  // Its log has addresses and tokens.
  livekit::initialize(livekit::LogLevel::Off);
  int code = 1;
  try {
    code = zatrix::serve(std::atoi(argv[2]));
  } catch (const std::exception&) {
  }
  livekit::shutdown();
  return code;
}
