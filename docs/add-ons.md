# Add-on support: specification

This document specifies Firefox-style add-ons (WebExtensions) for waystep-browser. The goal is to run the 1Password add-on from addons.mozilla.org, and simpler add-ons along the way.

It is written for the engineer or agent who implements it. It describes behaviour and the WebKit facilities available, not code. Where it gives a design, the design is a suggestion; the behaviour is the requirement.

## Clean-room rules

This browser is GPL-2.0-or-later and stays that way. GNOME Web (Epiphany) has a GPL-3.0-or-later add-on engine, and we must not copy or translate any of it.

- Do not read Epiphany's source code, its merge requests, or its add-on documentation, and do not search for them. This spec was written from a behavioural study of that engine, so you do not need it.
- Do not read the history of the Amp thread that wrote this spec; it contains excerpts of Epiphany's code.
- Use public, permissively documented sources: MDN's WebExtensions documentation (the API semantics to follow), Chrome's extension documentation, WebKit's own headers and API docs in `/usr/include/wpe-webkit-2.0`, and Mozilla's `mdn/webextensions-examples` repository for test add-ons.
- Write all code, names and file layouts yourself.

## What the browser is today

- Zig 0.17.1, built with `zig build`; tests with `zig build test`. Tests live inside the module they cover, and every module is listed in the `test {}` block at the end of `src/main.zig`.
- UI is drawn with the wstk toolkit (`zig-pkg/wstk-0.2.3-*`), immediate mode. WPE WebKit 2.54.4 renders pages into a surface below the window through the browser's own WPEPlatform (`src/platform.zig`, `src/wpe_platform.c`).
- `src/main.zig` owns the window: tabs (`App.newTab`, `App.tabs`, `App.current`), the toolbar, the address field, menus (`src/menu.zig`, used for context menus; `App.menu_for` says what an open menu is for), pages drawn over the web page (the downloads page is the pattern to copy for a full-window page), and the Settings window (`src/settings_window.zig`), a second window whose sections are `src/settings.zig` and the Add-ons page.
- Web views are created with the properties `display`, `network-session` (`app.net`) and `settings` (`app.web_settings`). A private window (`--private`) uses an ephemeral network session and writes nothing to disk.
- Data lives in `$XDG_DATA_HOME/waystep-browser/` (see `dataPath` in `main.zig`).
- The README documents every feature and shortcut; keep it current.
- Headless testing: `.amp/in/scripts/core.sh OUTDIR STEPS` starts the browser in headless WayStep against a local site and runs a steps file using `ctl` (waystepctl: `motion X Y`, `button N press|release|click`, `mods ctrl shift|none`, `key KEYSYM`, `capture FILE.png`, `quit`) and `step NAME [SECONDS]`. See `steps-*.sh` beside it for examples. waystepctl cannot type text. Use a screen of `SIZE=1100x800` so the whole window is visible.

## Facts about this WebKit build

These were checked on this machine.

