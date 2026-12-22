/* WaystepWPE's GObject classes: a display, toplevel, view and screen that
 * hand WebKit's calls to the browser's hooks (see wpe_platform.h).
 * GObject's subclassing macros translate poorly to Zig, so they live in
 * C; all the work is in Zig. */
#include "wpe_platform.h"

/* ---- display ---- */

#define WAYSTEP_TYPE_WPE_DISPLAY (waystep_wpe_display_get_type())
G_DECLARE_FINAL_TYPE(WaystepWPEDisplay, waystep_wpe_display, WAYSTEP, WPE_DISPLAY, WPEDisplay)

struct _WaystepWPEDisplay {
    WPEDisplay parent;
    const WaystepWPEHooks *hooks;
    WPEClipboard *clipboard;
};

G_DEFINE_FINAL_TYPE(WaystepWPEDisplay, waystep_wpe_display, WPE_TYPE_DISPLAY)

static const WaystepWPEHooks *hooks_of(WPEDisplay *display)
{
    return WAYSTEP_WPE_DISPLAY(display)->hooks;
}

/* ---- toplevel ---- */

#define WAYSTEP_TYPE_WPE_TOPLEVEL (waystep_wpe_toplevel_get_type())
G_DECLARE_FINAL_TYPE(WaystepWPEToplevel, waystep_wpe_toplevel, WAYSTEP, WPE_TOPLEVEL, WPEToplevel)

struct _WaystepWPEToplevel {
    WPEToplevel parent;
};

G_DEFINE_FINAL_TYPE(WaystepWPEToplevel, waystep_wpe_toplevel, WPE_TYPE_TOPLEVEL)

static void toplevel_set_title(WPEToplevel *toplevel, const char *title)
{
    const WaystepWPEHooks *h = hooks_of(wpe_toplevel_get_display(toplevel));
    h->toplevel_set_title(h->ctx, toplevel, title);
}

static WPEScreen *toplevel_get_screen(WPEToplevel *toplevel)
{
    const WaystepWPEHooks *h = hooks_of(wpe_toplevel_get_display(toplevel));
    return h->screen(h->ctx);
}

static gboolean toplevel_resize(WPEToplevel *toplevel, int width, int height)
{
    const WaystepWPEHooks *h = hooks_of(wpe_toplevel_get_display(toplevel));
    return h->toplevel_resize(h->ctx, toplevel, width, height);
}

static gboolean toplevel_set_fullscreen(WPEToplevel *toplevel, gboolean on)
{
    const WaystepWPEHooks *h = hooks_of(wpe_toplevel_get_display(toplevel));
    return h->toplevel_set_fullscreen(h->ctx, toplevel, on);
}

static void waystep_wpe_toplevel_class_init(WaystepWPEToplevelClass *klass)
{
    WPEToplevelClass *toplevel_class = WPE_TOPLEVEL_CLASS(klass);
    toplevel_class->set_title = toplevel_set_title;
    toplevel_class->get_screen = toplevel_get_screen;
    toplevel_class->resize = toplevel_resize;
    toplevel_class->set_fullscreen = toplevel_set_fullscreen;
}

static void waystep_wpe_toplevel_init(WaystepWPEToplevel *toplevel)
{
    (void)toplevel;
}

/* ---- view ---- */

#define WAYSTEP_TYPE_WPE_VIEW (waystep_wpe_view_get_type())
G_DECLARE_FINAL_TYPE(WaystepWPEView, waystep_wpe_view, WAYSTEP, WPE_VIEW, WPEView)

struct _WaystepWPEView {
    WPEView parent;
};

G_DEFINE_FINAL_TYPE(WaystepWPEView, waystep_wpe_view, WPE_TYPE_VIEW)

/* A view put in a toplevel takes its size and shows; one taken out
 * hides. The browser is told either way. */
