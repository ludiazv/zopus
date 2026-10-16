/* External-style consumer (B2 regression check).
 *
 * Simulates a C project using zopus the way the README documents it:
 * #include <opus/opus.h>, link libopus.a, public API only. The build
 * system compiles this with `zig cc` against the installed headers and
 * archive - outside the build graph - so it catches cases where the
 * shipped archive would not link for a real consumer (e.g. sanitizer
 * runtime references left in a Debug build).
 *
 * Encodes one 20 ms frame of silence and decodes it back; any failure
 * exits non-zero.
 */
#include <opus/opus.h>

#include <stdio.h>

int main(void)
{
    const char *version = opus_get_version_string();

    int err = 0;
    OpusEncoder *enc = opus_encoder_create(48000, 2, OPUS_APPLICATION_AUDIO, &err);
    if (enc == NULL) {
        fprintf(stderr, "external consumer: encoder create failed: %s\n", opus_strerror(err));
        return 1;
    }

    static int16_t pcm[960 * 2]; /* zero-initialized: one frame of silence */
    unsigned char packet[4000];
    opus_int32 len = opus_encode(enc, pcm, 960, packet, sizeof(packet));
    if (len < 0) {
        fprintf(stderr, "external consumer: encode failed: %s\n", opus_strerror((int)len));
        return 1;
    }

    OpusDecoder *dec = opus_decoder_create(48000, 2, &err);
    if (dec == NULL) {
        fprintf(stderr, "external consumer: decoder create failed: %s\n", opus_strerror(err));
        return 1;
    }

    static int16_t out[960 * 2];
    int n = opus_decode(dec, packet, len, out, 960, 0);
    if (n != 960) {
        fprintf(stderr, "external consumer: decode failed: n=%d\n", n);
        return 1;
    }

    opus_encoder_destroy(enc);
    opus_decoder_destroy(dec);

    printf("external consumer ok enc=%d dec=%d version=%s\n", (int)len, n, version);
    return 0;
}