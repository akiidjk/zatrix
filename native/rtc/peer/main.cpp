// zatrix-rtc-peer <protocol version> <shared memory>: takes commands on standard input and answers with
// events on standard output. It ends with the first damaged message, or once Zatrix is gone.
#include <cstdio>
#include <cstdlib>
#include <mutex>

#ifdef _WIN32
#include <fcntl.h>
#include <io.h>
#endif

#include "../common/devices.h"
#include "peer_connection.h"

namespace {

using namespace zatrix;

std::mutex out_mutex;

void send(const std::vector<uint8_t>& bytes) {
  const std::lock_guard<std::mutex> lock(out_mutex);
  if (bytes.empty()) return;
  if (std::fwrite(bytes.data(), 1, bytes.size(), stdout) != bytes.size() || std::fflush(stdout) != 0) std::_Exit(1);
}

void send_devices() {
  const std::vector<Device> devices = list_devices();
  const size_t count = devices.size() < kMaxItems ? devices.size() : kMaxItems;
  Writer writer(Event::devices);
  writer.u32(static_cast<uint32_t>(count));
  for (size_t i = 0; i < count; i++) {
    writer.u8(static_cast<uint8_t>(devices[i].kind)).text(devices[i].id).text(devices[i].name).u8(devices[i].is_default);
  }
  send(writer.finish());
}

}  // namespace

int main(int argc, char** argv) {
#ifdef _WIN32
  _setmode(_fileno(stdin), _O_BINARY);
  _setmode(_fileno(stdout), _O_BINARY);
#endif
  if (argc != 3 || std::atoi(argv[1]) != kVersion) return 2;
  uint8_t* frames = map_frames(argv[2], kTracks * kMailboxBytes);
  if (!frames) return 3;
  // Nothing may wait in a buffer that is not wiped.
  std::setvbuf(stdin, nullptr, _IONBF, 0);
  send({0, 0, 0, 0, kVersion, static_cast<uint8_t>(Kind::hello), 0, 0});

  PeerConnection peer(send, frames);
  std::vector<uint8_t> payload;
  uint8_t header[kHeaderLen];
  while (std::fread(header, 1, kHeaderLen, stdin) == kHeaderLen) {
    const uint32_t len = Reader(header, 4).u32();
    if (len > kMaxPayload || header[4] != kVersion || header[5] != static_cast<uint8_t>(Kind::command) ||
        header[6] >= static_cast<uint8_t>(Command::count) || header[7] != 0) return 4;
    payload.resize(len);
    if (len > 0 && std::fread(payload.data(), 1, len, stdin) != len) return 0;
    Reader reader(payload.data(), len);
    const Command command = static_cast<Command>(header[6]);
    if (command == Command::enumerate) {
      send_devices();
    } else if (!peer.handle(command, reader)) return 4;
  }
  return 0;
}
