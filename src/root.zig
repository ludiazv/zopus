//! zopus package root: re-exports the libopus wrapper.
//!
//! `@import("opus")` (a module import, not a path import): the "opus"
//! module is registered on this module by the root build.zig, and that
//! module is the one that carries the generated `opus_c` binding.
//!
//! Consumers should use the top-level names below (`@import("zopus").Encoder`,
//! etc.). The nested `opus` namespace is kept for existing code.

pub const opus = @import("opus");
pub const ogg = @import("ogg");

pub const Application = opus.Application;
pub const Decoder = opus.Decoder;
pub const Encoder = opus.Encoder;
pub const Error = opus.Error;
pub const FrameDuration = opus.FrameDuration;
pub const SampleRates = opus.SampleRates;
pub const dredDisabled = opus.dredDisabled;
pub const max_packet_bytes = opus.max_packet_bytes;
pub const packetSamples = opus.packetSamples;
pub const versionString = opus.versionString;
