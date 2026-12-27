// macOS: scaffold. Missing: AVCaptureDevice and Core Audio for the devices, ScreenCaptureKit for the
// screen, and shared memory, which src/calls/NativeEngine.zig does not have for this system either.
#include "../common/devices.h"

namespace zatrix {

std::vector<Device> list_devices() { return {}; }

uint8_t* map_frames(const char*, size_t) { return nullptr; }

}  // namespace zatrix
