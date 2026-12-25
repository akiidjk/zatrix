// The parts of miniaudio that Zatrix uses: the sound device, and decoders for WAV, FLAC and MP3.
// Its large structs stay on this side.
#define MA_NO_ENCODING
#define MA_NO_ENGINE
#define MA_NO_NODE_GRAPH
#define MA_NO_RESOURCE_MANAGER
#define MA_NO_GENERATION
#define MA_ENABLE_ONLY_SPECIFIC_BACKENDS
#define MA_ENABLE_WASAPI
#define MA_ENABLE_COREAUDIO
#define MA_ENABLE_PULSEAUDIO
#define MA_ENABLE_ALSA
#define MA_ENABLE_NULL
#define MINIAUDIO_IMPLEMENTATION
#include "miniaudio.h"

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

enum { rate = 48000, channels = 2 };

// What miniaudio frees held sound.
typedef union {
    size_t size;
    max_align_t align;
} Head;

static void *take(size_t size, void *user) {
    (void)user;
    if (size > SIZE_MAX - sizeof(Head)) return NULL;
    Head *head = malloc(sizeof *head + size);
    if (!head) return NULL;
    head->size = size;
    return head + 1;
}

static void give(void *memory, void *user) {
    (void)user;
    if (!memory) return;
    Head *head = (Head *)memory - 1;
    volatile unsigned char *bytes = memory;
    for (size_t i = 0; i < head->size; i++) bytes[i] = 0;
    free(head);
}

static void *change(void *memory, size_t size, void *user) {
    void *fresh = take(size, user);
    if (!fresh || !memory) return fresh;
    size_t old = ((Head *)memory - 1)->size;
    memcpy(fresh, memory, old < size ? old : size);
    give(memory, user);
    return fresh;
}

static const ma_allocation_callbacks wiping = {NULL, take, change, give};

typedef struct {
    ma_device device;
    void (*fill)(void *user, float *out, uint32_t frames);
    void (*stopped)(void *user);
    void *user;
} Device;

static void fill(ma_device *device, void *out, const void *in, ma_uint32 frames) {
    (void)in;
    Device *self = device->pUserData;
    self->fill(self->user, out, frames);
}

static void notify(const ma_device_notification *notice) {
    Device *self = notice->pDevice->pUserData;
    if (notice->type == ma_device_notification_type_stopped) self->stopped(self->user);
}

// Opens the default device, or with `silent` one that only keeps the time.
Device *zatrix_device_open(int silent, void (*fill_)(void *, float *, uint32_t), void (*stopped)(void *), void *user) {
    static const ma_backend real[] = {ma_backend_wasapi, ma_backend_coreaudio, ma_backend_pulseaudio, ma_backend_alsa};
    static const ma_backend null[] = {ma_backend_null};
    Device *self = calloc(1, sizeof *self);
    if (!self) return NULL;
    self->fill = fill_;
    self->stopped = stopped;
    self->user = user;
    ma_context_config context = ma_context_config_init();
    context.pulse.pApplicationName = "Zatrix";
    context.allocationCallbacks = wiping;
    ma_device_config config = ma_device_config_init(ma_device_type_playback);
    config.playback.format = ma_format_f32;
    config.playback.channels = channels;
    config.sampleRate = rate;
    config.dataCallback = fill;
    config.notificationCallback = notify;
    config.pUserData = self;
    if (ma_device_init_ex(silent ? null : real, silent ? 1 : sizeof real / sizeof *real, &context, &config, &self->device) == MA_SUCCESS) return self;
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

void zatrix_device_volume(Device *self, float volume) { ma_device_set_master_volume(&self->device, volume); }

void zatrix_device_close(Device *self) {
    ma_device_uninit(&self->device);
    free(self);
}

// `bytes` have to stay until the close. The formats are those of `SoundHelper.Format`.
ma_decoder *zatrix_decoder_open(const void *bytes, size_t len, int format) {
    static const ma_encoding_format formats[] = {ma_encoding_format_wav, ma_encoding_format_flac, ma_encoding_format_mp3};
    ma_decoder *self = calloc(1, sizeof *self);
    if (!self) return NULL;
    ma_decoder_config config = ma_decoder_config_init(ma_format_f32, channels, rate);
    config.encodingFormat = formats[format];
    // Without these, a jump in an MP3 decodes everything before it.
    config.seekPointCount = 64;
    config.allocationCallbacks = wiping;
    if (ma_decoder_init_memory(bytes, len, &config, self) == MA_SUCCESS) return self;
    free(self);
    return NULL;
}

// 0 if unknown.
uint64_t zatrix_decoder_length(ma_decoder *self) {
    ma_uint64 frames = 0;
    return ma_decoder_get_length_in_pcm_frames(self, &frames) == MA_SUCCESS ? frames : 0;
}

// 0 at the end.
uint32_t zatrix_decoder_read(ma_decoder *self, float *out, uint32_t frames) {
    ma_uint64 got = 0;
    ma_decoder_read_pcm_frames(self, out, frames, &got);
    return (uint32_t)got;
}

int zatrix_decoder_seek(ma_decoder *self, uint64_t frame) { return ma_decoder_seek_to_pcm_frame(self, frame) == MA_SUCCESS; }

void zatrix_decoder_close(ma_decoder *self) {
    ma_decoder_uninit(self);
    volatile unsigned char *bytes = (volatile unsigned char *)self;
    for (size_t i = 0; i < sizeof *self; i++) bytes[i] = 0;
    free(self);
}