static void view_toplevel_changed(WPEView *view, GParamSpec *pspec, gpointer data)
{
    (void)pspec;
    (void)data;
    WPEToplevel *toplevel = wpe_view_get_toplevel(view);
    if (!toplevel) {
        wpe_view_unmap(view);
    } else {
        int width = 0, height = 0;
        wpe_toplevel_get_size(toplevel, &width, &height);
        if (width && height)
            wpe_view_resized(view, width, height);
        wpe_view_map(view);
    }
    const WaystepWPEHooks *h = hooks_of(wpe_view_get_display(view));
    h->view_toplevel_changed(h->ctx, view);
}

static void view_constructed(GObject *object)
{
    G_OBJECT_CLASS(waystep_wpe_view_parent_class)->constructed(object);
    g_signal_connect(object, "notify::toplevel", G_CALLBACK(view_toplevel_changed), NULL);
}

static gboolean view_render_buffer(WPEView *view, WPEBuffer *buffer, const WPERectangle *damage, guint n_damage, GError **error)
{
    (void)damage;
    (void)n_damage;
    const WaystepWPEHooks *h = hooks_of(wpe_view_get_display(view));
    return h->render_buffer(h->ctx, view, buffer, error);
}

static void view_set_cursor_from_name(WPEView *view, const char *name)
{
    const WaystepWPEHooks *h = hooks_of(wpe_view_get_display(view));
    h->set_cursor(h->ctx, view, name);
}

static void waystep_wpe_view_class_init(WaystepWPEViewClass *klass)
{
    G_OBJECT_CLASS(klass)->constructed = view_constructed;
    WPEViewClass *view_class = WPE_VIEW_CLASS(klass);
    view_class->render_buffer = view_render_buffer;
    view_class->set_cursor_from_name = view_set_cursor_from_name;
}

static void waystep_wpe_view_init(WaystepWPEView *view)
{
    (void)view;
}

/* ---- screen ---- */

#define WAYSTEP_TYPE_WPE_SCREEN (waystep_wpe_screen_get_type())
G_DECLARE_FINAL_TYPE(WaystepWPEScreen, waystep_wpe_screen, WAYSTEP, WPE_SCREEN, WPEScreen)

struct _WaystepWPEScreen {
    WPEScreen parent;
};

G_DEFINE_FINAL_TYPE(WaystepWPEScreen, waystep_wpe_screen, WPE_TYPE_SCREEN)

static void waystep_wpe_screen_class_init(WaystepWPEScreenClass *klass)
{
    (void)klass;
}

static void waystep_wpe_screen_init(WaystepWPEScreen *screen)
{
    (void)screen;
}

WPEScreen *waystep_wpe_screen_new(guint32 id)
{
    return WPE_SCREEN(g_object_new(WAYSTEP_TYPE_WPE_SCREEN, "id", id, NULL));
}

/* ---- clipboard ---- */

#define WAYSTEP_TYPE_WPE_CLIPBOARD (waystep_wpe_clipboard_get_type())
G_DECLARE_FINAL_TYPE(WaystepWPEClipboard, waystep_wpe_clipboard, WAYSTEP, WPE_CLIPBOARD, WPEClipboard)

struct _WaystepWPEClipboard {
    WPEClipboard parent;
};

G_DEFINE_FINAL_TYPE(WaystepWPEClipboard, waystep_wpe_clipboard, WPE_TYPE_CLIPBOARD)

static GBytes *clipboard_read(WPEClipboard *clipboard, const char *format)
{
    const WaystepWPEHooks *h = hooks_of(wpe_clipboard_get_display(clipboard));
    return h->clipboard_read(h->ctx, format);
}

static void clipboard_changed(WPEClipboard *clipboard, GPtrArray *formats, gboolean is_local, WPEClipboardContent *content)
{
    WPE_CLIPBOARD_CLASS(waystep_wpe_clipboard_parent_class)->changed(clipboard, formats, is_local, content);
    if (!is_local)
        return;
    const WaystepWPEHooks *h = hooks_of(wpe_clipboard_get_display(clipboard));
    h->clipboard_set(h->ctx, formats, content);
}

