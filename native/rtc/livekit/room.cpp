// One call on an SFU. It receives nothing that the app did not ask for, since only the app knows which
// participants are in the call of the Matrix room.
#pragma once
#include <livekit/local_audio_track.h>
#include <livekit/local_participant.h>
#include <livekit/remote_participant.h>
#include <livekit/remote_track_publication.h>
#include <livekit/room.h>
#include <livekit/room_delegate.h>

#include <algorithm>
#include <map>

#include "tracks.cpp"

namespace zatrix {

constexpr std::uint8_t kNoMailbox = 0xff;

class Call : public livekit::RoomDelegate {
 public:
  Call(const zrtc_host& host, std::uint64_t session, Audio& audio) : host_(host), session_(session), audio_(audio) {}

  ~Call() override {
    room_.setDelegate(nullptr);
    setMicrophone(false);
    room_.disconnect();
    std::lock_guard<std::mutex> lock(mutex_);
    tracks_.clear();
  }

  // Blocks until the SFU answers. The token is only used here.
  bool connect(const std::string& url, const std::string& token) {
    room_.setDelegate(this);
    livekit::RoomOptions options;
    options.auto_subscribe = false;
    options.dynacast = true;
    options.join_retries = 1;
    options.connect_timeout = std::chrono::seconds(10);
    if (!room_.connect(url, token, options)) return false;
    send(ZRTC_CONNECTION_CONNECTED);
    return true;
  }

  std::uint64_t session() const { return session_; }

  void setMicrophone(bool enabled) {
    const auto me = room_.localParticipant().lock();
    if (!me || enabled == (microphone_ != nullptr)) return;
    if (!enabled) {
      // Taking it back closes the device, which muting would not.
      if (const auto publication = microphone_->publication()) me->unpublishTrack(publication->sid());
      microphone_.reset();
      return;
    }
    auto track = livekit::LocalAudioTrack::createLocalAudioTrack("microphone", audio_.microphone());
    livekit::TrackPublishOptions options;
    options.source = livekit::TrackSource::SOURCE_MICROPHONE;
    options.dtx = true;
    me->publishTrack(track, options);
    microphone_ = track;
  }

  void setSubscribed(const std::string& participant, zrtc_track_kind kind, bool subscribed) {
    std::shared_ptr<livekit::RemoteTrackPublication> publication;
    std::unique_ptr<VideoReader> old;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      for (auto& [sid, track] : tracks_) {
        if (track.participant != participant || track.kind != kind) continue;
        publication = track.publication;
        track.wanted = subscribed;
        if (!subscribed) old = std::move(track.reader);
      }
    }
    if (publication) publication->setSubscribed(subscribed);
  }

  // The SDK calls all of these on threads of its own, which must not wait for the SFU.

  void onParticipantConnected(livekit::Room&, const livekit::ParticipantConnectedEvent& event) override {
    if (event.participant) host_.participant_joined(host_.ctx, session_, view(event.participant->identity()));
  }

  void onParticipantDisconnected(livekit::Room&, const livekit::ParticipantDisconnectedEvent& event) override {
    if (event.participant) host_.participant_left(host_.ctx, session_, view(event.participant->identity()));
  }

