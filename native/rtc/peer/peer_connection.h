#pragma once
#include <functional>
#include <vector>

#include "../common/frames.h"
#include "../common/protocol.h"

namespace zatrix {

using Send = std::function<void(std::vector<uint8_t>)>;

// The session of one call. Scaffold: it has no WebRTC yet and says so for every call.
class PeerConnection {
 public:
  PeerConnection(Send send, uint8_t* frames) : send_(std::move(send)), frames_(frames) {}
  // False if the payload is damaged.
  bool handle(Command command, Reader& reader);

 private:
  Send send_;
  uint8_t* frames_;
};

}  // namespace zatrix
