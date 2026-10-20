//! zopus package root: re-exports the libopus wrapper.
//!
//! `@import("opus")` (a module import, not a path import): the "opus"
//! module is registered on this module by the root build.zig, and that
//! module is the one that carries the generated `opus_c` binding.
pub const opus = @import("opus");
