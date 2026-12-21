// The `browser` object an add-on's pages and content scripts see. The
// browser injects this with a configuration object: the add-on's id,
// base URL, manifest, messages and permissions, which world it runs in
// ("content" for content scripts, "page" for the add-on's own pages),
// the script message handler to post to, and, for pages, a token that
// proves the call comes from this script.
//
// Every call goes to the browser as JSON, {k: token, f: frame, n: name,
// a: args}, and comes back as {r: result} or {e: error}. Each frame
// keeps one "poll" call open, which the browser answers with the events
// queued for it.
(function (cfg) {
"use strict";
const base = cfg.base;
if (cfg.kind === "page" && location.protocol + "//" + location.host + "/" !== base) return;
const handlers = window.webkit && window.webkit.messageHandlers;
const handler = handlers && handlers[cfg.handler];
if (!handler) return;
const postMessage = handler.postMessage.bind(handler);
const JSONparse = JSON.parse, JSONstringify = JSON.stringify;
const windowOpen = window.open.bind(window);
const isPage = cfg.kind === "page";
const perms = new Set(cfg.perms);
let frame = Array.from(crypto.getRandomValues(new Uint32Array(4)), (n) => n.toString(36)).join("");
let portSerial = 0;

function post(n, a) {
    return postMessage(JSONstringify({ k: cfg.token, f: frame, n: n, a: a || [] }));
}
// The add-on's pages open now, which the browser keeps up to date.
let views = [];
function topName() {
    try {
        return window.top.name;
    } catch (e) {
        return "";
    }
}
// Tabs a page opened run on its opener's scripts, so the browser asks
// each tab's top frame, in this world, for its key to tell them apart;
// a frame within one gives its top's origin.
// A frame within one names its top's key when it can read it, else
// its top's origin, and waits until its top is known.
function topOrigin() {
    const o = location.ancestorOrigins;
    return o && o.length ? o[o.length - 1] : location.origin;
}
function keyOf(w) {
    try {
        return { key: w.__waystepFrame || "", ready: w.__waystepReady };
    } catch (e) {
        return { key: "", ready: null };
    }
}
// Its parent's key too, for webNavigation's parentFrameId.
function hello() {
    const none = { key: "", ready: null };
    const t = window === window.top ? none : keyOf(window.top);
    const p = window === window.top ? none : keyOf(window.parent);
    return Promise.all([t.ready, p.ready]).catch(() => {}).then(() => post("hello", [location.href, window === window.top, topName(), topOrigin(), t.key, p.key, self.origin])).then((raw) => {
        try {
            const r = JSONparse(raw);
            if (Array.isArray(r.r)) views = r.r;
        } catch (e) { /* none known */ }
        return raw;
    });
}
// A page the background page opened runs on its scripts: the browser
// named its window, which says which page it is.
if (isPage && cfg.background && topName().startsWith("waystep-view-") && topName() !== cfg.bgName) {
    cfg.background = false;
    cfg.name = topName();
}
if (isPage && window === window.top && cfg.name) window.name = cfg.name;
// The browser sizes its pop-up to the page in it. Asked once
// (measure_js), this answers with the page's size, null while it loads,
// and from then on tells each change as soon as the page lays out: its
// natural width, and its height at that width.
if (isPage && window === window.top) {
    const measure = () => {
        const d = document.documentElement, b = document.body;
        if (!d || document.readyState === "loading") return null;
        const old = d.style.width;
        d.style.width = "max-content";
        const w = Math.ceil(Math.max(d.getBoundingClientRect().width, b ? b.scrollWidth : 0));
        let h = 0;
        if (b) {
            const cs = getComputedStyle(b);
            h = Math.ceil(b.getBoundingClientRect().height + parseFloat(cs.marginTop) + parseFloat(cs.marginBottom));
        }
        if (!h) h = d.scrollHeight;
        d.style.width = old;
        return [w, h];
    };
    let sizing = null;
    Object.defineProperty(window, "__waystepSizePopup", { value: () => {
        if (!sizing) {
            sizing = new ResizeObserver(() => {
                const size = measure();
                if (size) call("popup.size", size).catch(() => {});
            });
            const watch = () => {
                sizing.observe(document.documentElement);
                if (document.body) sizing.observe(document.body);
            };
            if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", watch, { once: true }); else watch();
        }
        return measure();
    } });
}
let ready = hello();
if (!isPage) {
    Object.defineProperty(window, "__waystepFrame", { value: frame });
    Object.defineProperty(window, "__waystepReady", { get: () => ready });
    // The browser makes content scripts' import(x) call this, from the
    // add-on file `from` (routeImports). WebKit holds such an import to
    // the page's content security policy, which Firefox does not; so
    // when the policy refuses one of the add-on's own modules, it is
    // fetched, which the policy leaves to this world, and run as a
    // script. A module that imports or exports cannot run so, and fails
    // as it would have.
    const imported = new Map();
    const AsyncFunction = (async () => {}).constructor;
    Object.defineProperty(window, "__waystepImport", { value: (from, spec) => {
        let url = String(spec);
        try {
            if (/^\.{0,2}\//.test(url)) url = new URL(url, new URL(from, base)).href;
        } catch (e) {
            return Promise.reject(e);
        }
        return import(url).catch((err) => {
            if (!url.startsWith(base)) throw err;
            if (!imported.has(url)) {
                imported.set(url, fetch(url).then((r) => r.ok ? r.text() : Promise.reject(err))
                    .then((text) => new AsyncFunction("\"use strict\";" + text + "\n//# sourceURL=" + url)())
                    .then(() => Object.freeze(Object.create(null, { [Symbol.toStringTag]: { value: "Module" } }))));
            }
            return imported.get(url).catch((e) => {
                report(e);
                throw err;
            });
        });
    } });
    // A style sheet of the add-on's linked in the page, which its
    // style-src may refuse, as Firefox's does not: it is fetched, which
    // the policy leaves to this world, and adopted where the link is,
    // its url()s made whole, and the link told it loaded, as scripts may
    // wait for that.
    const sheetFor = (link) => {
        const href = link.href;
        if (!href.startsWith(base)) return;
        link.addEventListener("error", () => {
            fetch(href).then((r) => r.ok ? r.text() : Promise.reject(new Error(r.status + " for " + href))).then((text) => {
                const sheet = new CSSStyleSheet();
                sheet.replaceSync(text.replace(/url\(\s*(['"]?)([^'")]*)\1\s*\)/g, (m, q, u) => {
                    try {
                        return "url(" + JSONstringify(new URL(u, href).href) + ")";
                    } catch (e) {
                        return m;
                    }
                }));
                const root = link.getRootNode();
                if (!("adoptedStyleSheets" in root)) return;
                root.adoptedStyleSheets = [...root.adoptedStyleSheets, sheet];
                link.dispatchEvent(new Event("load"));
            }).catch(report);
        }, { once: true });
    };
    const linkHref = Object.getOwnPropertyDescriptor(HTMLLinkElement.prototype, "href");
    Object.defineProperty(HTMLLinkElement.prototype, "href", {
        ...linkHref,
        set(v) {
            linkHref.set.call(this, v);
            sheetFor(this);
        },
    });
    {
        const setAttr = Element.prototype.setAttribute;
        Element.prototype.setAttribute = function (name, value) {
            const r = setAttr.call(this, name, value);
            if (this instanceof HTMLLinkElement && String(name).toLowerCase() === "href") sheetFor(this);
            return r;
        };
    }
    // A frame the add-on's content scripts give one of its pages, which
    // the page's content security policy (frame-src) keeps empty, as
    // Firefox's does not: the browser shows the add-on's page over it
    // instead, told where the frame is as it moves ("overlay"). Its
    // scripts set frames' src in this world, so a setter here sees them.
    // A frame left on about:blank, which the page may read, was blocked;
    // one that loaded is the add-on's, which it may not.
    if (window === window.top) {
        const tracked = new Map();
        let serial = 0, loop = 0, blocks = false;
        const frameSrc = Object.getOwnPropertyDescriptor(HTMLIFrameElement.prototype, "src");
        const focus = HTMLElement.prototype.focus;
        const tick = () => {
            loop = 0;
            for (const [el, t] of tracked) {
                if (!t.blocked) continue;
                // One taken out of the page may be put back as it is.
                let visible = el.isConnected, box = [0, 0, 0, 0];
                if (visible) {
                    const r = el.getBoundingClientRect();
                    const cs = getComputedStyle(el);
                    visible = cs.visibility !== "hidden" && cs.display !== "none" && Number(cs.opacity) > 0 && el.clientWidth > 0 && el.clientHeight > 0;
                    box = [r.left + el.clientLeft, r.top + el.clientTop, el.clientWidth, el.clientHeight];
                }
                const key = t.url + " " + box.join() + " " + visible;
                if (key === t.last) continue;
                t.last = key;
                call("overlay", [t.id, t.url, ...box, visible]).catch(() => {});
            }
            for (const t of tracked.values()) if (t.blocked) {
                loop = requestAnimationFrame(tick);
                break;
            }
        };
        const block = (t) => {
            t.blocked = true;
            t.last = "";
            if (!loop) loop = requestAnimationFrame(tick);
        };
        const noted = (el, url) => {
            if (!url.startsWith(base)) {
                const t = tracked.get(el);
                if (t) {
                    tracked.delete(el);
                    if (t.blocked) call("overlay", [t.id, null]).catch(() => {});
                }
                return;
            }
            let t = tracked.get(el);
            if (!t) {
                t = { id: "f" + ++serial, url, blocked: false, last: "" };
                tracked.set(el, t);
                el.addEventListener("load", () => {
                    let blank = false;
                    try {
                        blank = el.contentWindow.location.href === "about:blank";
                    } catch (e) { /* the add-on's page loaded */ }
                    if (blank) {
                        blocks = true;
                        block(t);
                    } else if (t.blocked) {
                        t.blocked = false;
                        call("overlay", [t.id, null]).catch(() => {});
                    }
                });
            }
            t.url = url;
            t.last = "";
            // The page has blocked one already: so it will this.
            if (blocks) block(t);
        };
        Object.defineProperty(HTMLIFrameElement.prototype, "src", {
            ...frameSrc,
            set(v) {
                frameSrc.set.call(this, v);
                noted(this, String(v));
            },
        });
        const setAttr = Element.prototype.setAttribute;
        Element.prototype.setAttribute = function (name, value) {
            const r = setAttr.call(this, name, value);
            if (this instanceof HTMLIFrameElement && String(name).toLowerCase() === "src") noted(this, String(value));
            return r;
        };
        // Focusing the frame gives its page the keyboard.
        HTMLIFrameElement.prototype.focus = function (...args) {
            const t = tracked.get(this);
            if (t && t.blocked) call("overlay.focus", [t.id]).catch(() => {});
            return focus.apply(this, args);
        };
        document.addEventListener("securitypolicyviolation", (ev) => {
            if (String(ev.blockedURI).startsWith(base)) blocks = true;
        }, true);
    }
    // The browser sees only the top frame load; a frame within tells
    // it, for webNavigation.
    if (window !== window.top && perms.has("webNavigation")) {
        document.addEventListener("DOMContentLoaded", () => { ready.then(() => post("nav", ["dom"])).catch(() => {}); });
        window.addEventListener("load", () => { ready.then(() => post("nav", ["load"])).catch(() => {}); });
    }
}

function call(n, args) {
    return ready.then(() => post(n, args)).then((raw) => {
        // The browser let the call go unanswered: its page is going.
        if (typeof raw !== "string") throw new Error("The add-on's connection to the browser closed");
        const r = JSONparse(raw);
        if ("e" in r) throw new Error(r.e);
        return r.r;
    });
}

function report(e) {
    const s = e && e.stack ? String(e) + "\n" + e.stack : String(e);
    post("log", ["error", s]).catch(() => {});
}

let lastError = null;

// A function that returns a promise, or calls a callback given as its
// last argument instead, with runtime.lastError set on failure.
function fn(name, pre) {
    return function (...args) {
        let cb = null;
        if (args.length && typeof args[args.length - 1] === "function") cb = args.pop();
        let p;
        try {
            p = call(name, pre ? pre(args) : args);
        } catch (e) {
            p = Promise.reject(e);
        }
        if (!cb) return p;
        p.then((r) => {
            try { cb(r); } catch (e) { report(e); }
        }, (e) => {
            lastError = { message: e.message };
            try { cb(); } catch (e2) { report(e2); } finally { lastError = null; }
        });
    };
}

function unsupported(name) {
    return function (...args) {
        const p = call("unsupported", [name]);
        if (args.length && typeof args[args.length - 1] === "function") {
            const cb = args.pop();
            p.catch((e) => {
                lastError = { message: e.message };
                try { cb(); } catch (e2) { report(e2); } finally { lastError = null; }
            });
            return;
        }
        return p;
    };
}

const events = Object.create(null);
class Ev {
    constructor(name, note) { this._l = []; this._name = name; this._note = note; }
    addListener(f) {
        if (typeof f !== "function") throw new TypeError("listener is not a function");
        if (this._note) post("unsupported-listener", [this._name]).catch(() => {});
        if (!this._l.includes(f)) this._l.push(f);
    }
    removeListener(f) { const i = this._l.indexOf(f); if (i >= 0) this._l.splice(i, 1); }
    hasListener(f) { return this._l.includes(f); }
    hasListeners() { return this._l.length > 0; }
    _fire(args) {
        for (const f of this._l.slice()) {
            try { f(...args); } catch (e) { report(e); }
        }
    }
}
function ev(name, note) {
    return events[name] || (events[name] = new Ev(name, note));
}

// ---- ports ----

const ports = new Map();
class Port {
    constructor(id, name, sender) {
        this._id = id;
        this.name = name;
        if (sender) this.sender = sender;
        this.error = null;
        this._closed = false;
        this.onMessage = new Ev("Port.onMessage");
        this.onDisconnect = new Ev("Port.onDisconnect");
        ports.set(id, this);
    }
    postMessage(m) {
        if (this._closed) throw new Error("Attempt to postMessage on disconnected port");
        call("port.post", [this._id, m === undefined ? null : m]).catch(() => {});
    }
    disconnect() {
        if (this._closed) return;
        this._closed = true;
        ports.delete(this._id);
        call("port.disconnect", [this._id]).catch(() => {});
    }
}
function newPortId() { return frame + "." + (++portSerial); }

function connect(kind, target, info) {
    const id = newPortId();
    const name = (info && info.name) || "";
    const port = new Port(id, name, null);
    call(kind, [id, target, info || {}]).catch((e) => portGone(id, e.message));
    return port;
}

function portGone(id, error) {
    const p = ports.get(id);
    if (!p) return;
    ports.delete(id);
    p._closed = true;
    if (error) p.error = { message: error };
    lastError = p.error;
    try { p.onDisconnect._fire([p]); } finally { lastError = null; }
}

// ---- events from the browser ----

// A relative address an add-on page gives, from that page.
function fromPage(p) {
    if (typeof p !== "string" || /^[a-z][a-z0-9+.-]*:/i.test(p)) return p;
    try {
        return new URL(p, location.href).href;
    } catch (e) {
        return p;
    }
}
function withUrl(d) {
    if (typeof d.url === "string") return Object.assign({}, d, { url: fromPage(d.url) });
    if (Array.isArray(d.url)) return Object.assign({}, d, { url: d.url.map(fromPage) });
    return d;
}
// Style sheets scripting.insertCSS put in this document, by text.
const sheets = new Map();
function dispatch(e) {
    switch (e.t) {
    case "event": {
        const x = events[e.n];
        if (e.n === "menus.onClicked" && menuClicks.has(e.a[0].menuItemId)) {
            try { menuClicks.get(e.a[0].menuItemId)(...e.a); } catch (err) { report(err); }
        }
        if (x) x._fire(e.a);
        break;
    }
    case "message": {
        let done = false, later = false;
        const respond = (kind, v) => {
            if (done) return;
            done = true;
            post("runtime.reply", [e.id, kind, v === undefined ? null : v]).catch(() => {});
        };
        const sendResponse = (v) => respond(true, v);
        const l = events["runtime.onMessage"];
        for (const f of l ? l._l.slice() : []) {
            let r;
            try { r = f(e.m, e.s, sendResponse); } catch (err) { report(err); continue; }
            if (r === true) later = true;
            else if (r && typeof r.then === "function") {
                later = true;
                r.then(sendResponse, (err) => respond("error", String((err && err.message) || err)));
            }
        }
        if (!done && !later) respond(false);
        break;
    }
    case "connect": {
        const p = new Port(e.port, e.name, e.s);
        const l = events["runtime.onConnect"];
        const any = !!(l && l._l.length);
        if (any) l._fire([p]);
        else ports.delete(e.port);
        post("port.accept", [e.port, any]).catch(() => {});
        break;
    }
    case "portMessage": {
        const p = ports.get(e.port);
        if (p) p.onMessage._fire([e.m, p]);
        break;
    }
    case "views":
        views = e.list;
        break;
    case "open":
        // Only the background page is asked, for the add-on's own pages.
        if (cfg.background && e.url.startsWith(location.origin + "/")) windowOpen(e.url, e.name);
        break;
    case "portDisconnect":
        portGone(e.port, e.error);
        break;
    case "css": {
        // scripting.insertCSS and removeCSS: a style element each time
        // it is inserted, the last one inserted going first.
        const list = sheets.get(e.css) || [];
        if (e.remove) {
            const el = list.pop();
            if (el) el.remove();
        } else {
            const el = document.createElement("style");
            el.textContent = e.css;
            (document.head || document.documentElement).appendChild(el);
            list.push(el);
        }
        if (list.length) sheets.set(e.css, list);
        else sheets.delete(e.css);
        post("exec.result", [e.id, true, null]).catch(() => {});
        break;
    }
    case "exec": {
        const answer = (ok, v) => post("exec.result", [e.id, ok, v === undefined ? null : v]).catch(() => {});
        try {
            Promise.resolve((0, eval)(e.code)).then((v) => answer(true, v), (err) => answer(false, String(err)));
        } catch (err) {
            answer(false, String(err));
        }
        break;
    }
    }
}

// Events wait until the page's own scripts have run, so their listeners
// are there: the add-on's pages until they load, content scripts until
// the document is parsed.
const loaded = new Promise((resolve) => {
    const isReady = () => isPage ? document.readyState === "complete" : document.readyState !== "loading";
    if (isReady()) return setTimeout(resolve, 0);
    const check = () => { if (isReady()) setTimeout(resolve, 0); };
    document.addEventListener("readystatechange", check);
    window.addEventListener("load", check);
});
let queue = loaded;
let polling = 0;
function poll(gen) {
    post("poll", []).then((raw) => {
        if (gen !== polling || typeof raw !== "string") return;
        const r = JSONparse(raw);
        // The browser forgot the frame, as it does when the page hides:
        // polling stops, and starts again if the page shows.
        if ("e" in r) return;
        const list = r.r || [];
        queue = queue.then(() => { for (const e of list) dispatch(e); });
        poll(gen);
    }, () => {});
}
ready.then(() => poll(polling), () => {});
window.addEventListener("pagehide", () => { post("bye", []).catch(() => {}); });
window.addEventListener("pageshow", (e) => {
    if (!e.persisted) return;
    // Back from the back-forward cache: the browser forgot this frame.
    ready = hello();
    polling++;
    ready.then(() => poll(polling), () => {});
});

// ---- i18n, answered here: getMessage is not async ----

function getMessage(name, subs) {
    const m = cfg.messages[String(name).toLowerCase()];
    if (!m) return "";
    if (subs === undefined || subs === null) subs = [];
    else if (!Array.isArray(subs)) subs = [subs];
    subs = subs.map(String);
    const expand = (s, named) => s.replace(named ? /\$(\$|[1-9]|[A-Za-z0-9_@]+\$)/g : /\$(\$|[1-9])/g, (all, k) => {
        if (k === "$") return "$";
        if (k.length === 1 && k >= "1" && k <= "9") return subs[k - 1] || "";
        const p = m.placeholders[k.slice(0, -1).toLowerCase()];
        return p === undefined ? all : expand(p, false);
    });
    return expand(m.message, true);
}

// ---- the namespaces ----

const getURL = (p) => base + String(p === undefined ? "" : p).replace(/^\//, "");
const manifest = cfg.manifest;

const runtime = {
    id: cfg.id,
    getURL,
    getManifest: () => JSONparse(JSONstringify(manifest)),
    get lastError() { return lastError || undefined; },
    sendMessage(...args) {
        // ([extensionId,] message [, options] [, callback])
        let cb = null;
        if (args.length && typeof args[args.length - 1] === "function") cb = args.pop();
        // Two arguments are (message, options) when the second is empty
        // or holds only options, else (extensionId, message).
        let target = null;
        const isOptions = (o) => o === undefined || o === null || (typeof o === "object" && Object.keys(o).every((k) => k === "includeTlsChannelId"));
        if (args.length >= 3 || (args.length === 2 && !isOptions(args[1]))) target = args.shift();
        if (target === cfg.id) target = null;
        const p = call("runtime.sendMessage", [target, args[0] === undefined ? null : args[0]]);
        if (!cb) return p;
        p.then((r) => { try { cb(r); } catch (e) { report(e); } }, (e) => {
            lastError = { message: e.message };
            try { cb(); } catch (e2) { report(e2); } finally { lastError = null; }
        });
    },
    onMessage: ev("runtime.onMessage"),
    connect(a, b) {
        let target = null, info = a;
        if (typeof a === "string") { target = a; info = b; }
        return connect("runtime.connect", target, info);
    },
    onConnect: ev("runtime.onConnect"),
    onMessageExternal: ev("runtime.onMessageExternal"),
    onConnectExternal: ev("runtime.onConnectExternal"),
};
const extension = {
    getURL,
    inIncognitoContext: false,
    get lastError() { return lastError || undefined; },
};
const i18n = {
    getMessage,
    getUILanguage: () => cfg.lang.replace("_", "-"),
    getAcceptLanguages: fn("i18n.getAcceptLanguages"),
    detectLanguage: fn("i18n.detectLanguage"),
};

function storageArea(name) {
    return {
        get: fn("storage." + name + ".get", (a) => [a.length ? a[0] : null]),
        set: fn("storage." + name + ".set"),
        remove: fn("storage." + name + ".remove"),
        clear: fn("storage." + name + ".clear"),
        getBytesInUse: fn("storage." + name + ".getBytesInUse", (a) => [a.length ? a[0] : null]),
        onChanged: ev("storage." + name + ".onChanged"),
        setAccessLevel: fn("storage." + name + ".setAccessLevel"),
    };
}

const api = { runtime, extension, i18n };
if (perms.has("storage")) {
    api.storage = {
        local: storageArea("local"),
        sync: storageArea("sync"),
        session: storageArea("session"),
        managed: { get: fn("storage.managed.get", (a) => [a.length ? a[0] : null]), onChanged: ev("storage.managed.onChanged") },
        onChanged: ev("storage.onChanged"),
    };
}

const menuClicks = new Map();
if (isPage) {
    Object.assign(runtime, {
        getBrowserInfo: fn("runtime.getBrowserInfo"),
        getPlatformInfo: fn("runtime.getPlatformInfo"),
        openOptionsPage: fn("runtime.openOptionsPage"),
        setUninstallURL: fn("runtime.setUninstallURL"),
        reload: fn("runtime.reload"),
        requestUpdateCheck: fn("runtime.requestUpdateCheck"),
        getContexts: unsupported("runtime.getContexts"),
        onInstalled: ev("runtime.onInstalled"),
        onStartup: ev("runtime.onStartup"),
        onSuspend: ev("runtime.onSuspend"),
        onSuspendCanceled: ev("runtime.onSuspendCanceled"),
        onUpdateAvailable: ev("runtime.onUpdateAvailable"),
        onRestartRequired: ev("runtime.onRestartRequired"),
        onPerformanceWarning: ev("runtime.onPerformanceWarning"),
        PlatformOs: { MAC: "mac", WIN: "win", ANDROID: "android", CROS: "cros", LINUX: "linux", OPENBSD: "openbsd" },
    });
    if (perms.has("nativeMessaging")) {
        runtime.connectNative = (name) => connect("runtime.connectNative", name, { name: name });
        runtime.sendNativeMessage = fn("runtime.sendNativeMessage");
    }
    // The add-on's pages share a web process, and each window is named,
    // so the others are found by name; only same-origin ones count.
    const windowNamed = (n) => {
        if (n === cfg.name) return window;
        let w = null;
        try {
            w = windowOpen("", n);
            if (!w || w.location.origin !== location.origin) return null;
        } catch (e) {
            return null;
        }
        return w;
    };
    const backgroundPage = () => {
        if (cfg.background) return window;
        return cfg.bgName ? windowNamed(cfg.bgName) : null;
    };
    runtime.getBackgroundPage = function (cb) {
        const w = backgroundPage();
        const p = w ? Promise.resolve(w) : Promise.reject(new Error("The add-on has no background page"));
        if (typeof cb === "function") {
            p.then((x) => cb(x), (e) => { lastError = { message: e.message }; try { cb(null); } finally { lastError = null; } });
            return;
        }
        return p;
    };
    Object.assign(extension, {
        getBackgroundPage: backgroundPage,
        getViews: (q) => {
            q = q || {};
            const list = [];
            for (const v of views) {
                if (q.type && q.type !== v.t) continue;
                if (q.tabId !== undefined && q.tabId !== v.tab) continue;
                if (q.windowId !== undefined && q.windowId !== -2 && q.windowId !== 1) continue;
                const w = windowNamed(v.n);
                if (w && !list.includes(w)) list.push(w);
            }
            return list;
        },
        isAllowedIncognitoAccess: fn("extension.isAllowedIncognitoAccess"),
        isAllowedFileSchemeAccess: fn("extension.isAllowedFileSchemeAccess"),
        setUpdateUrlData: () => {},
    });

    api.tabs = {
        TAB_ID_NONE: -1,
        query: fn("tabs.query", (a) => [a[0] || {}]),
        get: fn("tabs.get"),
        getCurrent: fn("tabs.getCurrent"),
        create: fn("tabs.create", (a) => [withUrl(a[0] || {})]),
        update: fn("tabs.update", (a) => (typeof a[0] === "object" && a[0] !== null ? [null, withUrl(a[0])] : [a[0], withUrl(a[1] || {})])),
        remove: fn("tabs.remove"),
        reload: fn("tabs.reload", (a) => (typeof a[0] === "object" && a[0] !== null ? [null, a[0]] : [a[0] === undefined ? null : a[0], a[1] || {}])),
        duplicate: fn("tabs.duplicate"),
        executeScript: fn("tabs.executeScript", (a) => (typeof a[0] === "object" && a[0] !== null ? [null, a[0]] : [a[0] === undefined ? null : a[0], a[1] || {}])),
        insertCSS: fn("tabs.insertCSS", (a) => (typeof a[0] === "object" && a[0] !== null ? [null, a[0]] : [a[0] === undefined ? null : a[0], a[1] || {}])),
        removeCSS: fn("tabs.removeCSS", (a) => (typeof a[0] === "object" && a[0] !== null ? [null, a[0]] : [a[0] === undefined ? null : a[0], a[1] || {}])),
        sendMessage: fn("tabs.sendMessage", (a) => [a[0], a[1] === undefined ? null : a[1], a[2] || {}]),
        connect: (tabId, info) => connect("tabs.connect", tabId, info),
        getZoom: fn("tabs.getZoom", (a) => [a[0] === undefined ? null : a[0]]),
        setZoom: fn("tabs.setZoom", (a) => (a.length < 2 ? [null, a[0]] : a)),
        getZoomSettings: fn("tabs.getZoomSettings", (a) => [a[0] === undefined ? null : a[0]]),
        detectLanguage: fn("tabs.detectLanguage"),
        highlight: fn("tabs.highlight"),
        move: unsupported("tabs.move"),
        discard: unsupported("tabs.discard"),
        captureVisibleTab: unsupported("tabs.captureVisibleTab"),
        captureTab: unsupported("tabs.captureTab"),
        onCreated: ev("tabs.onCreated"),
        onUpdated: ev("tabs.onUpdated"),
        onActivated: ev("tabs.onActivated"),
        onRemoved: ev("tabs.onRemoved"),
        onReplaced: ev("tabs.onReplaced"),
        onMoved: ev("tabs.onMoved"),
        onHighlighted: ev("tabs.onHighlighted"),
        onAttached: ev("tabs.onAttached"),
        onDetached: ev("tabs.onDetached"),
        onZoomChange: ev("tabs.onZoomChange"),
    };
    api.windows = {
        WINDOW_ID_NONE: -1,
        WINDOW_ID_CURRENT: -2,
        get: fn("windows.get"),
        getCurrent: fn("windows.getCurrent"),
        getLastFocused: fn("windows.getLastFocused"),
        getAll: fn("windows.getAll"),
        create: fn("windows.create", (a) => [withUrl(a[0] || {})]),
        update: fn("windows.update"),
        remove: unsupported("windows.remove"),
        onCreated: ev("windows.onCreated"),
        onRemoved: ev("windows.onRemoved"),
        onFocusChanged: ev("windows.onFocusChanged"),
    };
    api.permissions = {
        contains: fn("permissions.contains"),
        getAll: fn("permissions.getAll"),
        request: fn("permissions.request"),
        remove: fn("permissions.remove"),
        onAdded: ev("permissions.onAdded"),
        onRemoved: ev("permissions.onRemoved"),
    };
    api.commands = {
        getAll: fn("commands.getAll"),
        update: unsupported("commands.update"),
        reset: unsupported("commands.reset"),
        onCommand: ev("commands.onCommand"),
        onChanged: ev("commands.onChanged"),
    };
    if (manifest.browser_action || manifest.action) {
        const action = {};
        for (const f of ["setIcon", "setTitle", "getTitle", "setPopup", "getPopup", "setBadgeText", "getBadgeText",
            "setBadgeBackgroundColor", "getBadgeBackgroundColor", "setBadgeTextColor", "getBadgeTextColor",
            "enable", "disable", "isEnabled", "openPopup", "getUserSettings"]) action[f] = fn("browserAction." + f);
        // Paths are from the calling page, as Firefox takes them.
        action.setIcon = fn("browserAction.setIcon", (a) => {
            const d = Object.assign({}, a[0]);
            if (typeof d.path === "string") d.path = fromPage(d.path);
            else if (d.path && typeof d.path === "object") d.path = Object.fromEntries(Object.entries(d.path).map(([k, v]) => [k, fromPage(v)]));
            return [d];
        });
        action.setPopup = fn("browserAction.setPopup", (a) => [Object.assign({}, a[0], a[0] && typeof a[0].popup === "string" && a[0].popup ? { popup: fromPage(a[0].popup) } : {})]);
        action.onClicked = ev("browserAction.onClicked");
        if (manifest.browser_action) api.browserAction = action;
        if (manifest.action || cfg.mv3) api.action = action;
    }
    if (manifest.page_action) {
        const pa = {};
        for (const f of ["show", "hide", "isShown", "setIcon", "setTitle", "getTitle", "setPopup", "getPopup", "openPopup"]) pa[f] = unsupported("pageAction." + f);
        pa.onClicked = ev("pageAction.onClicked");
        api.pageAction = pa;
    }
    if (perms.has("alarms")) {
        api.alarms = {
            create: fn("alarms.create", (a) => (typeof a[0] === "string" ? a : ["", a[0] || {}])),
            get: fn("alarms.get", (a) => [a[0] === undefined ? "" : a[0]]),
            getAll: fn("alarms.getAll"),
            clear: fn("alarms.clear", (a) => [a[0] === undefined ? "" : a[0]]),
            clearAll: fn("alarms.clearAll"),
            onAlarm: ev("alarms.onAlarm"),
        };
    }
    if (perms.has("menus") || perms.has("contextMenus")) {
        const menus = {
            ContextType: { ALL: "all", PAGE: "page", FRAME: "frame", SELECTION: "selection", LINK: "link", EDITABLE: "editable", IMAGE: "image", VIDEO: "video", AUDIO: "audio", BROWSER_ACTION: "browser_action", PAGE_ACTION: "page_action", TAB: "tab" },
            ItemType: { NORMAL: "normal", CHECKBOX: "checkbox", RADIO: "radio", SEPARATOR: "separator" },
            ACTION_MENU_TOP_LEVEL_LIMIT: 6,
            create(props, cb) {
                props = Object.assign({}, props);
                if (props.id === undefined) props.id = "waystep-" + frame + "-" + (++portSerial);
                if (typeof props.onclick === "function") menuClicks.set(props.id, props.onclick);
                delete props.onclick;
                const p = call("menus.create", [props]);
                p.then(() => { if (cb) cb(); }, (e) => {
                    if (!cb) return report(e);
                    lastError = { message: e.message };
                    try { cb(); } finally { lastError = null; }
                });
                return props.id;
            },
            update: fn("menus.update", (a) => {
                const props = Object.assign({}, a[1]);
                if (typeof props.onclick === "function") menuClicks.set(a[0], props.onclick);
                delete props.onclick;
                return [a[0], props];
            }),
            remove: fn("menus.remove", (a) => { menuClicks.delete(a[0]); return a; }),
            removeAll: fn("menus.removeAll", (a) => { menuClicks.clear(); return a; }),
            refresh: fn("menus.refresh"),
            getTargetElement: () => null,
            overrideContext: () => {},
            onClicked: ev("menus.onClicked"),
            onShown: ev("menus.onShown"),
            onHidden: ev("menus.onHidden"),
        };
        if (perms.has("menus")) api.menus = menus;
        if (perms.has("contextMenus")) api.contextMenus = menus;
    }
    if (perms.has("notifications")) {
        api.notifications = {
            create: fn("notifications.create", (a) => (typeof a[0] === "string" ? a : ["", a[0] || {}])),
            update: fn("notifications.update"),
            clear: fn("notifications.clear"),
            getAll: fn("notifications.getAll"),
            getPermissionLevel: fn("notifications.getPermissionLevel"),
            onClicked: ev("notifications.onClicked"),
            onClosed: ev("notifications.onClosed"),
            onButtonClicked: ev("notifications.onButtonClicked"),
            onShown: ev("notifications.onShown"),
        };
    }
    if (perms.has("cookies")) {
        api.cookies = {
            get: fn("cookies.get"),
            getAll: fn("cookies.getAll", (a) => [a[0] || {}]),
            set: fn("cookies.set"),
            remove: fn("cookies.remove"),
            getAllCookieStores: fn("cookies.getAllCookieStores"),
            onChanged: ev("cookies.onChanged"),
        };
    }
    if (perms.has("webNavigation")) {
        api.webNavigation = {
            getFrame: fn("webNavigation.getFrame"),
            getAllFrames: fn("webNavigation.getAllFrames"),
        };
        for (const e of ["onBeforeNavigate", "onCommitted", "onDOMContentLoaded", "onCompleted", "onErrorOccurred"]) api.webNavigation[e] = ev("webNavigation." + e);
        for (const e of ["onCreatedNavigationTarget", "onHistoryStateUpdated", "onReferenceFragmentUpdated", "onTabReplaced"]) api.webNavigation[e] = ev("webNavigation." + e, true);
    }
    if (perms.has("idle")) {
        api.idle = {
            queryState: fn("idle.queryState"),
            setDetectionInterval: fn("idle.setDetectionInterval"),
            getAutoLockDelay: fn("idle.getAutoLockDelay"),
            onStateChanged: ev("idle.onStateChanged"),
        };
    }
    if (perms.has("privacy")) {
        const setting = (name) => ({
            get: fn("privacy.get", (a) => [name, a[0] || {}]),
            set: fn("privacy.set", (a) => [name, a[0] || {}]),
            clear: fn("privacy.clear", (a) => [name, a[0] || {}]),
            onChange: ev("privacy." + name + ".onChange"),
        });
        const group = (g, names) => Object.fromEntries(names.map((n) => [n, setting(g + "." + n)]));
        api.privacy = {
            network: group("network", ["networkPredictionEnabled", "peerConnectionEnabled", "webRTCIPHandlingPolicy", "httpsOnlyMode", "globalPrivacyControl"]),
            services: group("services", ["passwordSavingEnabled", "autofillAddressEnabled", "autofillCreditCardEnabled", "autofillEnabled"]),
            websites: group("websites", ["thirdPartyCookiesAllowed", "hyperlinkAuditingEnabled", "referrersEnabled", "resistFingerprinting", "firstPartyIsolate", "protectedContentEnabled", "trackingProtectionMode", "cookieConfig"]),
        };
    }
    // getSelf and uninstallSelf need no permission.
    api.management = {
        getSelf: fn("management.getSelf"),
        uninstallSelf: unsupported("management.uninstallSelf"),
    };
    if (perms.has("management")) {
        Object.assign(api.management, {
            getAll: fn("management.getAll"),
            get: fn("management.get"),
            setEnabled: fn("management.setEnabled"),
            uninstall: unsupported("management.uninstall"),
            getPermissionWarningsByManifest: fn("management.getPermissionWarningsByManifest"),
            onInstalled: ev("management.onInstalled"),
            onUninstalled: ev("management.onUninstalled"),
            onEnabled: ev("management.onEnabled"),
            onDisabled: ev("management.onDisabled"),
        });
    }
    if (perms.has("webRequest")) {
        api.webRequest = { handlerBehaviorChanged: fn("webRequest.handlerBehaviorChanged"), filterResponseData: unsupported("webRequest.filterResponseData"), getSecurityInfo: unsupported("webRequest.getSecurityInfo"), MAX_HANDLER_BEHAVIOR_CHANGED_CALLS_PER_10_MINUTES: 20 };
        // Firefox's enums, keyed as it keys them: each value upper-cased.
        const enums = {
            ResourceType: ["main_frame", "sub_frame", "stylesheet", "script", "image", "object", "xmlhttprequest", "xslt", "ping", "beacon", "xml_dtd", "font", "media", "websocket", "csp_report", "imageset", "web_manifest", "speculative", "json", "other"],
            OnBeforeRequestOptions: ["blocking", "requestBody"],
            OnBeforeSendHeadersOptions: ["requestHeaders", "blocking"],
            OnSendHeadersOptions: ["requestHeaders"],
            OnHeadersReceivedOptions: ["blocking", "responseHeaders"],
            OnAuthRequiredOptions: ["responseHeaders", "blocking", "asyncBlocking"],
            OnResponseStartedOptions: ["responseHeaders"],
            OnBeforeRedirectOptions: ["responseHeaders"],
            OnCompletedOptions: ["responseHeaders"],
        };
        for (const [name, values] of Object.entries(enums)) api.webRequest[name] = Object.fromEntries(values.map(v => [v.toUpperCase(), v]));
        for (const e of ["onBeforeRequest", "onBeforeSendHeaders", "onSendHeaders", "onHeadersReceived", "onAuthRequired", "onResponseStarted", "onBeforeRedirect", "onCompleted", "onErrorOccurred"]) api.webRequest[e] = ev("webRequest." + e, true);
    }
    if (perms.has("declarativeNetRequest") || perms.has("declarativeNetRequestWithHostAccess")) {
        const dnr = { MAX_NUMBER_OF_DYNAMIC_RULES: 5000, MAX_NUMBER_OF_SESSION_RULES: 5000, GUARANTEED_MINIMUM_STATIC_RULES: 30000, MAX_NUMBER_OF_ENABLED_STATIC_RULESETS: 50, DYNAMIC_RULESET_ID: "_dynamic", SESSION_RULESET_ID: "_session" };
        for (const f of ["updateDynamicRules", "getDynamicRules", "updateSessionRules", "getSessionRules", "updateEnabledRulesets", "getEnabledRulesets",
            "updateStaticRules", "getDisabledRuleIds", "getAvailableStaticRuleCount", "isRegexSupported", "testMatchOutcome", "setExtensionActionOptions", "getMatchedRules"]) dnr[f] = fn("declarativeNetRequest." + f);
        dnr.onRuleMatchedDebug = ev("declarativeNetRequest.onRuleMatchedDebug", true);
        api.declarativeNetRequest = dnr;
    }
    if (perms.has("scripting")) {
        api.scripting = {
            // A function goes as its source, run with its arguments.
            executeScript: fn("scripting.executeScript", (a) => {
                const d = Object.assign({}, a[0]);
                if (typeof d.func === "function") d.func = d.func.toString();
                return [d];
            }),
            insertCSS: fn("scripting.insertCSS"),
            removeCSS: fn("scripting.removeCSS"),
            getRegisteredContentScripts: fn("scripting.getRegisteredContentScripts"),
            registerContentScripts: fn("scripting.registerContentScripts"),
            unregisterContentScripts: fn("scripting.unregisterContentScripts"),
            updateContentScripts: fn("scripting.updateContentScripts"),
            ExecutionWorld: { ISOLATED: "ISOLATED", MAIN: "MAIN" },
        };
    }
    if (perms.has("downloads")) {
        api.downloads = {
            download: fn("downloads.download"),
            search: fn("downloads.search", (a) => [a[0] || {}]),
            cancel: fn("downloads.cancel"),
            erase: fn("downloads.erase", (a) => [a[0] || {}]),
            open: fn("downloads.open"),
            show: fn("downloads.show"),
            showDefaultFolder: fn("downloads.showDefaultFolder"),
            pause: unsupported("downloads.pause"),
            resume: unsupported("downloads.resume"),
            removeFile: unsupported("downloads.removeFile"),
            getFileIcon: unsupported("downloads.getFileIcon"),
            onCreated: ev("downloads.onCreated"),
            onChanged: ev("downloads.onChanged"),
            onErased: ev("downloads.onErased"),
        };
    }

    // Console messages go to the browser's log too, so failures can be
    // found.
    for (const level of ["log", "info", "warn", "error", "debug"]) {
        const orig = console[level];
        console[level] = function (...args) {
            try {
                post("log", [level, args.map((x) => {
                    if (typeof x === "string") return x;
                    if (x instanceof Error) return String(x) + (x.stack ? "\n" + x.stack : "");
                    try { return JSONstringify(x); } catch (e) { return String(x); }
                }).join(" ")]).catch(() => {});
            } catch (e) { /* not worth failing for */ }
            return orig.apply(console, args);
        };
    }
    window.addEventListener("error", (e) => post("log", ["error", (e.message || "error") + " at " + e.filename + ":" + e.lineno]).catch(() => {}));
    window.addEventListener("unhandledrejection", (e) => post("log", ["error", "Unhandled rejection: " + (e.reason && e.reason.message !== undefined ? e.reason.message + (e.reason.stack ? "\n" + e.reason.stack : "") : String(e.reason))]).catch(() => {}));
}

// An add-on that looks for something missing is told so in the log, so
// we can see what it needs.
const missing = new Set();
function watched(o, path) {
    return new Proxy(o, {
        get(target, prop, recv) {
            const v = Reflect.get(target, prop, recv);
            if (!(prop in target) && typeof prop === "string" && prop !== "then" && prop !== "toJSON" && !missing.has(path + prop)) {
                missing.add(path + prop);
                post("missing", [path + prop]).catch(() => {});
            }
            return v;
        },
    });
}
for (const k of Object.keys(api)) {
    if (api[k] && typeof api[k] === "object" && !(api[k] instanceof Ev)) api[k] = watched(api[k], k + ".");
}
const browser = watched(api, "");
Object.defineProperty(window, "browser", { value: browser, writable: true, configurable: true });
Object.defineProperty(window, "chrome", { value: browser, writable: true, configurable: true });
})
