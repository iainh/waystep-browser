# WayStep Browser

`waystep-browser` will be a web browser for WayStep, built on
[WPE WebKit](https://wpewebkit.org) and drawn with WayStep's toolkit.

For now it is the first step: one web page in a window, on WPE WebKit's
built-in Wayland platform, to show WPE WebKit renders under WayStep
before the browser moves onto the toolkit.

```sh
waystep-browser [URL]
```

Ctrl+Q or closing the window quits.

## Building

It needs Zig 0.17.1 and WPE WebKit 2.54 or later built with the
WPEPlatform API (`wpe-webkit-2.0`, found with pkg-config). On Gentoo,
`net-libs/wpewebkit` from the extras overlay provides it.

```sh
zig build -Doptimize=ReleaseSafe --prefix /usr/local install
```

## Checking it under WayStep

Pages should come to WayStep as dmabufs, without being copied. To check,
look for dmabuf buffers in the Wayland traffic:

```sh
WAYLAND_DEBUG=1 waystep-browser 2>&1 | grep -m1 zwp_linux_buffer_params_v1
```

No output means WPE WebKit fell back to shared memory.

`waystep --headless` cannot show pages yet: its pixman renderer imports
no dmabufs, and WPE WebKit's Wayland platform still has the web process
render on the GPU. Run WayStep nested in a session instead.

## Licence

GNU General Public License, version 2 or later. See `COPYING`.
