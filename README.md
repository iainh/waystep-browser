# WayStep Browser

`waystep-browser` will be a web browser for WayStep, built on
[WPE WebKit](https://wpewebkit.org) and drawn with WayStep's toolkit.

For now it shows web pages in tabs in a toolkit window, under a toolbar
with Back, Forward, Reload and an address field. WebKit renders each
page into a surface below the window, through the browser's own
WPEPlatform classes (`src/wpe_platform.c` and `src/platform.zig`).

```sh
waystep-browser [URL...]
```

Each address given opens in a tab; with none, a blank tab waits for
one. The address field takes a URL, a host name such as `example.org`,
a file path, or words to search for with DuckDuckGo. As you type, it
lists the pages you visited that match; Down and Up choose one, and
Return or a click opens it. The pages visited are kept in
`$XDG_DATA_HOME/waystep-browser/history` (`~/.local/share` when
`XDG_DATA_HOME` is unset).

| Keys | Action |
| --- | --- |
| Ctrl+T | Open a tab |
| Ctrl+W | Close the tab |
| Ctrl+Tab, Ctrl+Page Down | Next tab |
| Ctrl+Shift+Tab, Ctrl+Page Up | Previous tab |
| Ctrl+L | Go to the address field |
| Escape | Close the completions, then put the address back |
| Ctrl+Q | Quit |

A middle click on a tab closes it, and a link that opens a new window
opens a tab after its own.

A right click on a page shows WebKit's menu for what is under the
pointer, such as a link's Open Link in New Window and Copy Link. A
`<select>` lists its options below it, with option groups and the one
chosen lit. Both are toolkit menus: Up, Down, Home, End and the page
keys move through them, Return chooses and Escape closes.

A page's `alert()`, `confirm()` and `prompt()`, and the question it may
ask before you leave it, show as a dialog over the page. The page takes
no input until you answer, but the tabs and toolbar still work, and the
dialog waits on its tab while you look at another. Return answers OK;
Escape cancels.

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
