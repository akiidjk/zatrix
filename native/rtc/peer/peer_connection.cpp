// Scaffold. To fill in with libwebrtc: a factory with software audio processing, one
// webrtc::PeerConnectionInterface per session with `relay_only` as IceTransportsType::kRelay, capture
// from ../platform, and a sink per video track that writes into its Mailbox and sends `frame_ready`.
//
// Descriptions, candidates and credentials pass through here. Never write them to a log.
#include "peer_connection.h"

namespace zatrix {

bool PeerConnection::handle(Command command, Reader& reader) {
  switch (command) {
    case Command::open_peer: {
      const uint64_t session = reader.u64();
      for (uint32_t servers = reader.items(); servers > 0 && reader.ok; servers--) {
        for (uint32_t uris = reader.items(); uris > 0 && reader.ok; uris--) reader.text();
        reader.text();  // username
        reader.text();  // credential
      }
      reader.boolean();  // relay_only
      reader.boolean();  // microphone
      reader.boolean();  // camera
      reader.boolean();  // video
      if (!reader.done()) return false;
      send_(Writer(Event::failed).u64(session).u8(static_cast<uint8_t>(FailureReason::unavailable)).finish());
      return true;
    }
    case Command::preview: {
      const bool enabled = reader.boolean();
      if (!reader.done()) return false;
      if (enabled) send_(Writer(Event::failed).u64(0).u8(static_cast<uint8_t>(FailureReason::unavailable)).finish());
      return true;
    }
    default:
      // The session failed already, so nothing follows from the rest.
      return true;
  }
}

}  // namespace zatrix
