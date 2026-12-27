# The media helper of Zatrix. No default build or test compiles it. From the root of the repository:
#   cmake -S native/rtc -B build-rtc -DCMAKE_BUILD_TYPE=Release
#   cmake --build build-rtc && cmake --install build-rtc --prefix "$PWD/rtc"
#   zig build -Dcalls=native -Drtc-prefix="$PWD/rtc"
# This is a scaffold without WebRTC, so every call with it ends with "unavailable". See manifest.json.
cmake_minimum_required(VERSION 3.20)
project(zatrix_rtc LANGUAGES CXX)
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

if(APPLE)
  enable_language(OBJCXX)
  set(platform platform/macos.mm)
elseif(WIN32)
  set(platform platform/windows.cpp)
else()
  set(platform platform/linux.cpp)
endif()

add_executable(zatrix-rtc-peer peer/main.cpp peer/peer_connection.cpp ${platform})
if(MSVC)
  target_compile_options(zatrix-rtc-peer PRIVATE /W4)
else()
  target_compile_options(zatrix-rtc-peer PRIVATE -Wall -Wextra)
endif()
install(TARGETS zatrix-rtc-peer RUNTIME DESTINATION bin)
