// What each system in ../platform has to offer.
#pragma once
#include <cstdint>
#include <string>
#include <vector>

namespace zatrix {

enum class DeviceKind : uint8_t { microphone, speaker, camera };

struct Device {
  DeviceKind kind;
  std::string id;
  std::string name;
  bool is_default;
};

// Must open nothing, so that listing asks for no permission and turns on no light.
std::vector<Device> list_devices();

// Maps the memory of the mailboxes that `argument` names. Null if this system cannot.
uint8_t* map_frames(const char* argument, size_t len);

}  // namespace zatrix
