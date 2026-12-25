// The decoders of miniaudio for WAV, FLAC and MP3, which only the helper process uses. Its large structs
// stay on this side.
#define MA_NO_DEVICE_IO
#include "sound.h"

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
