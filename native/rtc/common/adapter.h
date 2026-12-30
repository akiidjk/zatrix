/* What src/calls/RtcHelperHost.zig and the media library of a helper know of each other. The host owns
 * the pipes, the shared memory and the checks of each message. The adapter owns the devices and sockets.
 *
 * The host calls the adapter from one thread, one call after the other. The adapter may call the host
 * from any thread, also within a call of the host, from zrtc_adapter_create until `destroy` returns.
 * All pointers are only borrowed for the call. No exception may cross this border.
 *
 * Descriptions, candidates, tokens and keys pass through here. Never write them to a log.
 *
 * The values of the enums are those of src/calls/MediaEngine.zig, which the host checks when it compiles. */
#ifndef ZATRIX_RTC_ADAPTER_H
#define ZATRIX_RTC_ADAPTER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* The low byte of a track ID is the number of the mailbox for its pictures. One from here on has none. */
#define ZRTC_TRACK_SLOTS 20

typedef enum { ZRTC_DEVICE_MICROPHONE, ZRTC_DEVICE_SPEAKER, ZRTC_DEVICE_CAMERA } zrtc_device_kind;
typedef enum { ZRTC_TRACK_MICROPHONE, ZRTC_TRACK_CAMERA, ZRTC_TRACK_SCREEN } zrtc_track_kind;
typedef enum { ZRTC_DESCRIPTION_OFFER, ZRTC_DESCRIPTION_ANSWER, ZRTC_DESCRIPTION_ROLLBACK } zrtc_description_kind;
typedef enum { ZRTC_CONNECTION_CONNECTING, ZRTC_CONNECTION_CONNECTED, ZRTC_CONNECTION_DISCONNECTED, ZRTC_CONNECTION_FAILED } zrtc_connection_state;
typedef enum { ZRTC_FAILURE_UNAVAILABLE, ZRTC_FAILURE_MEDIA, ZRTC_FAILURE_NEGOTIATION, ZRTC_FAILURE_TRANSPORT } zrtc_failure_reason;
typedef enum { ZRTC_ENCRYPTION_OK, ZRTC_ENCRYPTION_MISSING_KEY, ZRTC_ENCRYPTION_FAILED } zrtc_encryption_state;

/* UTF-8 without a zero at the end. */
typedef struct { const char *ptr; size_t len; } zrtc_text;

typedef struct { zrtc_device_kind kind; zrtc_text id; zrtc_text name; bool is_default; } zrtc_device;
/* `level` goes from 0 to 100. */
typedef struct { zrtc_text participant; uint8_t level; } zrtc_speaker;
typedef struct { const zrtc_text *uris; size_t uri_count; zrtc_text username; zrtc_text credential; } zrtc_ice_server;

typedef struct {
  zrtc_text candidate;
  zrtc_text sdp_mid;        /* The pointer is null if there is none. */
  int64_t sdp_m_line_index; /* Negative if there is none. */
} zrtc_candidate;

typedef struct {
  const zrtc_ice_server *ice_servers;
  size_t ice_server_count;
  bool relay_only;
  bool microphone;
  bool camera;
  bool video;
} zrtc_peer_options;

/* The events of MediaEngine.zig. An event that is not valid is dropped. Each function gets `ctx` first. */
typedef struct {
  void *ctx;
  void (*devices)(void *ctx, const zrtc_device *devices, size_t count);
  void (*device_lost)(void *ctx, zrtc_device_kind kind, zrtc_text id);
  void (*permission_denied)(void *ctx, uint64_t session, zrtc_track_kind kind);
  void (*local_description)(void *ctx, uint64_t session, zrtc_description_kind kind, zrtc_text sdp);
  void (*local_candidate)(void *ctx, uint64_t session, const zrtc_candidate *candidate);
  void (*connection)(void *ctx, uint64_t session, zrtc_connection_state state);
  void (*negotiation_needed)(void *ctx, uint64_t session);
  void (*failed)(void *ctx, uint64_t session, zrtc_failure_reason reason);
  void (*track_added)(void *ctx, uint64_t session, uint64_t track, zrtc_track_kind kind, zrtc_text participant, bool is_local, zrtc_text stream);
  void (*track_removed)(void *ctx, uint64_t session, uint64_t track);
  void (*participant_joined)(void *ctx, uint64_t session, zrtc_text participant);
  void (*participant_left)(void *ctx, uint64_t session, zrtc_text participant);
  void (*active_speakers)(void *ctx, uint64_t session, const zrtc_speaker *speakers, size_t count);
  void (*encryption_status)(void *ctx, uint64_t session, zrtc_text participant, zrtc_encryption_state state);
  void (*closed)(void *ctx, uint64_t session);

  /* Room for `stride * height` bytes of BGRA, or null to drop the picture: it does not fit, or Zatrix is
   * behind. Write all of it and then commit, which tells Zatrix. Only one thread at a time may do this
   * for the tracks of one mailbox. */
  uint8_t *(*reserve_frame)(void *ctx, uint64_t track, uint32_t width, uint32_t height, uint32_t stride);
  void (*commit_frame)(void *ctx, uint64_t session, uint64_t track);
} zrtc_host;

/* The commands of MediaEngine.zig. The host ignores a command whose function is null, except that
 * `open_peer` and `connect_sfu` then fail as unavailable. */
typedef struct {
  void *ctx;
  /* Must open nothing, so that listing asks for no permission and turns on no light. */
  void (*enumerate)(void *ctx);
  void (*select_device)(void *ctx, zrtc_device_kind kind, zrtc_text id);
  void (*preview)(void *ctx, bool enabled);
  void (*open_peer)(void *ctx, uint64_t session, const zrtc_peer_options *options);
  void (*create_offer)(void *ctx, uint64_t session);
  void (*create_answer)(void *ctx, uint64_t session);
  void (*remote_description)(void *ctx, uint64_t session, zrtc_description_kind kind, zrtc_text sdp);
  void (*remote_candidate)(void *ctx, uint64_t session, const zrtc_candidate *candidate);
  void (*restart_ice)(void *ctx, uint64_t session, const zrtc_ice_server *servers, size_t count);
  void (*set_enabled)(void *ctx, uint64_t session, zrtc_track_kind kind, bool enabled);
  void (*set_hold)(void *ctx, uint64_t session, bool held);
  void (*start_share)(void *ctx, uint64_t session, zrtc_text source);
  void (*stop_share)(void *ctx, uint64_t session);
  void (*connect_sfu)(void *ctx, uint64_t session, zrtc_text url, zrtc_text token);
  void (*disconnect_sfu)(void *ctx, uint64_t session);
  void (*set_subscription)(void *ctx, uint64_t session, zrtc_text participant, zrtc_track_kind kind, bool subscribed);
  void (*install_media_key)(void *ctx, uint64_t session, zrtc_text participant, uint8_t index, zrtc_text key);
  void (*close)(void *ctx, uint64_t session);
  /* Ends all capture and all threads that use the host. May be null. */
  void (*destroy)(void *ctx);
} zrtc_adapter;

/* The one function that an adapter exports. `host` stays valid until `destroy` returns, and `out` is
 * zeroed. False if there can be no media at all. */
bool zrtc_adapter_create(const zrtc_host *host, zrtc_adapter *out);

#ifdef __cplusplus
}
#endif

#endif
