//! Ogg/Opus container layer.
//!
//! Public surface: `Writer`, `Reader`, `PacketReader`, plus the
//! `Source` interface and its ready-made implementations. The
//! implementation lives in `ogg_writer.zig` and `ogg_reader.zig`;
//! framing/CRC work is done by the vendored libogg 1.3.6
//! (`third_party/ogg`, framing.c only), behind the `ogg_c` binding.
//! No libogg types appear in this module's public API.
//!
//! Chained files (several Opus streams concatenated) are read up to
//! the end of the first stream only: at the first EOS page, reading
//! stops and later streams are ignored.

pub const Writer = @import("ogg_writer.zig").Writer;
pub const WriterError = @import("ogg_writer.zig").WriteError;

pub const Error = @import("ogg_reader.zig").Error;
pub const Source = @import("ogg_reader.zig").Source;
pub const FileSource = @import("ogg_reader.zig").FileSource;
pub const SliceSource = @import("ogg_reader.zig").SliceSource;
pub const Head = @import("ogg_reader.zig").Head;
pub const Tags = @import("ogg_reader.zig").Tags;
pub const Packet = @import("ogg_reader.zig").Packet;
pub const PacketReader = @import("ogg_reader.zig").PacketReader;
pub const Reader = @import("ogg_reader.zig").Reader;