static void waystep_wpe_clipboard_class_init(WaystepWPEClipboardClass *klass)
{
    WPEClipboardClass *clipboard_class = WPE_CLIPBOARD_CLASS(klass);
    clipboard_class->read = clipboard_read;
    clipboard_class->changed = clipboard_changed;
}

static void waystep_wpe_clipboard_init(WaystepWPEClipboard *clipboard)
{
    (void)clipboard;
}

void waystep_wpe_clipboard_foreign(WPEClipboard *clipboard, const char *const *formats, gsize n)
{
    /* WebKit compares formats by their interned pointers. */
    GPtrArray *list = g_ptr_array_new_null_terminated(n + 1, NULL, TRUE);
    for (gsize i = 0; i < n; i++)
        g_ptr_array_add(list, (gpointer)g_intern_string(formats[i]));
    WPE_CLIPBOARD_GET_CLASS(clipboard)->changed(clipboard, list, FALSE, NULL);
    g_ptr_array_unref(list);
}

/* ---- the display's methods ---- */

WPEClipboard *waystep_wpe_display_clipboard(WPEDisplay *display)
{
    WaystepWPEDisplay *self = WAYSTEP_WPE_DISPLAY(display);
    if (!self->clipboard)
        self->clipboard = g_object_new(WAYSTEP_TYPE_WPE_CLIPBOARD, "display", display, NULL);
    return self->clipboard;
}

static gboolean display_connect(WPEDisplay *display, GError **error)
{
    (void)display;
    (void)error;
    return TRUE;
}

static WPEView *display_create_view(WPEDisplay *display)
{
    return WPE_VIEW(g_object_new(WAYSTEP_TYPE_WPE_VIEW, "display", display, NULL));
}

static WPEToplevel *display_create_toplevel(WPEDisplay *display, guint max_views)
{
    WPEToplevel *toplevel = WPE_TOPLEVEL(g_object_new(WAYSTEP_TYPE_WPE_TOPLEVEL, "display", display, "max-views", max_views, NULL));
    const WaystepWPEHooks *h = hooks_of(display);
    h->toplevel_created(h->ctx, toplevel);
    return toplevel;
}

static WPEKeymap *display_get_keymap(WPEDisplay *display)
{
    const WaystepWPEHooks *h = hooks_of(display);
    return h->keymap(h->ctx);
}

static WPEBufferFormats *display_get_preferred_buffer_formats(WPEDisplay *display)
{
    const WaystepWPEHooks *h = hooks_of(display);
    return h->buffer_formats(h->ctx);
}

static guint display_get_n_screens(WPEDisplay *display)
{
    (void)display;
    return 1;
}

static WPEScreen *display_get_screen(WPEDisplay *display, guint index)
{
    const WaystepWPEHooks *h = hooks_of(display);
    return index == 0 ? h->screen(h->ctx) : NULL;
}

static WPEDRMDevice *display_get_drm_device(WPEDisplay *display)
{
    const WaystepWPEHooks *h = hooks_of(display);
    return h->drm_device(h->ctx);
}

static void waystep_wpe_display_class_init(WaystepWPEDisplayClass *klass)
{
    WPEDisplayClass *display_class = WPE_DISPLAY_CLASS(klass);
    display_class->connect = display_connect;
    display_class->create_view = display_create_view;
    display_class->create_toplevel = display_create_toplevel;
    display_class->get_keymap = display_get_keymap;
    display_class->get_preferred_buffer_formats = display_get_preferred_buffer_formats;
    display_class->get_n_screens = display_get_n_screens;
    display_class->get_screen = display_get_screen;
    display_class->get_drm_device = display_get_drm_device;
    display_class->get_clipboard = waystep_wpe_display_clipboard;
}

static void waystep_wpe_display_init(WaystepWPEDisplay *display)
{
    (void)display;
}

WPEDisplay *waystep_wpe_display_new(const WaystepWPEHooks *hooks)
{
    WaystepWPEDisplay *display = g_object_new(WAYSTEP_TYPE_WPE_DISPLAY, NULL);
    display->hooks = hooks;
    return WPE_DISPLAY(display);
}
