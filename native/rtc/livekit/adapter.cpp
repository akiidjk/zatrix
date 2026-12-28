// The adapter for call rooms, over the LiveKit SDK for C++. `zig build` does not build it, see
// ../CMakeLists.txt.
//
// ponytail: neither camera nor screen are captured, as the SDK has no capture for them. Both are refused,
// so the app shows them as off. Take the capture of the adapter for direct calls once it is here.
#include <exception>

#include "room.cpp"

namespace zatrix {
namespace {

void wipe(std::string& text) {
  volatile char* bytes = text.data();
  for (std::size_t i = 0; i < text.size(); i++) bytes[i] = 0;
}

std::string copy(zrtc_text text) { return text.len == 0 ? std::string() : std::string(text.ptr, text.len); }

struct Adapter {
  explicit Adapter(const zrtc_host& to) : host(to) {}

  const zrtc_host& host;
  Audio audio;
  std::unique_ptr<Call> call;

  void deny(std::uint64_t session, zrtc_track_kind kind) { host.permission_denied(host.ctx, session, kind); }

  // Null for a call that is over.
  Call* find(std::uint64_t session) { return call && call->session() == session ? call.get() : nullptr; }
};

Adapter& of(void* ctx) { return *static_cast<Adapter*>(ctx); }

// No exception may reach the host. A device that does not open ends its track and not the call.
template <class F, class G>
void guard(F&& run, G&& failed) noexcept {
  try {
    run();
  } catch (...) {
    failed();
  }
}

void enumerate(void* ctx) {
  guard([&] { of(ctx).audio.sendDevices(of(ctx).host); }, [&] { of(ctx).deny(0, ZRTC_TRACK_MICROPHONE); });
}

void selectDevice(void* ctx, zrtc_device_kind kind, zrtc_text id) {
  guard([&] { of(ctx).audio.select(kind, copy(id)); }, [&] { of(ctx).deny(0, ZRTC_TRACK_MICROPHONE); });
}

void preview(void* ctx, bool enabled) {
  if (enabled) of(ctx).deny(0, ZRTC_TRACK_CAMERA);
}

void connectSfu(void* ctx, std::uint64_t session, zrtc_text url, zrtc_text token) {
  Adapter& self = of(ctx);
  bool connected = false;
  guard(
      [&] {
        self.call.reset();
        self.call = std::make_unique<Call>(self.host, session, self.audio);
        std::string secret = copy(token);
        guard([&] { connected = self.call->connect(copy(url), secret); }, [] {});
        wipe(secret);
      },
      [] {});
  if (connected) return;
  self.call.reset();
  self.host.failed(self.host.ctx, session, ZRTC_FAILURE_TRANSPORT);
}

void endCall(void* ctx, std::uint64_t session) {
  if (of(ctx).find(session)) of(ctx).call.reset();
}

void setEnabled(void* ctx, std::uint64_t session, zrtc_track_kind kind, bool enabled) {
  Call* call = of(ctx).find(session);
  if (!call) return;
  if (kind == ZRTC_TRACK_MICROPHONE) return guard([&] { call->setMicrophone(enabled); }, [&] { of(ctx).deny(session, kind); });
  if (enabled) of(ctx).deny(session, kind);
}

void startShare(void* ctx, std::uint64_t session, zrtc_text) {
  if (of(ctx).find(session)) of(ctx).deny(session, ZRTC_TRACK_SCREEN);
}

void setSubscription(void* ctx, std::uint64_t session, zrtc_text participant, zrtc_track_kind kind, bool subscribed) {
  Call* call = of(ctx).find(session);
  // The track then stays as it was, which the app shows.
  if (call) guard([&] { call->setSubscribed(copy(participant), kind, subscribed); }, [] {});
}

void destroy(void* ctx) {
  delete &of(ctx);
  guard([] { livekit::shutdown(); }, [] {});
}

}  // namespace
}  // namespace zatrix

extern "C" bool zrtc_adapter_create(const zrtc_host* host, zrtc_adapter* out) {
  using namespace zatrix;
  bool created = false;
  guard(
      [&] {
        // Its log has addresses and tokens.
        livekit::initialize(livekit::LogLevel::Off);
        out->ctx = new Adapter(*host);
        created = true;
      },
      [] {});
  if (!created) return false;
  out->enumerate = enumerate;
  out->select_device = selectDevice;
  out->preview = preview;
  out->set_enabled = setEnabled;
  out->start_share = startShare;
  out->connect_sfu = connectSfu;
  out->disconnect_sfu = endCall;
  out->set_subscription = setSubscription;
  out->close = endCall;
  out->destroy = destroy;
  return true;
}
