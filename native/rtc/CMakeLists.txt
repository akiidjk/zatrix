# The adapter for call rooms, which `zig build` links with the host in src/calls/rtc_helper_main.zig.
# No default build or test needs this. The one for direct calls is src/calls/PeerAdapter.zig, which
# `zig build` compiles itself. From the root of the repository, with the LiveKit SDK for C++ in $LIVEKIT:
#   cmake -S native/rtc -B build-rtc -DCMAKE_BUILD_TYPE=Release -DCMAKE_PREFIX_PATH="$LIVEKIT"
#   cmake --build build-rtc && cmake --install build-rtc --prefix "$PWD/rtc"
#   zig build rtc-sfu -Drtc-prefix="$PWD/rtc"
# See manifest.json for what is there and what is missing.
cmake_minimum_required(VERSION 3.20)
project(zatrix_rtc LANGUAGES CXX)
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_INSTALL_LIBDIR lib)
set(CMAKE_WINDOWS_EXPORT_ALL_SYMBOLS ON)
# The libraries of an SDK lie beside the adapter.
if(APPLE)
  set(CMAKE_INSTALL_RPATH "@loader_path")
else()
  set(CMAKE_INSTALL_RPATH "$ORIGIN")
endif()

# Shared, as the media libraries bring a C++ runtime of their own, which the host must not see.
function(add_adapter name)
  add_library(${name} SHARED ${ARGN})
  if(MSVC)
    target_compile_options(${name} PRIVATE /W4)
  else()
    target_compile_options(${name} PRIVATE -Wall -Wextra)
  endif()
  install(TARGETS ${name} RUNTIME DESTINATION bin LIBRARY DESTINATION lib ARCHIVE DESTINATION lib)
endfunction()

find_package(LiveKit CONFIG REQUIRED)
add_adapter(zatrix-rtc-sfu-adapter livekit/adapter.cpp)
target_link_libraries(zatrix-rtc-sfu-adapter PRIVATE LiveKit::livekit)
install(DIRECTORY "$<TARGET_FILE_DIR:LiveKit::livekit>/" DESTINATION lib FILES_MATCHING PATTERN "*livekit*.so*" PATTERN "*livekit*.dylib" PATTERN cmake EXCLUDE)
