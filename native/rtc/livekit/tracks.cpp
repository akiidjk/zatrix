// Pictures of subscribed tracks and the sound devices.
#pragma once
#include <livekit/livekit.h>
#include <livekit/platform_audio.h>
#include <livekit/video_stream.h>

#include <cstdint>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "../common/adapter.h"

namespace zatrix {

inline zrtc_text view(const std::string& text) { return {text.data(), text.size()}; }

// Copies the pictures of one subscribed track until it is destroyed.
class VideoReader {
 public:
  VideoReader(const std::shared_ptr<livekit::Track>& track, const zrtc_host& host, std::uint64_t session, std::uint64_t id) {
    livekit::VideoStream::Options options;
    options.capacity = 1;  // A late picture is worth nothing.
    options.format = livekit::VideoBufferType::BGRA;
    stream_ = livekit::VideoStream::fromTrack(track, options);
    if (!stream_) return;
    thread_ = std::thread([stream = stream_, &host, session, id] {
      livekit::VideoFrameEvent event;
      while (stream->read(event)) {
        // ponytail: event.rotation is ignored, so a phone held upright can lie on its side. Turn it here.
        const auto width = static_cast<std::uint32_t>(event.frame.width()), height = static_cast<std::uint32_t>(event.frame.height());
        const std::size_t size = std::size_t{width} * 4 * height;
        if (event.frame.dataSize() < size) continue;
        std::uint8_t* out = host.reserve_frame(host.ctx, id, width, height, width * 4);
        if (!out) continue;
        std::memcpy(out, event.frame.data(), size);
        host.commit_frame(host.ctx, session, id);
      }
    });
  }
  ~VideoReader() {
    if (stream_) stream_->close();
    if (thread_.joinable()) thread_.join();
  }
  VideoReader(const VideoReader&) = delete;
  VideoReader& operator=(const VideoReader&) = delete;

 private:
  std::shared_ptr<livekit::VideoStream> stream_;
  std::thread thread_;
};

// The microphone and the speakers, through the audio module of WebRTC, which also plays what is subscribed.
class Audio {
 public:
  void sendDevices(const zrtc_host& host) {
    const auto inputs = audio().recordingDevices(), outputs = audio().playoutDevices();
    std::vector<zrtc_device> devices;
    for (const auto& d : inputs) devices.push_back({ZRTC_DEVICE_MICROPHONE, view(d.id), view(d.name), &d == &inputs.front()});
    for (const auto& d : outputs) devices.push_back({ZRTC_DEVICE_SPEAKER, view(d.id), view(d.name), &d == &outputs.front()});
    host.devices(host.ctx, devices.data(), devices.size());
  }
  void select(zrtc_device_kind kind, const std::string& id) {
    if (id.empty()) return;
    if (kind == ZRTC_DEVICE_MICROPHONE) audio().setRecordingDevice(id);
    if (kind == ZRTC_DEVICE_SPEAKER) audio().setPlayoutDevice(id);
  }
  std::shared_ptr<livekit::PlatformAudioSource> microphone() { return audio().createAudioSource(); }

 private:
  // Not before something needs it, as it opens the devices.
  livekit::PlatformAudio& audio() {
    if (!audio_) audio_ = std::make_unique<livekit::PlatformAudio>();
    return *audio_;
  }
  std::unique_ptr<livekit::PlatformAudio> audio_;
};

}  // namespace zatrix
