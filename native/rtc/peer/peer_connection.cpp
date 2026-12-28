// The adapter for direct calls. Scaffold: it has no WebRTC yet and says so for every call. To fill in with
// libwebrtc: a factory with software audio processing, one webrtc::PeerConnectionInterface per session with
// `relay_only` as IceTransportsType::kRelay, the capture of each system, and a sink per video track that
// puts its pictures into `reserve_frame`.
#include "../common/adapter.h"

namespace {

const zrtc_host& hostOf(void* ctx) { return *static_cast<const zrtc_host*>(ctx); }

void enumerate(void* ctx) { hostOf(ctx).devices(hostOf(ctx).ctx, nullptr, 0); }

void preview(void* ctx, bool enabled) {
  if (enabled) hostOf(ctx).failed(hostOf(ctx).ctx, 0, ZRTC_FAILURE_UNAVAILABLE);
}

void openPeer(void* ctx, uint64_t session, const zrtc_peer_options*) {
  hostOf(ctx).failed(hostOf(ctx).ctx, session, ZRTC_FAILURE_UNAVAILABLE);
}

}  // namespace

extern "C" bool zrtc_adapter_create(const zrtc_host* host, zrtc_adapter* out) {
  out->ctx = const_cast<zrtc_host*>(host);
  out->enumerate = enumerate;
  out->preview = preview;
  out->open_peer = openPeer;
  return true;
}
