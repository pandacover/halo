# Halo's copy of Capy

Based on Capy upstream PR #123 (commit 5481d47, "migrate to Zig 0.15.2"), ported to Zig 0.17.1.

What changed:

- Only the GTK 4 backend is kept (Linux and FreeBSD). Windows, macOS, Android and Web backends, examples and the Android SDK were removed.
- The zigimg dependency was dropped, so PNG loading (`ImageData.fromFile` / `fromBuffer`) returns `error.Unsupported`.
- `src/compat.zig` replaces APIs removed from Zig's std: `std.meta.fields`, `@Type` for structs, `std.Thread.Mutex`, `std.Thread.RwLock`, `std.time.Instant` and `std.Thread.sleep`.
- Small fixes for other std changes (`Fn.param_types`, `@Tuple`, optimize mode names, env var lookup, CRC8).
- GTK bindings are generated at build time with `b.addTranslateC` from `src/backends/gtk/gtk.h` instead of the 72K-line pre-generated `gtk.zig`.
- GTK TextArea: word wrap, a `readOnly` property, auto-scroll to the end on `setText`, and `getText` no longer leaks GTK's buffer.
- GTK TextField: pressing Enter fires the click handler (so `.onclick` works as "submit").

Capy is MIT licensed (see LICENSE).