- `webkit_web_extension_new` and the rest of `WebKitWebExtension.h` are stubs here: the library was built without `ENABLE_WK_WEB_EXTENSIONS`, so the call returns NULL without an error. WebKit's own add-on engine is not available. Parse `manifest.json` yourself (std.json is fine).
- Available and usable: `WebKitWebContext` (the web view has a `web-context` property and the context has the `initialize-web-process-extensions` signal), `webkit_web_context_register_uri_scheme`, `webkit_security_manager_register_uri_scheme_as_secure`, `webkit_web_context_set_web_process_extensions_directory` and `..._initialization_user_data`, `WebKitUserContentManager` with `webkit_user_script_new_for_world` and user style sheets for a world, script message handlers with reply, `webkit_web_view_evaluate_javascript` (takes a world name), `webkit_web_view_send_message_to_page`, `webkit_web_view_set_cors_allowlist`, and the view properties `default-content-security-policy`, `web-extension-mode` and `related-view`.
- A web-process extension (a shared library WebKit loads into each web process) builds against `pkg-config wpe-web-process-extension-2.0`. Its headers are in the same include directory (`WebKitWebPage.h`, `WebKitScriptWorld.h`, `WebKitFrame.h`, JavaScriptCore's `jsc/`). It can talk to the UI process with `WebKitUserMessage` (`webkit_web_page_send_message_to_view` with a reply), and it learns about frames through a script world's `window-object-cleared` signal.
- You may find that injected JavaScript plus script message handlers is enough and a web-process extension is not needed. That is your call; pick whichever gives isolated worlds and reliable replies with less code.

## Architecture

### Installing and storing add-ons

- An `.xpi` is a zip file. Installing one unpacks it into `$XDG_DATA_HOME/waystep-browser/extensions/<id>/`. Reject archive entries with absolute paths, `..` components, or links that leave the directory.
- The add-on's id is `browser_specific_settings.gecko.id` (or the older `applications.gecko.id`) from the manifest; when there is none, make a stable one from the file name.
- Keep a list of installed add-ons and whether each is enabled in the data directory. Load enabled add-ons at start-up. Private windows load no add-ons.
- Each add-on's `storage.local` and `storage.sync` data are JSON files in its own data folder, written after each change. `sync` behaves like a second local area.
- Give a way to install from a path: a command-line option such as `--install-addon FILE` and an Add-ons page (below). Installing replaces an add-on with the same id.

### The manifest

Read Manifest V2, the form 1Password's Firefox build uses, and accept the V3 spellings where they map directly (`action` for `browser_action`, `host_permissions` merged into permissions, `web_accessible_resources` objects with `resources` lists). Read at least: `manifest_version`, `name`, `short_name`, `version`, `description`, `default_locale`, `icons`, `permissions`, `optional_permissions`, `background` (`page`, `scripts`, `persistent`), `content_scripts`, `web_accessible_resources`, `browser_action` and `page_action` (`default_title`, `default_icon`, `default_popup`), `options_ui` / `options_page`, `commands`, `content_security_policy`.

- Strings of the form `__MSG_name__` in the name, description and action title resolve from `_locales/<locale>/messages.json`, trying the UI language, then `default_locale`. Message names match case-insensitively.
- Permissions split into API permissions (`tabs`, `storage`, `nativeMessaging`, …) and host permissions (match patterns such as `<all_urls>`, `*://*.example.com/*`). Implement match patterns as MDN's "Match patterns" page specifies, with unit tests for the tricky cases (scheme `*` meaning http and https only, `*.` host prefix matching the bare domain, path globs, `file:` URLs, `<all_urls>`).

### The add-on's own origin

- Serve each add-on's files from a custom URI scheme, for example `waystep-extension://<id>/<path>`. Register it as secure so pages on it get secure-context APIs. Send a MIME type from the file extension (at least html, js, mjs, css, json, svg, png, jpg, gif, webp, woff, woff2, ttf, wasm).
- Requests from the add-on's own pages may load any of its files. Requests from anywhere else (web pages, other add-ons) may load only files listed in `web_accessible_resources`, matched as globs. Anything else fails, as does an unknown id or a missing file.
- `runtime.getURL(path)` returns the URL of a file on this origin.

### Background page

- Each add-on with a `background` runs it in a hidden web view that lives as long as the add-on is enabled. It is never shown, but it must run timers and network requests normally. Check how a WPE view behaves without a visible surface on this platform; if it needs one, give it an off-screen one.
- When the manifest lists `background.scripts` instead of a page, make an HTML page that loads those scripts in order with `<script>` tags, as Firefox does, and serve it on the add-on's origin.
- Extension views (the background page, pop-ups, the options page) share one web process and context per add-on, so they can reach each other's `window` objects through `extension.getViews()`.
- Extension views use the default CSP `script-src 'self'; object-src 'self';` unless the manifest gives one, and `web-extension-mode` set to Manifest V2. Give them the add-on's host permissions as a CORS allowlist so their `fetch` and XHR reach permitted hosts.
- An extension view may navigate only within its own origin. A request from it to open a new window on http or https opens a browser tab instead.
- Write extension views' console messages to the browser's log, prefixed with the add-on's name, so failures can be found.

### Content scripts

- Each `content_scripts` entry becomes user scripts (and style sheets for `css`) for pages whose URL matches `matches` and none of `exclude_matches` (and `include_globs` / `exclude_globs` if you add them). `run_at`: `document_start` and `document_end` map directly; `document_idle`, the default, maps to document end. `all_frames` false means the top frame only. `match_about_blank` may be ignored at first.
- Content scripts run in an isolated script world per add-on, so the page cannot see their globals and they cannot see the page's. They share the DOM.
- Apply them to every tab, including tabs opened before the add-on was enabled (for those, from their next load).

### The `browser` object

- Extension views get the full API for the add-on's permissions. Content scripts get only: `runtime` (`id`, `getURL`, `getManifest`, `sendMessage`, `onMessage`, `connect`, `onConnect`, `lastError`), `storage`, `i18n`, and `extension.getURL`. Web pages get nothing.
- `chrome` is the same object as `browser`.
- Functions return promises. For Chrome compatibility, when the last argument is a function, call it with the result instead; on failure, call it with no arguments while `runtime.lastError` holds `{ message }`, and clear `lastError` afterwards.
- Events are objects with `addListener`, `removeListener` and `hasListener`.
- A function the browser does not implement should still exist where an add-on is likely to test for it, and reject with an error saying it is not supported. Log each such call with the add-on's name and the function, so we can see what 1Password needs.

### The bridge between pages and the browser

- Every API call from a page reaches the browser with: which add-on, which view or tab and frame, the function name, and its arguments as JSON. The browser answers with JSON or an error message, which becomes the promise's result or rejection.
- The browser must check the caller. A call only counts for the add-on whose world or origin it came from, and a content script may call only the content-script functions above. Reject malformed arguments with an error rather than crashing.
- Events go the other way: the browser runs a dispatch in the right world of the right view, with the event's arguments as JSON.

### Messaging semantics

Follow MDN for `runtime.sendMessage`, `runtime.onMessage`, `tabs.sendMessage` and ports:

- `runtime.sendMessage(message)` from an extension view or content script goes to every other extension view of the same add-on. The result is the first reply. A listener replies by calling `sendResponse` synchronously, by returning `true` and calling `sendResponse` later, or by returning a promise. When no listener will reply, the promise resolves to `undefined` once every view has run its listeners. Messages to other add-ons (an extension id argument) may reject as unsupported.
- `tabs.sendMessage(tabId, message, { frameId })` goes to that add-on's content scripts in that tab (all frames unless `frameId` is given), with the same reply rules.
- The `sender` given to listeners has `id`, `url`, `origin` (the frame's own, `"null"` when opaque, as in a sandboxed frame), and for content scripts `tab` (a tabs.Tab) and `frameId` (0 for the top frame).
- `runtime.connect` / `tabs.connect` and `onConnect` give `Port` objects with `name`, `sender`, `postMessage`, `onMessage`, `disconnect` and `onDisconnect`. A port closes when either end disconnects or its page goes away. 1Password relies on ports, and Epiphany did not have them.

### Native messaging

1Password's add-on reaches the 1Password desktop app through native messaging, which needs the `nativeMessaging` permission. Follow MDN's "Native messaging" page for Linux:

- Find the host manifest `<name>.json` in `~/.mozilla/native-messaging-hosts/`, then `/usr/lib/mozilla/native-messaging-hosts/` and `/usr/lib64/mozilla/native-messaging-hosts/`. It names the host `path`, `type` `stdio`, and `allowed_extensions`, which must contain the calling add-on's id; refuse otherwise.
- Start the host with two arguments, the manifest's path and the add-on's id, with stdin and stdout as pipes. Each message each way is a 32-bit length in native byte order followed by that many bytes of UTF-8 JSON. Pass the host's stderr to the browser's log.
- `runtime.connectNative(name)` returns a port that lives as long as the host process; the port disconnects when the host exits, and the host is stopped when the port is disconnected or the add-on unloads. `runtime.sendNativeMessage(name, message)` starts the host, sends one message, resolves with the first reply and then stops it.
- Do not block the UI thread on the pipes; read them from the GLib main loop.
- The 1Password app checks which program is talking to it. On Linux the user must list the browser's binary name in `/etc/1password/custom_allowed_browsers` and restart the app. Document this in the README. The host name 1Password uses and how the app checks the browser are not verified; find them from the host manifest the 1Password app installs and from what the add-on calls.

### APIs

Build them in this order. Each needs the permission MDN names for it.

Tier 1, the common core:

- `runtime`: `id`, `getURL`, `getManifest`, `sendMessage`, `onMessage`, `connect`, `onConnect`, `getBackgroundPage`, `getBrowserInfo` (name "WayStep Browser", vendor, version), `getPlatformInfo` (`os: "linux"`, `arch` from the build), `openOptionsPage` (opens the options page in a tab), `onInstalled` (fires once after install with `reason: "install"`, and after an update with `"update"`), `onStartup`, `setUninstallURL` (store only), `lastError`.
- `extension`: `getURL`, `getViews({ type })`, `getBackgroundPage`.
- `i18n`: `getMessage` with `$1`…`$9` substitutions and named placeholders, `getUILanguage`, `getAcceptLanguages`.
- `storage.local` and `storage.sync`: `get` (with null, a key, a list of keys, or an object of defaults), `set`, `remove`, `clear`, `getBytesInUse`, and `storage.onChanged` with `(changes, areaName)`.
- `tabs`: `query` (at least `active`, `currentWindow`, `lastFocusedWindow`, `url` patterns, `windowId`), `get`, `getCurrent`, `create`, `update` (`url`, `active`), `remove`, `reload`, `executeScript`, `insertCSS`, `removeCSS`, `sendMessage`, `connect`, `getZoom`, `setZoom`, and the events `onCreated`, `onUpdated` (with `changeInfo.status`, `url`, `title`), `onActivated`, `onRemoved`. Tab objects give `id`, `index`, `windowId`, `active`, `url` and `title` (only with the `tabs` permission or a matching host permission), `status`, `incognito: false`. Tab ids stay the same for a tab's life.
- `windows`: one window per process, so `getCurrent`, `getLastFocused`, `getAll`, `get` describe it; `WINDOW_ID_CURRENT` is -2. `create` with a URL may open a tab.
- `alarms`: all of it, timers on the GLib main loop.
- `browserAction` (and `action`): a toolbar button per add-on, showing its icon or title; a click opens `default_popup` in a pop-up panel under the button, or fires `onClicked` when there is none. `setIcon`, `setTitle`, `getTitle`, `setPopup`, `setBadgeText`, `setBadgeBackgroundColor`, `getBadgeText`. The pop-up is an extension view drawn over the page, sized to its content up to 800×600, closed by Escape, a click outside, or `window.close()`.
- `commands`: the manifest's shortcuts (Ctrl, Alt, Shift, letters, digits, `Period`, `Comma`, and so on) fire `onCommand`; `_execute_browser_action` opens the pop-up. Shortcuts the browser already uses keep their browser meaning.
- `menus` / `contextMenus`: `create`, `update`, `remove`, `removeAll`, `onClicked`, with contexts `page`, `link`, `selection`, `image`, `editable`, `all`, appended to the page's context menu as a submenu named after the add-on when it has more than one item.
- `notifications`: `create`, `clear`, `getAll`, `onClicked`, `onClosed`, shown through the freedesktop notification service over D-Bus (GIO), or in the window if no service answers.
- `cookies`, `downloads` (`download`, `search`, `cancel`, `erase`, `open`, `show`, `onCreated`, `onChanged`), `permissions` (`contains`, `getAll`; `request` grants only what the manifest lists), backed by the browser's network session and download list.

Tier 2, what 1Password asks for beyond the core:

- Native messaging and ports, above.
- `scripting`: `executeScript` (with `func` + `args` or `files`, `target.tabId`, `target.frameIds`, `allFrames`), `insertCSS`, `removeCSS`, run in the add-on's content-script world. `registerContentScripts`, `updateContentScripts`, `unregisterContentScripts` and `getRegisteredContentScripts` keep scripts that run on pages loaded afterwards, as the manifest's do, but only where the add-on has host permission; those with `persistAcrossSessions` (the default) are kept in `extension-data/<key>/scripts.json` until the add-on updates. `matchOriginAsFallback` is kept and reported but not acted on.
- `webNavigation`: `onBeforeNavigate`, `onCommitted`, `onDOMContentLoaded`, `onCompleted`, `onErrorOccurred` for the top frame at least, and `getFrame` / `getAllFrames` as far as WebKit lets us know the frames.
- `idle`: `queryState`, `setDetectionInterval`, `onStateChanged`, with "active" and "idle" based on the browser's own input; "locked" may come from logind over D-Bus if simple.
- `privacy`: settings objects (`services.passwordSavingEnabled` and others the add-on touches) whose `get` and `set` resolve sensibly and change nothing.
- `management`: `getSelf` and `getAll` describing installed add-ons.
- `clipboardWrite`: allow extension views to write the clipboard (`javascript-can-access-clipboard` on their settings).
- `webRequest`: accept listeners without calling them, give it Firefox's enum objects (`ResourceType`, `OnBeforeRequestOptions` and the like, keyed by each value upper-cased) since add-ons test them to tell browsers apart, and log that it is not supported. WebKit has no hook that could hold a request while an add-on decides.
- `declarativeNetRequest`: translate each add-on's enabled static rulesets, dynamic and session rules into WebKit content rule lists (src/dnr.zig), compiled on a thread and kept in the profile's content-filters store under a hash of what made them, so a start with the same rules only loads them. `block`, `allow`, `allowAllRequests` and `upgradeScheme` apply; `redirect` and `modifyHeaders` are left out and counted in the log, since WebKit applies those actions only for Apple's own add-ons, as are regular expressions WebKit's engine cannot take (alternation, counted repeats, `\d`) and `tabIds`. `getMatchedRules` and `testMatchOutcome` answer with nothing matched, as WebKit does not say which rule matched.

### The Add-ons page

The Add-ons section of the Settings window, opened by Ctrl+Shift+A: each installed add-on with its icon, name, version and description, a switch to enable or disable it, Options (when it has an options page), and Remove. An install entry takes a file path, since there is no file chooser yet. Show an add-on's requested permissions when it is installed.

## Security requirements

- Web pages never get any part of `browser`.
- Content scripts stay in their isolated world and get only the content-script subset.
- Every API call is checked against the add-on's permissions and, for anything touching a tab, its host permissions or `activeTab` (granted for the shown tab when the user clicks the add-on's button, shortcut or menu item).
- Extension views cannot navigate off their origin, and files outside `web_accessible_resources` are not served to other origins.
- Native hosts start only when their manifest lists the add-on.

## Verification

- Unit tests for manifest parsing, match patterns, `web_accessible_resources` globs, i18n lookup, storage `get` forms and native message framing.
- End to end, headless, with add-ons from `mdn/webextensions-examples`, building up: `borderify` (content script), `beastify` (pop-up, `tabs.executeScript`, messaging), `notify-link-clicks-i18n` (content script → background messaging, notifications, i18n), `menu-demo`, `stored-credentials`-style storage, `native-messaging` (with its Python host, registered in a temporary `$HOME/.mozilla/native-messaging-hosts`).
- Last, install 1Password from `https://addons.mozilla.org/firefox/downloads/latest/1password-x-password-manager/latest.xpi`. The 1Password app is not installed on this machine, so success here means: the background page loads, the toolbar button opens the pop-up, content scripts inject on a login page, and the log lists the unsupported calls it makes. Report that list.

## Delivery

Commit each working stage separately with a plain message that describes the change. Do not push. Keep the README's feature and shortcut sections current.
