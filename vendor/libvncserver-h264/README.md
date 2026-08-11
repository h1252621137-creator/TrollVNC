# LibVNCServer Open H.264 overrides

These files replace selected members of TrollVNC's prebuilt `libvncserver.a` at link time.

- ABI/source baseline: LibVNCServer commit `722c7f8` (`0.9.15` plus UltraVNC repeater mode 2).
- H.264 change: upstream pull request `#736`, commit `4435612`, rebased onto that baseline.
- Recompiled allocation users: `main.c`, `rfbserver.c`, `scale.c`, and `httpd.c`.
- Recompiled statistics support: `stats.c`.

The allocation users must be compiled with the extended headers because Open H.264 adds fields to
`rfbScreenInfo` and `rfbClientRec`. Do not remove these overrides while retaining the extended headers.

The files remain under LibVNCServer's GPL-compatible upstream licensing; see the headers in each source file and the
top-level TrollVNC `COPYING` file.
