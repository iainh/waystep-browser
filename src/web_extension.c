/* The browser's web process extension, which WebKit loads into each web
 * process. While the "privacy-signals" setting is on, every HTTP
 * request carries DNT: 1 and Sec-GPC: 1, and pages see
 * navigator.doNotTrack "1" and navigator.globalPrivacyControl true, as
 * the Global Privacy Control spec pairs them. The browser gives the
 * setting when the process starts and sends "privacy-signals" with the
 * new value when it changes; the headers follow at once, the page
 * properties from each page's next load. */

#include <wpe/webkit-web-process-extension.h>

static gboolean signals_on;

static const char navigator_js[] =
    "Object.defineProperty(Navigator.prototype, 'doNotTrack', { get() { return '1'; }, configurable: true, enumerable: true });"
    "Object.defineProperty(Navigator.prototype, 'globalPrivacyControl', { get() { return true; }, configurable: true, enumerable: true });";

static gboolean send_request(WebKitWebPage *page, WebKitURIRequest *request, WebKitURIResponse *redirect, gpointer data)
{
    (void)page;
    (void)redirect;
    (void)data;
    /* None for a request that is not HTTP, such as data: or file:. */
    SoupMessageHeaders *headers = webkit_uri_request_get_http_headers(request);
    if (signals_on && headers) {
        soup_message_headers_replace(headers, "DNT", "1");
        soup_message_headers_replace(headers, "Sec-GPC", "1");
    }
    return FALSE;
}

static void page_created(WebKitWebProcessExtension *extension, WebKitWebPage *page, gpointer data)
{
    (void)extension;
    (void)data;
    g_signal_connect(page, "send-request", G_CALLBACK(send_request), NULL);
}

static void window_object_cleared(WebKitScriptWorld *world, WebKitWebPage *page, WebKitFrame *frame, gpointer data)
{
    (void)page;
    (void)data;
    if (!signals_on)
        return;
    JSCContext *js = webkit_frame_get_js_context_for_script_world(frame, world);
    JSCValue *result = jsc_context_evaluate(js, navigator_js, -1);
    g_clear_object(&result);
    g_object_unref(js);
}

static gboolean user_message(WebKitWebProcessExtension *extension, WebKitUserMessage *message, gpointer data)
{
    (void)extension;
    (void)data;
    if (g_strcmp0(webkit_user_message_get_name(message), "privacy-signals") != 0)
        return FALSE;
    GVariant *on = webkit_user_message_get_parameters(message);
    if (on && g_variant_is_of_type(on, G_VARIANT_TYPE_BOOLEAN))
        signals_on = g_variant_get_boolean(on);
    return TRUE;
}

G_MODULE_EXPORT void webkit_web_process_extension_initialize_with_user_data(WebKitWebProcessExtension *extension, const GVariant *data)
{
    GVariant *on = (GVariant *)data;
    signals_on = on && g_variant_is_of_type(on, G_VARIANT_TYPE_BOOLEAN) && g_variant_get_boolean(on);
    g_signal_connect(extension, "page-created", G_CALLBACK(page_created), NULL);
    g_signal_connect(extension, "user-message-received", G_CALLBACK(user_message), NULL);
    g_signal_connect(webkit_script_world_get_default(), "window-object-cleared", G_CALLBACK(window_object_cleared), NULL);
}
