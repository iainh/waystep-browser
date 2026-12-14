# WayStep Browser

`waystep-browser` will be a web browser for WayStep, built on
[WPE WebKit](https://wpewebkit.org) and drawn with WayStep's toolkit.

For now it shows one web page in a toolkit window, under a toolbar with
Back, Forward, Reload and an address field. WebKit renders the page into
a surface below the window, through the browser's own WPEPlatform
classes (`src/wpe_platform.c` and `src/platform.zig`).

```sh
waystep-browser [URL]
```

Ctrl+L goes to the address field. Ctrl+Q or closing the window quits.

## Building

It needs Zig 0.17.1, WayStep's source tree beside it (`../waystep`), and
WPE WebKit 2.54 or later built with the WPEPlatform API
(`wpe-webkit-2.0`, found with pkg-config). On Gentoo, `net-libs/wpewebkit`
from the extras overlay provides it.

```sh
zig build -Doptimize=ReleaseSafe --prefix /usr/local install
```

## Checking it under WayStep

When the compositor imports dmabufs, pages come to it as dmabufs,
without being copied. To check, look for dmabuf buffers in the Wayland
traffic:

```sh
WAYLAND_DEBUG=1 waystep-browser 2>&1 | grep -m1 zwp_linux_buffer_params_v1
```

When it imports none, as `waystep --headless` with its pixman renderer,
the browser reports no GPU to WebKit, which then renders pages to shared
memory.

## Licence

GNU General Public License, version 2 or later. See `COPYING`.