  void onTrackPublished(livekit::Room&, const livekit::TrackPublishedEvent& event) override {
    if (!event.participant || !event.publication) return;
    Track track;
    switch (event.publication->source()) {
      case livekit::TrackSource::SOURCE_MICROPHONE: track.kind = ZRTC_TRACK_MICROPHONE; break;
      case livekit::TrackSource::SOURCE_CAMERA: track.kind = ZRTC_TRACK_CAMERA; break;
      case livekit::TrackSource::SOURCE_SCREENSHARE: track.kind = ZRTC_TRACK_SCREEN; break;
      default: return;
    }
    track.participant = event.participant->identity();
    track.publication = event.publication;
    std::uint64_t id;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      track.mailbox = track.kind == ZRTC_TRACK_MICROPHONE ? kNoMailbox : freeMailbox();
      // The app finds the mailbox in the low byte.
      id = track.id = ++last_track_ << 8 | track.mailbox;
      const std::string sid = event.publication->sid();
      tracks_[sid] = std::move(track);
    }
    host_.track_added(host_.ctx, session_, id, kindOf(event.publication->source()), view(event.participant->identity()), false, view(""));
  }

  void onTrackUnpublished(livekit::Room&, const livekit::TrackUnpublishedEvent& event) override {
    if (event.publication) remove(event.publication->sid());
  }

  void onTrackSubscribed(livekit::Room&, const livekit::TrackSubscribedEvent& event) override {
    if (!event.track || !event.publication || event.track->kind() != livekit::TrackKind::KIND_VIDEO) return;
    std::lock_guard<std::mutex> lock(mutex_);
    const auto found = tracks_.find(event.publication->sid());
    if (found == tracks_.end() || !found->second.wanted || found->second.mailbox == kNoMailbox) return;
    found->second.reader = std::make_unique<VideoReader>(event.track, host_, session_, found->second.id);
  }

  void onTrackUnsubscribed(livekit::Room&, const livekit::TrackUnsubscribedEvent& event) override {
    if (!event.publication) return;
    std::unique_ptr<VideoReader> old;
    std::lock_guard<std::mutex> lock(mutex_);
    const auto found = tracks_.find(event.publication->sid());
    if (found != tracks_.end()) old = std::move(found->second.reader);
  }

  void onActiveSpeakersChanged(livekit::Room&, const livekit::ActiveSpeakersChangedEvent& event) override {
    const std::size_t count = std::min<std::size_t>(event.speakers.size(), 10);
    std::vector<zrtc_speaker> speakers;
    // The SDK gives an order and no level.
    for (std::size_t i = 0; i < count; i++) speakers.push_back({view(event.speakers[i]->identity()), static_cast<std::uint8_t>(100 - 9 * i)});
    host_.active_speakers(host_.ctx, session_, speakers.data(), speakers.size());
  }

  void onReconnecting(livekit::Room&, const livekit::ReconnectingEvent&) override { send(ZRTC_CONNECTION_CONNECTING); }
  void onReconnected(livekit::Room&, const livekit::ReconnectedEvent&) override { send(ZRTC_CONNECTION_CONNECTED); }
  void onDisconnected(livekit::Room&, const livekit::DisconnectedEvent&) override { send(ZRTC_CONNECTION_DISCONNECTED); }

 private:
  struct Track {
    std::uint64_t id = 0;
    zrtc_track_kind kind = ZRTC_TRACK_MICROPHONE;
    std::uint8_t mailbox = kNoMailbox;
    bool wanted = false;
    std::string participant;
    std::shared_ptr<livekit::RemoteTrackPublication> publication;
    std::unique_ptr<VideoReader> reader;
  };

  static zrtc_track_kind kindOf(livekit::TrackSource source) {
    if (source == livekit::TrackSource::SOURCE_CAMERA) return ZRTC_TRACK_CAMERA;
    return source == livekit::TrackSource::SOURCE_SCREENSHARE ? ZRTC_TRACK_SCREEN : ZRTC_TRACK_MICROPHONE;
  }

  // ponytail: a track keeps its mailbox while it is published, so the ninth video has none and shows an
  // avatar. Give them out with the subscriptions once the app can learn of a new track ID.
  std::uint8_t freeMailbox() const {
    for (std::uint8_t slot = 0; slot < ZRTC_TRACK_SLOTS; slot++) {
      bool used = false;
      for (const auto& [sid, track] : tracks_) used = used || track.mailbox == slot;
      if (!used) return slot;
    }
    return kNoMailbox;
  }

  void remove(const std::string& sid) {
    Track old;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      const auto found = tracks_.find(sid);
      if (found == tracks_.end()) return;
      old = std::move(found->second);
      // Nobody else may get the mailbox while its reader still runs.
      old.reader.reset();
      tracks_.erase(found);
    }
    host_.track_removed(host_.ctx, session_, old.id);
  }

  void send(zrtc_connection_state state) { host_.connection(host_.ctx, session_, state); }

  const zrtc_host& host_;
  const std::uint64_t session_;
  Audio& audio_;
  std::mutex mutex_;
  std::map<std::string, Track> tracks_;
  std::uint64_t last_track_ = 0;
  std::shared_ptr<livekit::LocalAudioTrack> microphone_;
  livekit::Room room_;
};

}  // namespace zatrix
