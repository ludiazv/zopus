/* zopus C example (T3).
 *
 * Uses only the public libopus API: includes <opus/opus.h>, links the
 * static libopus.a, and sets the bitrate with the OPUS_SET_BITRATE_REQUEST
 * constant plus opus_encoder_ctl (not the OPUS_SET_BITRATE(x) macro).
 *
 * Encodes the canonical test signal (1 s of a 440 Hz stereo sine at
 * 48 kHz, amplitude 10000, 20 ms frames), decodes it, and prints
 * FNV-1a 64-bit hashes of the encoded packets and the decoded samples so
 * the output can be compared against the Zig round trip of the same build.
 */
#include <opus/opus.h>

#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define SAMPLE_RATE 48000
#define CHANNELS 2
#define N_SECONDS 1
#define FRAME_SAMPLES 960 /* 20 ms at 48 kHz */
#define N_FRAMES (SAMPLE_RATE * N_SECONDS / FRAME_SAMPLES)
#define BITRATE 32000
#define MAX_PACKET 8192

static uint64_t fnv1a_update(uint64_t h, const uint8_t *data, size_t len) {
    for (size_t i = 0; i < len; i++) {
        h ^= data[i];
        h *= 0x100000001b3ULL;
    }
    return h;
}

static void generate_signal(int16_t *pcm, int n_per_channel) {
    const double inc = 2.0 * M_PI * 440.0 / (double)SAMPLE_RATE;
    for (int i = 0; i < n_per_channel; i++) {
        const int16_t s = (int16_t)lround(10000.0 * sin(inc * (double)i));
        pcm[2 * i] = s;
        pcm[2 * i + 1] = s;
    }
}

int main(void) {
    const int n = SAMPLE_RATE * N_SECONDS;
    static int16_t pcm_in[2 * SAMPLE_RATE * N_SECONDS];
    static int16_t pcm_out[2 * SAMPLE_RATE * N_SECONDS];
    static uint8_t packets[N_FRAMES][MAX_PACKET];
    static int packet_lens[N_FRAMES];

    generate_signal(pcm_in, n);

    int err = 0;
    OpusEncoder *enc = opus_encoder_create(SAMPLE_RATE, CHANNELS, OPUS_APPLICATION_AUDIO, &err);
    if (enc == NULL) {
        fprintf(stderr, "opus_encoder_create: %s\n", opus_strerror(err));
        return 1;
    }
    if (opus_encoder_ctl(enc, OPUS_SET_BITRATE_REQUEST, BITRATE) != OPUS_OK) {
        fprintf(stderr, "opus_encoder_ctl: failed\n");
        return 1;
    }

    uint64_t enc_hash = 0xcbf29ce484222325ULL;
    for (int frame = 0; frame < N_FRAMES; frame++) {
        const int len = opus_encode(
            enc,
            pcm_in + (size_t)frame * FRAME_SAMPLES * CHANNELS,
            FRAME_SAMPLES,
            packets[frame],
            MAX_PACKET);
        if (len < 0) {
            fprintf(stderr, "opus_encode: %s\n", opus_strerror(len));
            return 1;
        }
        packet_lens[frame] = len;
        const uint8_t size_be[4] = {
            (uint8_t)((uint32_t)len >> 24),
            (uint8_t)((uint32_t)len >> 16),
            (uint8_t)((uint32_t)len >> 8),
            (uint8_t)len,
        };
        enc_hash = fnv1a_update(enc_hash, size_be, 4);
        enc_hash = fnv1a_update(enc_hash, packets[frame], (size_t)len);
    }

    /* OPUS_GET_LOOKAHEAD is an encoder CTL in libopus 1.6.1 (it returns the
     * encoder contribution plus the fixed decoder contribution), so query it
     * on the encoder before destroying it. */
    int lookahead = 0;
    if (opus_encoder_ctl(enc, OPUS_GET_LOOKAHEAD_REQUEST, &lookahead) != OPUS_OK) {
        fprintf(stderr, "opus_encoder_ctl(OPUS_GET_LOOKAHEAD_REQUEST) failed\n");
        return 1;
    }
    opus_encoder_destroy(enc);

    OpusDecoder *dec = opus_decoder_create(SAMPLE_RATE, CHANNELS, &err);
    if (dec == NULL) {
        fprintf(stderr, "opus_decoder_create: %s\n", opus_strerror(err));
        return 1;
    }

    int decoded_total = 0;
    for (int frame = 0; frame < N_FRAMES; frame++) {
        const int decoded = opus_decode(dec, packets[frame], packet_lens[frame],
                                        pcm_out + decoded_total * CHANNELS,
                                        n - decoded_total, 0);
        if (decoded < 0) {
            fprintf(stderr, "opus_decode: %s\n", opus_strerror(decoded));
            return 1;
        }
        decoded_total += decoded;
    }

    opus_decoder_destroy(dec);

    uint64_t dec_hash = fnv1a_update(0xcbf29ce484222325ULL,
                                     (const uint8_t *)pcm_out,
                                     (size_t)decoded_total * CHANNELS * sizeof(int16_t));

    printf("ENC_HASH=%016llx\n", (unsigned long long)enc_hash);
    printf("DEC_HASH=%016llx\n", (unsigned long long)dec_hash);
    printf("LOOKAHEAD=%d\n", lookahead);
    printf("DECODED_SAMPLES=%d\n", decoded_total);
    return 0;
}