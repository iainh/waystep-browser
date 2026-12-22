/* WaystepWPE: a WPEPlatform implementation over WayStep's toolkit. The
 * classes here only forward WebKit's calls to the browser's hooks, which
 * do the work in Zig (src/platform.zig). */
#pragma once

#include <wpe/wpe-platform.h>

typedef struct {
    void *ctx;
    /* WebKit made a toplevel for a new view; the browser ties it to a
     * window and sets its size and scale. */
    void (*toplevel_created)(void *ctx, WPEToplevel *toplevel);
    /* A page asked to resize its window. */
    gboolean (*toplevel_resize)(void *ctx, WPEToplevel *toplevel, int width, int height);
    void (*toplevel_set_title)(void *ctx, WPEToplevel *toplevel, const char *title);
    /* The one screen (transfer none). */
    WPEScreen *(*screen)(void *ctx);
    /* The device to render on, or NULL for shared memory (transfer none). */
    WPEDRMDevice *(*drm_device)(void *ctx);
    /* The dmabuf formats the compositor takes, or NULL (transfer full). */
    WPEBufferFormats *(*buffer_formats)(void *ctx);
    /* The keyboard's keymap (transfer none). */
    WPEKeymap *(*keymap)(void *ctx);
    /* Show a frame WebKit rendered. */
    gboolean (*render_buffer)(void *ctx, WPEView *view, WPEBuffer *buffer, GError **error);
    /* The pointer's look over the page, by its CSS name. */
    void (*set_cursor)(void *ctx, WPEView *view, const char *name);
    /* A view joined a toplevel or left one. */
    void (*view_toplevel_changed)(void *ctx, WPEView *view);
    /* A page wants to cover the screen, or to stop. */
    gboolean (*toplevel_set_fullscreen)(void *ctx, WPEToplevel *toplevel, gboolean on);
    /* The desktop's clipboard as `format`, or NULL (transfer full). */
    GBytes *(*clipboard_read)(void *ctx, const char *format);
    /* A page put `content` on the clipboard, readable as `formats`; NULL
     * empties it. */
    void (*clipboard_set)(void *ctx, GPtrArray *formats, WPEClipboardContent *content);
} WaystepWPEHooks;

/* A display calling `hooks`, which must outlive it. */
WPEDisplay *waystep_wpe_display_new(const WaystepWPEHooks *hooks);

/* A screen whose size and scale the browser sets. */
WPEScreen *waystep_wpe_screen_new(guint32 id);

/* The clipboard `display` gives its pages: the desktop's. */
WPEClipboard *waystep_wpe_display_clipboard(WPEDisplay *display);

/* The desktop's clipboard holds another program's data now, or none, to
 * be had as `formats` (NULL-terminated, `n` of them). */
void waystep_wpe_clipboard_foreign(WPEClipboard *clipboard, const char *const *formats, gsize n);
