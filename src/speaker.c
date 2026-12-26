// The sound devices of miniaudio, which run in the app.
#define MA_NO_DECODING
#define MA_ENABLE_ONLY_SPECIFIC_BACKENDS
#define MA_ENABLE_WASAPI
#define MA_ENABLE_COREAUDIO
#define MA_ENABLE_PULSEAUDIO
#define MA_ENABLE_ALSA
#define MA_ENABLE_NULL
// The one global that miniaudio keeps public, which the decoders have too.
#define ma_atomic_global_lock zatrix_speaker_atomic_lock
#include "sound.h"

typedef struct {
    ma_device device;
    void (*fill)(void *user, float *out, uint32_t frames);
    void (*suspended)(void *user, int suspended);
    void (*take)(void *user, const float *in, uint32_t frames);
    void *user;
} Device;

static const ma_backend backends[] = {ma_backend_wasapi, ma_backend_coreaudio, ma_backend_pulseaudio, ma_backend_alsa, ma_backend_null};
static const struct { int first, count; } choices[] = {{0, 4}, {4, 1}, {2, 1}};

static ma_result init(Device *self, int choice, const ma_device_config *config) {
    ma_context_config context = ma_context_config_init();
    context.pulse.pApplicationName = "Zatrix";
    context.allocationCallbacks = wiping;
    return ma_device_init_ex(backends + choices[choice].first, choices[choice].count, &context, config, &self->device);
}

static void fill(ma_device *device, void *out, const void *in, ma_uint32 frames) {
    (void)in;
    Device *self = device->pUserData;
    self->fill(self->user, out, frames);
}

// PulseAudio also says stopped when it suspends the sink, and started when that is over.
static void notify(const ma_device_notification *notice) {
    Device *self = notice->pDevice->pUserData;
    if (notice->type == ma_device_notification_type_stopped) self->suspended(self->user, 1);
    if (notice->type == ma_device_notification_type_started) self->suspended(self->user, 0);
}

// `output` is a `Sound.Output`. Every call but `zatrix_device_running` can wait for the sound server.
Device *zatrix_device_open(int output, void (*fill_)(void *, float *, uint32_t), void (*suspended)(void *, int), void *user) {
    Device *self = calloc(1, sizeof *self);
    if (!self) return NULL;
    self->fill = fill_;
    self->suspended = suspended;
    self->user = user;
    ma_device_config config = ma_device_config_init(ma_device_type_playback);
    config.playback.format = ma_format_f32;
    config.playback.channels = channels;
    config.sampleRate = rate;
    config.dataCallback = fill;
    config.notificationCallback = notify;
    config.pUserData = self;
    if (init(self, output, &config) == MA_SUCCESS) return self;
    free(self);
    return NULL;
}

static void take_in(ma_device *device, void *out, const void *in, ma_uint32 frames) {
    (void)out;
    Device *self = device->pUserData;
    self->take(self->user, in, frames);
}

// The microphone, in mono. `input` is a `Recorder.Input`. Also here every call can wait for the server.
Device *zatrix_microphone_open(int input, void (*take_)(void *, const float *, uint32_t), void *user) {
    Device *self = calloc(1, sizeof *self);
    if (!self) return NULL;
    self->take = take_;
    self->user = user;
    ma_device_config config = ma_device_config_init(ma_device_type_capture);
    config.capture.format = ma_format_f32;
    config.capture.channels = 1;
    config.sampleRate = rate;
    config.dataCallback = take_in;
    config.pUserData = self;
    if (init(self, input, &config) == MA_SUCCESS) return self;
    free(self);
    return NULL;
}

// How many frames the device holds that nobody heard yet.
uint32_t zatrix_device_latency(const Device *self) {
    uint64_t frames = (uint64_t)self->device.playback.internalPeriodSizeInFrames * self->device.playback.internalPeriods;
    uint32_t internal = self->device.playback.internalSampleRate;
    uint64_t converted = internal ? frames * rate / internal : 0;
    return converted < rate ? (uint32_t)converted : rate;
}

int zatrix_device_start(Device *self) { return ma_device_start(&self->device) == MA_SUCCESS; }

// Returns when `fill` runs no more.
int zatrix_device_stop(Device *self) { return ma_device_stop(&self->device) == MA_SUCCESS; }

static int uses_pulse(const Device *self) { return self->device.pContext->backend == ma_backend_pulseaudio; }

int zatrix_device_running(const Device *self) {
    if (ma_device_get_state(&self->device) != ma_device_state_started) return 0;
#ifdef MA_HAS_PULSEAUDIO
    // miniaudio does not notice a server that is gone, and waits for it. This only reads a field.
    const ma_context *context = self->device.pContext;
    if (uses_pulse(self)) return ((ma_pa_context_get_state_proc)context->pulse.pa_context_get_state)((ma_pa_context *)self->device.pulse.pPulseContext) == MA_PA_CONTEXT_READY;
#endif
    return 1;
}

void zatrix_device_close(Device *self) {
    // Or closing waits forever for a server that is gone. `ma_device_uninit` says why others must not be
    // stopped here: after the computer slept, that can wait forever too.
    if (uses_pulse(self)) ma_device_stop(&self->device);
    ma_device_uninit(&self->device);
    free(self);
}
