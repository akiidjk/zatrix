// Linux: the shared memory is an inherited memfd. Scaffold: PipeWire for sound and cameras and the
// ScreenCast portal for the screen are still missing, so no device is listed.
#include <cstdlib>
#include <sys/mman.h>

#include "../common/devices.h"

namespace zatrix {

std::vector<Device> list_devices() { return {}; }

uint8_t* map_frames(const char* argument, size_t len) {
  void* memory = mmap(nullptr, len, PROT_READ | PROT_WRITE, MAP_SHARED, std::atoi(argument), 0);
  return memory == MAP_FAILED ? nullptr : static_cast<uint8_t*>(memory);
}

}  // namespace zatrix
