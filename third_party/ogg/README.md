# Vendored libogg 1.3.6 (framing only)

Source: https://gitlab.xiph.org/xiph/ogg.git, commit
`be05b13e98b048f0b5a0f5fa8ce514d56db5f822` ("Set release date for 1.3.6",
2025-06-15). Only the files the zopus `ogg` wrapper needs are vendored:

- `src/framing.c`, `src/crctable.h` — page/packet framing, CRC.
- `include/ogg/ogg.h`, `include/ogg/os_types.h` — public API.
- `COPYING` — the libogg licence (BSD-style).

Deliberately **not** vendored:

- `src/bitwise.c` — bit-packing helpers used by codecs like Vorbis;
  `framing.c` does not use it.
- `include/ogg/config_types.h.in` — `config_types.h` does not exist in
  the source tree; `build.zig` generates it (see `addOgg`).
- Everything else (configure/Makefile machinery, examples).

`HAVE_CONFIG_H` is left undefined when compiling `framing.c`, so it
does not look for a `config.h`.
