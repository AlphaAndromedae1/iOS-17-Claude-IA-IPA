import Foundation

/// The two small scripts the app adds to claude.ai. The app relies on iOS 17's WebKit running
/// the site as-is, and does not intercept, rewrite or re-run any of claude.ai's own JavaScript
/// (that is what ran other wrappers out of memory). Both scripts only read, and what they report
/// goes to the app on the phone, nowhere else.
enum PageScripts {

    static let pageColorsMessage = "pageColors"
    static let networkMessage = "network"
    static let styleSheetMessage = "styleSheet"
    static let pageErrorMessage = "pageError"

    /// Reports JavaScript errors, files that failed to load and Content Security Policy refusals to
    /// Settings > Debug Log. Listens only; it doesn't change how errors are handled. At most 100
    /// reports per page, to keep a noisy page from flooding the log.
    static let errorReporter = #"""
    (function () {
      if (window.top !== window || window.__claudeWebErrors) return;
      window.__claudeWebErrors = true;

      var handlers = window.webkit && window.webkit.messageHandlers;
      var handler = handlers && handlers.pageError;
      if (!handler) return;

      var sent = 0;
      function send(kind, message, details, url) {
        if (sent >= 100) return;
        sent += 1;
        try {
          handler.postMessage({
            kind: kind,
            message: String(message).slice(0, 500),
            details: String(details || "").slice(0, 6000),
            url: url || "",
            page: location.host + location.pathname
          });
        } catch (e) {}
      }

      function short(url) {
        return String(url || "").split("#")[0].split("?")[0];
      }

      window.addEventListener("error", function (event) {
        var target = event.target;
        if (target && target !== window && target.nodeType === 1) {
          // A script, style sheet or image that failed to load.
          var url = target.src || target.href || "";
          if (url) send("resource", "Couldn't load " + target.nodeName.toLowerCase() + " " + short(url), "", url);
          return;
        }
        // A harmless notice browsers raise when a layout takes more than one frame to settle; not an error.
        if (/^ResizeObserver loop/i.test(event.message || "")) return;
        var where = event.filename ? short(event.filename) + ":" + event.lineno + ":" + event.colno : "";
        var stack = event.error && event.error.stack ? String(event.error.stack) : "";
        send("exception", event.message || "Script error", [where, stack].filter(Boolean).join("\n"));
      }, true);

      window.addEventListener("unhandledrejection", function (event) {
        var reason = event.reason;
        var message = reason && reason.message ? reason.message : String(reason);
        send("rejection", "Unhandled promise rejection: " + message, reason && reason.stack ? String(reason.stack) : "");
      });

      document.addEventListener("securitypolicyviolation", function (event) {
        send("csp", "Content Security Policy blocked " + (event.violatedDirective || "something"),
             "Blocked: " + short(event.blockedURI) + (event.sourceFile ? "\nSource: " + short(event.sourceFile) : ""));
      });
    })();
    """#

    /// The iOS 17.3 style fix: `Shared/style-fix.js`, preceded
    /// by `styleFixHost`, which connects it to the app. Nil if the file is missing from the app.
    static let styleFix: String? = {
        guard let url = Bundle.main.url(forResource: "style-fix", withExtension: "js"),
              let core = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return styleFixHost + "\n" + core
    }()

    /// Gives `style-fix.js` the app's side: downloading a style sheet the page can't read (see
    /// `StyleSheetFetcher`), and the progress reports that go to the debug log.
    static let styleFixHost = #"""
    (function () {
      var handlers = window.webkit && window.webkit.messageHandlers;
      var native = handlers && handlers.styleSheet;
      window.__claudeStyleFixHost = {
        fetchText: function (url) {
          if (!native) return Promise.reject(new Error("The app isn't listening"));
          return native.postMessage({ url: url, userAgent: navigator.userAgent });
        },
        report: function (message) {
          if (native) native.postMessage(message);
        }
      };
    })();
    """#

    /// Tells the Privacy Report which servers the page loads things from: host names and counts
    /// only, never full addresses or content. It reads the browser's own Resource Timing records,
    /// so it doesn't wrap or slow down any of the page's requests. Blocked requests aren't in those
    /// records; the app learns about them from WebKit directly.
    static let networkObserver = #"""
    (function () {
      if (window.top !== window || window.__claudeWebNetwork) return;
      window.__claudeWebNetwork = true;

      var handlers = window.webkit && window.webkit.messageHandlers;
      var handler = handlers && handlers.network;
      if (!handler || typeof PerformanceObserver !== "function") return;

      var pending = {};
      var timer = null;

      function flush() {
        timer = null;
        var batch = {};
        for (var host in pending) {
          batch[host] = { n: pending[host].n, t: Object.keys(pending[host].t) };
        }
        pending = {};
        try { handler.postMessage(batch); } catch (e) {}
      }

      function note(entries) {
        var added = false;
        for (var i = 0; i < entries.length; i++) {
          var host = "";
          try { host = new URL(entries[i].name).hostname; } catch (e) {}
          if (!host) continue;
          var item = pending[host] || (pending[host] = { n: 0, t: {} });
          item.n += 1;
          if (entries[i].initiatorType) item.t[entries[i].initiatorType] = true;
          added = true;
        }
        // One message a second at most, however busy the page is.
        if (added && timer === null) timer = setTimeout(flush, 1000);
      }

      try {
        new PerformanceObserver(function (list) { note(list.getEntries()); })
          .observe({ type: "resource", buffered: true });
      } catch (e) {}
    })();
    """#

    /// Reports the colour painted at the top and bottom edges of the page, so the native
    /// strips behind the status bar and the home indicator can match it.
    static let pageColors = #"""
    (function () {
      if (window.top !== window || window.__claudeWebPageColors) return;
      window.__claudeWebPageColors = true;

      var handlers = window.webkit && window.webkit.messageHandlers;
      var handler = handlers && handlers.pageColors;
      if (!handler) return;

      var canvas = document.createElement("canvas");
      canvas.width = canvas.height = 1;
      var ctx = canvas.getContext("2d", { willReadFrequently: true });
      if (!ctx) return;

      // Any CSS colour (rgb, hsl, oklch, ...) to [r, g, b]; null unless fully opaque.
      function toRGB(css) {
        if (!css || css === "transparent" || css === "rgba(0, 0, 0, 0)") return null;
        ctx.clearRect(0, 0, 1, 1);
        ctx.fillStyle = "rgba(0, 0, 0, 0)";
        ctx.fillStyle = css;
        ctx.fillRect(0, 0, 1, 1);
        var d = ctx.getImageData(0, 0, 1, 1).data;
        return d[3] > 250 ? [d[0], d[1], d[2]] : null;
      }

      // Background of what is painted at (x, y): the nearest opaque ancestor.
      function colorAt(x, y) {
        for (var el = document.elementFromPoint(x, y); el && el.nodeType === 1; el = el.parentElement) {
          var c = toRGB(getComputedStyle(el).backgroundColor);
          if (c) return c;
        }
        return null;
      }

      var last = "";
      var timer = null;

      function report() {
        timer = null;
        if (document.visibilityState === "hidden" || !document.body) return;
        var h = window.innerHeight;
        if (!window.innerWidth || !h) return;
        var page = toRGB(getComputedStyle(document.body).backgroundColor) ||
                   toRGB(getComputedStyle(document.documentElement).backgroundColor);
        var t = colorAt(1, 1), b = colorAt(1, h - 2);
        var top = t || page || b, bottom = b || page || t;
        if (!top || !bottom) return;
        var key = top.join(",") + "|" + bottom.join(",");
        if (key === last) return;
        last = key;
        handler.postMessage({ top: top, bottom: bottom });
      }

      function schedule() {
        if (timer === null) timer = setTimeout(report, 200);
      }

      var watch = { attributes: true, attributeFilter: ["class", "style", "data-theme", "data-mode"] };
      new MutationObserver(schedule).observe(document.documentElement, watch);
      if (document.body) new MutationObserver(schedule).observe(document.body, watch);
      if (window.matchMedia) {
        var dark = window.matchMedia("(prefers-color-scheme: dark)");
        if (dark.addEventListener) dark.addEventListener("change", schedule);
      }
      window.addEventListener("resize", schedule);
      window.addEventListener("pageshow", schedule);
      window.addEventListener("popstate", schedule);
      document.addEventListener("visibilitychange", schedule);
      // Moving around the app (opening a chat, the sidebar, settings) follows a tap and doesn't
      // reload the document, so look again shortly after each tap rather than polling on a timer.
      document.addEventListener("click", function () { setTimeout(schedule, 400); },
                                { capture: true, passive: true });
      // The app paints in stages after the document itself has loaded.
      [0, 600, 1500, 4000].forEach(function (ms) { setTimeout(schedule, ms); });
    })();
    """#

    /// Settings > Measure the Page: counts what the page does for 30 seconds. Installed at document start
    /// only on the reload that starts a measurement, so it also sees the page's own setup. Nothing is kept
    /// on later loads.
    static let pageProbe = #"""
    (function cwpInstall() {
      if (window.__claudeWebProbe) return;

      // Saved before anything is wrapped, so the probe's own timers, frames and observers aren't counted.
      var nativeSetInterval = window.setInterval.bind(window);
      var nativeClearInterval = window.clearInterval.bind(window);
      var nativeRaf = window.requestAnimationFrame ? window.requestAnimationFrame.bind(window) : null;
      var nativeAddEventListener = EventTarget.prototype.addEventListener;
      var NativeMutationObserver = window.MutationObserver;
      var listenerWrappers = new WeakMap();

      var active = false, startedAt = 0, startRunning = {}, startPage = "", startSnapshot = "", startQuiet = 0;
      var counts = {}, requestPaths = {}, eventTypes = {}, busy = {}, messages = [];
      var resources = {}, resourceNames = {}, resourceList = [], resourceBytes = 0, resourceCached = 0;
      var domTypes = {}, domAttrs = {}, domTargets = {}, samples = [], nodeSamples = [];
      var longTasks = 0, longTaskMs = 0, longtaskSupported = false;
      var undo = [];
      var childTime = 0;
      var lagTimer = null, lastTick = 0, ticks = 0, lateMs = 0, stalls = [], frameGaps = [], lates = [];
      var headAdded = {}, headRemoved = {}, headSites = {};
      var timeline = {};
      // The window has three phases: before the pause, paused (the page's running animations are paused), and after.
      var PHASES = ["before", "paused", "after"];
      var phase = "before", pausedAnims = [], pausedNames = {}, repauses = 0, pauseInfo = null;
      var lateBy = {}, timeBy = {}, frameBy = {}, flushBy = {};
      // When the last resource load happened, whether or not the window is open.
      var lastLoadAt = performance.now();

      function now() { return performance.now(); }
      function bump(map, key, n) { map[key] = (map[key] || 0) + (n === undefined ? 1 : n); }
      function count(key, n) { if (active) bump(counts, key, n); }
      function countPath(map, key) { if (active) bump(map, key); }
      // One row per second of the window, so bursts of activity can be lined up against each other.
      function tl(key, n) {
        if (!active) return;
        var second = Math.floor((now() - startedAt) / 1000);
        bump(timeline[second] || (timeline[second] = {}), key, n);
      }
      function spend(where, ms) {
        var b = busy[where] || (busy[where] = { ms: 0, n: 0 });
        b.ms += ms;
        b.n += 1;
        tl("callback ms", ms);
      }
      function pathOf(input) {
        var raw = typeof input === "string" ? input : (input && input.url) || String(input || "");
        try {
          var u = new URL(raw, location.href);
          return u.host + redact(u.pathname, u.host === ASSETS_HOST);
        } catch (e) { return "unreadable"; }
      }
      function hostOf(url) {
        try { return new URL(url || "about:blank", location.href).host || "about:blank"; } catch (e) { return "unreadable"; }
      }
      function label(el) {
        var name = el.tagName ? el.tagName.toLowerCase() : "node";
        var cls = typeof el.className === "string" ? el.className.trim().split(/\s+/)[0] : "";
        return redact(el.id ? name + "#" + el.id : name + (cls ? "." + cls : ""), true).slice(0, 60);
      }
      // Ids are shortened. A run of letters, digits and hyphens counts as an id, unless keepHyphens is set: then only
      // runs of 20 or more letters and digits do, so Claude's bundle names (public file names) stay readable.
      var ASSETS_HOST = "assets-proxy.anthropic.com";
      function redact(text, keepHyphens) {
        var s = String(text).replace(/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/gi, "{uuid}");
        return keepHyphens ? s.replace(/[A-Za-z0-9_]{20,}/g, "{id}") : s.replace(/[A-Za-z0-9_-]{16,}/g, "{id}");
      }
      // The last part of a file's address. Code and style files are named in full; other names are shortened.
      function fileOf(url, code) {
        var last = String(url || "").split(/[?#]/)[0].split("/").pop() || "";
        return redact(last, !!code).slice(0, 60) || "(no name)";
      }
      // How many names appear more than once, so a retry loop shows apart from loads that happen once each.
      function repeatedIn(map) {
        return Object.keys(map).filter(function (k) { return map[k] > 1; }).length;
      }
      // What a node in <head> is: its tag, its rel, type or name, and its file. The style fix's own copies are named as such.
      function headNodeName(node) {
        if (node.nodeType === 3) return "text";
        if (node.nodeType === 8) return "comment";
        if (node.nodeType !== 1) return "node type " + node.nodeType;
        var copyOf = node.getAttribute("data-claude-web-fixed");
        if (copyOf) return "style-fix copy of " + fileOf(copyOf, true);
        var detail = redact(node.getAttribute("rel") || node.getAttribute("type") || node.getAttribute("name") || "", true);
        var file = node.getAttribute("href") || node.getAttribute("src");
        return node.tagName.toLowerCase() + (detail ? " " + detail : "") + (file ? " " + fileOf(file, true) : "");
      }
      // The page's code that scheduled this call: the first stack frame outside the probe. Frames with no
      // URL (scripts injected by the app) show as "[native code]" or "<anonymous>" and are skipped.
      function cwpWhere() {
        var lines = String(new Error().stack || "").split("\n");
        for (var i = 0; i < lines.length; i++) {
          var line = lines[i].trim();
          if (!line || /^Error/.test(line) || line.indexOf("cwp") !== -1 || line.indexOf("timeCall") !== -1 || line.indexOf("<anonymous>") !== -1 ||
              line.indexOf("[native code]") !== -1) continue;
          var m = line.match(/([^\/\s(@]+):(\d+):\d+/);
          return m ? redact(m[1], true) + ":" + m[2] : redact(line.slice(0, 80), true);
        }
        return "unknown";
      }
      // The frames outside the probe that led to a call, as the browser wrote them: function, file, line, column.
      function cwpStack(depth) {
        var lines = String(new Error().stack || "").split("\n"), out = [];
        for (var i = 0; i < lines.length && out.length < depth; i++) {
          var line = lines[i].trim();
          if (!line || /^Error/.test(line) || line.indexOf("cwp") !== -1 || line.indexOf("timeCall") !== -1 || line.indexOf("<anonymous>") !== -1 ||
              line.indexOf("[native code]") !== -1) continue;
          out.push(redact(line.replace(/^at /, ""), true).slice(0, 100));
        }
        return out.length ? out.join(" < ") : "unknown";
      }
      // Time a callback spent in its own code: a callback that calls another timed callback doesn't
      // count that call's time too.
      function timeCall(where, fn, self, args) {
        var t = now(), outerChild = childTime;
        childTime = 0;
        try { return fn.apply(self, args); }
        finally {
          var total = now() - t;
          spend(where, total - childTime);
          childTime = outerChild + total;
        }
      }
      function cwpTimed(where, fn, key) {
        return function cwpCallback() {
          if (!active) return fn.apply(this, arguments);
          count(key);
          return timeCall(where, fn, this, arguments);
        };
      }
      function cwpTimedListener(where, fn) {
        return function cwpListener() {
          if (!active) return fn.apply(this, arguments);
          count("listener calls");
          return timeCall(where, fn, this, arguments);
        };
      }
      function cwpPatch(owner, name, trap) {
        if (!owner || typeof owner[name] !== "function") return;
        var original = owner[name], replacement = new Proxy(original, trap);
        owner[name] = replacement;
        undo.push(function () { if (owner[name] === replacement) owner[name] = original; });
      }
      // A plain count of calls to a method.
      function countCalls(owner, name, key) {
        cwpPatch(owner, name, { apply: function cwpCounted(t, s, args) {
          count(key);
          return Reflect.apply(t, s, args);
        } });
      }
      function cwpHandlerProperty(proto, prop, key) {
        var d = proto && Object.getOwnPropertyDescriptor(proto, prop);
        if (!d || !d.get || !d.set || !d.configurable) return;
        undo.push(function () { Object.defineProperty(proto, prop, d); });
        Object.defineProperty(proto, prop, {
          configurable: true,
          enumerable: d.enumerable,
          get: function cwpReadHandler() { return d.get.call(this); },
          set: function cwpWriteHandler(fn) {
            d.set.call(this, typeof fn === "function" ? cwpTimed(cwpWhere(), fn, key) : fn);
          }
        });
      }
      function animationKey(a) {
        var target = a.effect && a.effect.target;
        var where = target && target.tagName ? label(target) : "unknown element";
        if (a.animationName) return "animation " + a.animationName + " on " + where;
        if (a.transitionProperty) return "transition " + a.transitionProperty + " on " + where;
        return "other on " + where;
      }
      function cwpRunning() {
        var running = {};
        (document.getAnimations ? document.getAnimations() : []).forEach(function (a) {
          if (a.playState === "running") bump(running, animationKey(a));
        });
        return running;
      }
      function total(map) {
        return Object.keys(map).reduce(function (sum, k) { return sum + map[k]; }, 0);
      }
      function topMap(map, n) {
        var keys = Object.keys(map).sort(function (a, b) { return map[b] - map[a]; }).slice(0, n);
        return keys.length ? keys.map(function (k) { return k + " ×" + map[k]; }).join(", ") : "none";
      }
      // How far the page had got when the window opened: its load timings and first paint.
      function pageState() {
        var nav = performance.getEntriesByType ? performance.getEntriesByType("navigation")[0] : null;
        var paints = performance.getEntriesByType ? performance.getEntriesByType("paint") : [];
        var paint = paints.map(function (p) { return p.name + " at " + (p.startTime / 1000).toFixed(1) + " s"; }).join(", ");
        return "ready state " + document.readyState + "; DOMContentLoaded at "
          + (nav ? (nav.domContentLoadedEventEnd / 1000).toFixed(1) : "?") + " s, load event at "
          + (nav ? (nav.loadEventEnd / 1000).toFixed(1) : "?") + " s after navigation start; paint: "
          + (paint || "none reported") + ".";
      }
      // What the page's CSS can make the browser work on: rule counts, read once at the start and at the end.
      function snapshot() {
        var rules = 0, keyframes = 0, has = 0, backdrop = 0, filter = 0, willChange = 0, fixed = 0, motion = 0, unreadable = 0;
        function scan(list) {
          for (var i = 0; i < list.length; i++) {
            var rule = list[i];
            if (rule.type === 7) { keyframes += 1; continue; }
            if (rule.type !== 1) { if (rule.cssRules) scan(rule.cssRules); continue; }
            rules += 1;
            var text = rule.cssText || "";
            if (text.indexOf(":has(") !== -1) has += 1;
            if (text.indexOf("backdrop-filter") !== -1) backdrop += 1;
            else if (/[\s{;]filter:/.test(text)) filter += 1;
            if (text.indexOf("will-change") !== -1) willChange += 1;
            if (/position:\s*(fixed|sticky)/.test(text)) fixed += 1;
            if (/(animation|transition)/.test(text)) motion += 1;
          }
        }
        for (var s = 0; s < document.styleSheets.length; s++) {
          try { scan(document.styleSheets[s].cssRules); } catch (e) { unreadable += 1; }
        }
        return "elements " + document.getElementsByTagName("*").length + ", style sheets " + document.styleSheets.length
          + " (adopted " + (document.adoptedStyleSheets ? document.adoptedStyleSheets.length : 0)
          + ", unreadable " + unreadable + "), rules " + rules + " (keyframes " + keyframes + ", :has() " + has
          + ", backdrop-filter " + backdrop + ", filter " + filter + ", will-change " + willChange
          + ", fixed or sticky " + fixed + ", animation or transition " + motion + ")";
      }

      // Timers and frames. Patching the globals catches every later call, including ones made through
      // references the page saved earlier, because those still look the globals up when they run.
      cwpPatch(window, "setTimeout", { apply: function cwpTimeout(t, s, args) {
        if (typeof args[0] === "function") args[0] = cwpTimed(cwpWhere(), args[0], "setTimeout fired");
        count("setTimeout started");
        return Reflect.apply(t, s, args);
      } });
      cwpPatch(window, "setInterval", { apply: function cwpInterval(t, s, args) {
        if (typeof args[0] === "function") args[0] = cwpTimed(cwpWhere(), args[0], "setInterval fired");
        count("setInterval started");
        return Reflect.apply(t, s, args);
      } });
      cwpPatch(window, "requestAnimationFrame", { apply: function cwpFrame(t, s, args) {
        if (typeof args[0] === "function") args[0] = cwpTimed(cwpWhere(), args[0], "animation frame fired");
        count("animation frame requested");
        return Reflect.apply(t, s, args);
      } });
      cwpPatch(window, "requestIdleCallback", { apply: function cwpIdle(t, s, args) {
        if (typeof args[0] === "function") args[0] = cwpTimed(cwpWhere(), args[0], "idle callback fired");
        return Reflect.apply(t, s, args);
      } });
      countCalls(window, "clearTimeout", "timers cleared");
      countCalls(window, "clearInterval", "intervals cleared");
      countCalls(window, "matchMedia", "matchMedia calls");

      // Event listeners: every listener the page adds, timed where it was added. Scroll and touch
      // listeners are passive, so the probe never makes scrolling wait for it. A capture listener on the
      // window sees every event dispatched in the document, so each type named here is counted.
      var WINDOW_EVENTS = ["scroll", "wheel", "touchstart", "touchmove", "touchend", "pointerdown", "pointermove",
        "pointerup", "mousemove", "click", "input", "keydown", "keyup", "focusin", "focusout", "focus", "blur",
        "contextmenu", "copy", "paste", "resize", "orientationchange", "animationstart", "animationiteration",
        "animationend", "transitionrun", "transitionend", "timeupdate", "visibilitychange", "pageshow", "pagehide",
        "online", "offline", "storage", "message", "error", "unhandledrejection", "securitypolicyviolation"];
      WINDOW_EVENTS.forEach(function (type) {
        nativeAddEventListener.call(window, type, function cwpSeen(e) {
          countPath(eventTypes, type);
          if ((type === "error" || type === "unhandledrejection") && messages.length < 8) {
            var text = "";
            if (type === "unhandledrejection") text = String((e.reason && e.reason.message) || e.reason || "");
            else if (e.message) text = String(e.message);
            else if (e.target && e.target.tagName) text = "failed to load " + e.target.tagName.toLowerCase() + " " + fileOf(e.target.src || e.target.href);
            messages.push(type + ": " + text.slice(0, 120));
          }
        }, { capture: true, passive: true });
      });
      cwpPatch(EventTarget.prototype, "addEventListener", { apply: function cwpListen(t, s, args) {
        var fn = args[1];
        if (typeof fn === "function") {
          var wrapper = listenerWrappers.get(fn);
          if (!wrapper) {
            wrapper = cwpTimedListener(cwpWhere(), fn);
            listenerWrappers.set(fn, wrapper);
          }
          args[1] = wrapper;
        }
        count("listeners added");
        return Reflect.apply(t, s, args);
      } });
      cwpPatch(EventTarget.prototype, "removeEventListener", { apply: function cwpUnlisten(t, s, args) {
        if (typeof args[1] === "function" && listenerWrappers.has(args[1])) args[1] = listenerWrappers.get(args[1]);
        return Reflect.apply(t, s, args);
      } });
      cwpHandlerProperty(window.MessagePort && MessagePort.prototype, "onmessage", "port message handler calls");
      cwpHandlerProperty(window.WebSocket && WebSocket.prototype, "onmessage", "WebSocket message handler calls");
      cwpHandlerProperty(window.EventSource && EventSource.prototype, "onmessage", "EventSource message handler calls");
      cwpHandlerProperty(window.Worker && Worker.prototype, "onmessage", "Worker message handler calls");

      // Observers the page creates. The probe's own observers use the native classes.
      ["MutationObserver", "ResizeObserver", "IntersectionObserver"].forEach(function (name) {
        if (!window[name]) return;
        cwpPatch(window, name, { construct: function cwpObserver(t, args, nt) {
          if (typeof args[0] === "function") args[0] = cwpTimed(cwpWhere(), args[0], name + " callbacks");
          count(name + " created");
          return Reflect.construct(t, args, nt);
        } });
      });

      // Sockets, streams and workers: how many, and how many messages arrive.
      ["WebSocket", "EventSource", "Worker", "SharedWorker"].forEach(function (name) {
        if (!window[name]) return;
        cwpPatch(window, name, { construct: function cwpSocket(t, args, nt) {
          count(name + " opened");
          var made = Reflect.construct(t, args, nt);
          nativeAddEventListener.call(made, "message", function cwpSocketMessage(e) {
            count(name + " messages");
            if (typeof e.data === "string") count(name + " text characters", e.data.length);
          });
          return made;
        } });
      });
      if (window.WebSocket) cwpPatch(WebSocket.prototype, "send", { apply: function cwpSend(t, s, args) {
        count("WebSocket sends");
        return Reflect.apply(t, s, args);
      } });

      // Messages between scripts, stream reads, requests and storage.
      if (window.MessagePort) cwpPatch(MessagePort.prototype, "postMessage", { apply: function cwpPost(t, s, args) {
        count("messages posted between scripts");
        return Reflect.apply(t, s, args);
      } });
      if (window.ReadableStreamDefaultReader) {
        cwpPatch(ReadableStreamDefaultReader.prototype, "read", { apply: function cwpRead(t, s, args) {
          count("stream reads");
          return Reflect.apply(t, s, args);
        } });
      }
      cwpPatch(window, "fetch", { apply: function cwpFetch(t, s, args) {
        count("requests started");
        tl("requests", 1);
        countPath(requestPaths, pathOf(args[0]));
        return Reflect.apply(t, s, args);
      } });
      if (window.XMLHttpRequest) {
        cwpPatch(XMLHttpRequest.prototype, "open", { apply: function cwpOpen(t, s, args) {
          count("requests started");
          tl("requests", 1);
          countPath(requestPaths, pathOf(args[1]));
          return Reflect.apply(t, s, args);
        } });
      }
      if (window.navigator && window.Navigator) countCalls(Navigator.prototype, "sendBeacon", "beacons sent");
      if (window.Storage) {
        countCalls(Storage.prototype, "getItem", "storage reads");
        countCalls(Storage.prototype, "setItem", "storage writes");
      }
      if (window.IDBFactory) countCalls(IDBFactory.prototype, "open", "IndexedDB opens");
      if (window.CacheStorage) countCalls(CacheStorage.prototype, "open", "Cache API opens");
      if (window.WebAssembly) {
        ["compile", "instantiate", "instantiateStreaming"].forEach(function (name) {
          countCalls(WebAssembly, name, "WebAssembly " + name + " calls");
        });
      }

      // Errors and console output: the first few, and how many of each.
      ["error", "warn"].forEach(function (level) {
        cwpPatch(window.console, level, { apply: function cwpConsole(t, s, args) {
          count("console " + level + " calls");
          if (active && messages.length < 8) {
            messages.push("console." + level + ": " + Array.prototype.map.call(args, function (a) {
              return String((a && a.message) || a);
            }).join(" ").slice(0, 120));
          }
          return Reflect.apply(t, s, args);
        } });
      });

      // JSON, layout reads, canvas, WebGL, animations, CSS.
      cwpPatch(JSON, "parse", { apply: function cwpParse(t, s, args) { count("JSON parses"); return Reflect.apply(t, s, args); } });
      cwpPatch(JSON, "stringify", { apply: function cwpStringify(t, s, args) { count("JSON stringify calls"); return Reflect.apply(t, s, args); } });
      cwpPatch(window, "getComputedStyle", { apply: function cwpStyle(t, s, args) { count("getComputedStyle calls"); return Reflect.apply(t, s, args); } });
      cwpPatch(Element.prototype, "getBoundingClientRect", { apply: function cwpRect(t, s, args) { count("getBoundingClientRect calls"); return Reflect.apply(t, s, args); } });
      cwpPatch(Element.prototype, "animate", { apply: function cwpAnimate(t, s, args) { count("Web Animations created"); return Reflect.apply(t, s, args); } });
      cwpPatch(HTMLCanvasElement.prototype, "getContext", { apply: function cwpContext(t, s, args) {
        count("canvas contexts: " + args[0]);
        return Reflect.apply(t, s, args);
      } });
      if (window.CanvasRenderingContext2D) {
        ["fill", "stroke", "fillRect", "clearRect", "drawImage", "putImageData", "getImageData", "fillText", "strokeText"]
          .forEach(function (name) {
            cwpPatch(CanvasRenderingContext2D.prototype, name, { apply: function cwpDraw2D(t, s, args) {
              count("2D canvas calls");
              return Reflect.apply(t, s, args);
            } });
          });
      }
      ["WebGLRenderingContext", "WebGL2RenderingContext"].forEach(function (name) {
        if (!window[name]) return;
        ["drawArrays", "drawElements", "drawArraysInstanced", "drawElementsInstanced"].forEach(function (method) {
          cwpPatch(window[name].prototype, method, { apply: function cwpDrawGL(t, s, args) {
            count("WebGL draw calls");
            return Reflect.apply(t, s, args);
          } });
        });
      });
      cwpPatch(CSSStyleSheet.prototype, "insertRule", { apply: function cwpRule(t, s, args) {
        count("CSS rules inserted");
        return Reflect.apply(t, s, args);
      } });

      // Every change to <head>, from the page's own mutation records, so no API can hide one. Then the
      // calls that made them, for the methods that change the children of an element.
      ["appendChild", "insertBefore", "replaceChild", "removeChild"].forEach(function (method) {
        cwpPatch(Node.prototype, method, cwpHeadSite(method));
      });
      ["append", "prepend", "replaceChildren", "before", "after", "replaceWith", "remove"].forEach(function (method) {
        cwpPatch(Element.prototype, method, cwpHeadSite(method));
      });
      // Calls that change <head>: the method, and the frames that made the call.
      function cwpHeadSite(method) {
        return { apply: function cwpHeadCall(t, s, args) {
          if (active) {
            var head = document.head;
            if (head && (s === head || (s && s.parentNode === head))) countPath(headSites, method + " from " + cwpStack(4));
          }
          return Reflect.apply(t, s, args);
        } };
      }

      // What the page does to the DOM, seen by one observer that was created before any page code ran.
      var domObserver = new NativeMutationObserver(function cwpDom(list) {
        for (var i = 0; i < list.length; i++) {
          var m = list[i];
          if (m.type === "childList" && m.target === document.head) {
            if (active) {
              tl("head changes", 1);
              Array.prototype.forEach.call(m.addedNodes, function (n) { countPath(headAdded, headNodeName(n)); });
              Array.prototype.forEach.call(m.removedNodes, function (n) { countPath(headRemoved, headNodeName(n)); });
            }
          }
          if (!active) continue;
          count("DOM changes");
          tl("DOM changes", 1);
          countPath(domTypes, m.type);
          if (m.type === "attributes") countPath(domAttrs, m.attributeName);
          var el = m.target.nodeType === 1 ? m.target : m.target.parentElement;
          if (el) countPath(domTargets, label(el));
        }
      });
      domObserver.observe(document, { subtree: true, childList: true, attributes: true, characterData: true });

      // Resource loads: every one the browser times, with its name, size and duration. Entries that finished
      // before the window opened are left out, even if they are reported late.
      try {
        new PerformanceObserver(function cwpResources(list) {
          list.getEntries().forEach(function (e) {
            var type = e.initiatorType || "other";
            // Code and style loads count toward the page being idle; polling and fetches don't.
            if (!/^(fetch|xmlhttprequest|beacon|eventsource)$/.test(type)) lastLoadAt = now();
            if (!active || e.startTime < startedAt) return;
            var name = fileOf(e.name, type === "script" || type === "link" || type === "css"), bytes = e.transferSize || 0;
            countPath(resources, type);
            countPath(resourceNames, type + " " + name);
            resourceBytes += bytes;
            if (!bytes) resourceCached += 1;
            resourceList.push({ ms: e.duration, bytes: bytes, name: name, type: type });
            if (resourceList.length > 300) resourceList = resourceList.sort(function (a, b) { return b.ms - a.ms; }).slice(0, 100);
            tl("resource loads", 1);
          });
        }).observe({ type: "resource", buffered: false });
      } catch (e) {}
      try {
        if ((PerformanceObserver.supportedEntryTypes || []).indexOf("longtask") === -1) throw new Error("no longtask");
        new PerformanceObserver(function cwpLongTasks(list) {
          list.getEntries().forEach(function (e) {
            if (active) { longTasks += 1; longTaskMs += e.duration; }
          });
        }).observe({ type: "longtask", buffered: false });
        longtaskSupported = true;
      } catch (e) {}

      // A 100 ms timer on the main thread. Anything that keeps the page's thread busy (style, layout, painting,
      // parsing, garbage collection, or the page's own code) makes it fire late, so this sees all of it.
      // WebKit has no long-task records, so this stands in for them.
      function cwpTick() {
        var t = now(), gap = t - lastTick;
        lastTick = t;
        ticks += 1;
        if (!active) return;
        updatePhase(t - startedAt);
        var late = gap - 100;
        lates.push(Math.max(0, late));
        timeBy[phase] += gap;
        lateBy[phase].push(Math.max(0, late));
        if (late > 0) {
          lateMs += late;
          tl("main thread late ms", late);
          if (late >= 50) stalls.push({ at: (t - startedAt) / 1000, ms: late });
        }
        if (ticks % 50 === 0) {  // every 5 seconds
          samples.push(total(cwpRunning()));
          nodeSamples.push(document.getElementsByTagName("*").length);
        }
        if (ticks % 50 === 25) frameBurst();  // half-way between the samples, so no burst straddles a phase change
        if (ticks % 10 === 0) layoutFlush();  // once a second
      }
      // Ten frames in a row: how long the screen takes to draw each one. Idle frames take the display's
      // refresh interval; longer gaps mean the frame was slow to draw.
      function frameBurst() {
        if (!nativeRaf) return;
        var frames = 0, last = 0, at = phase;
        nativeRaf(function cwpFrames(time) {
          if (last) { frameGaps.push(time - last); frameBy[at].push(time - last); }
          last = time;
          frames += 1;
          if (frames < 10 && active) nativeRaf(cwpFrames);
        });
      }

      // Pausing the page's running animations for the middle ten seconds (10 s to 20 s) of the window, to see
      // whether they keep the page's thread busy. Only animations that are running get paused, and only those
      // get resumed. Any the page starts while paused are paused too, and counted.
      function resetPhases() {
        PHASES.forEach(function (p) { lateBy[p] = []; timeBy[p] = 0; frameBy[p] = []; flushBy[p] = []; });
        phase = "before"; pausedAnims = []; pausedNames = {}; repauses = 0; pauseInfo = null;
      }
      function runningAnimations() {
        return (document.getAnimations ? document.getAnimations() : []).filter(function (a) { return a.playState === "running"; });
      }
      // The property names an animation changes, from its keyframes. Animations that change only opacity or
      // transform can run off the main thread, so this helps read the result.
      function propsOf(a) {
        var names = {};
        try {
          a.effect.getKeyframes().forEach(function (k) {
            Object.keys(k).forEach(function (p) {
              if (["offset", "easing", "composite", "computedOffset"].indexOf(p) === -1) names[p] = true;
            });
          });
        } catch (e) {}
        return Object.keys(names).join("/") || "none";
      }
      function pauseAnimations() {
        var running = runningAnimations();
        running.forEach(function (a) {
          bump(pausedNames, animationKey(a) + " [" + propsOf(a) + "]");
          a.pause();
          pausedAnims.push(a);
        });
        pauseInfo = { count: running.length, left: runningAnimations().length };
        phase = "paused";
      }
      function sweepPaused() {
        runningAnimations().forEach(function (a) {
          a.pause();
          pausedAnims.push(a);
          repauses += 1;
        });
      }
      function releaseAnimations() {
        pausedAnims.forEach(function (a) { if (a.playState === "paused") a.play(); });
        pausedAnims = [];
      }
      function updatePhase(elapsed) {
        if (phase === "before" && elapsed >= 10000) pauseAnimations();
        else if (phase === "paused" && elapsed >= 20000) { releaseAnimations(); phase = "after"; }
        else if (phase === "paused") sweepPaused();
      }
      // Forces the browser to bring its styles and layout up to date, and times it. Idle, this takes next to
      // nothing; if something changes the styles every frame, this is the cost of working them out.
      function layoutFlush() {
        var t = now();
        void document.documentElement.offsetHeight;
        var ms = now() - t;
        flushBy[phase].push(ms);
        tl("layout flush ms", ms);
      }
      function median(list) {
        if (!list.length) return null;
        var sorted = list.slice().sort(function (a, b) { return a - b; });
        return sorted[Math.floor(sorted.length / 2)];
      }

      window.__claudeWebProbe = {
        // Milliseconds since the last resource load.
        quietFor: function cwpQuiet() { return now() - lastLoadAt; },
        begin: function cwpBegin() {
          counts = {}; requestPaths = {}; eventTypes = {}; busy = {}; messages = [];
          resources = {}; resourceNames = {}; resourceList = []; resourceBytes = 0; resourceCached = 0;
          domTypes = {}; domAttrs = {}; domTargets = {}; samples = []; nodeSamples = [];
          longTasks = 0; longTaskMs = 0;
          headAdded = {}; headRemoved = {}; headSites = {};
          lateMs = 0; stalls = []; frameGaps = []; lates = []; timeline = {};
          resetPhases();
          startPage = pageState();
          startQuiet = now() - lastLoadAt;
          startSnapshot = snapshot();
          startRunning = cwpRunning();
          startedAt = now();
          active = true;
          lastTick = startedAt; ticks = 0;
          lagTimer = nativeSetInterval(cwpTick, 100);
          return "started";
        },
        end: function cwpEnd() {
          active = false;
          if (lagTimer !== null) nativeClearInterval(lagTimer);
          // If the window ends during the pause, the page's animations go back to running now.
          releaseAnimations();
          var secs = Math.max(1, (now() - startedAt) / 1000);
          var endRunning = cwpRunning();
          var endSnapshot = snapshot();
          var jsMs = Object.keys(busy).reduce(function (sum, k) { return sum + busy[k].ms; }, 0);
          var reduced = window.matchMedia ? window.matchMedia("(prefers-reduced-motion: reduce)").matches : "unknown";
          var topBusy = Object.keys(busy).sort(function (a, b) { return busy[b].ms - busy[a].ms; }).slice(0, 8)
            .map(function (k) { return "  " + k + ": " + busy[k].ms.toFixed(1) + " ms over " + busy[k].n + " calls"; });
          var countLines = Object.keys(counts).sort().map(function (k) { return "  " + k + ": " + counts[k]; });
          var media = Array.prototype.filter.call(document.querySelectorAll("video, audio"), function (m) { return !m.paused; });
          var controller = navigator.serviceWorker && navigator.serviceWorker.controller;
          var images = {};
          Array.prototype.forEach.call(document.images, function (img) {
            var m = String(img.currentSrc || img.src || "").match(/\.(gif|webp|apng|png|jpe?g|svg)(?:[?#]|$)/i);
            bump(images, m ? m[1].toLowerCase() : "other");
          });
          var frames = {};
          Array.prototype.forEach.call(document.querySelectorAll("iframe"), function (f) { bump(frames, hostOf(f.src)); });
          var focused = document.activeElement;
          var caret = !!focused && (focused.isContentEditable || /^(INPUT|TEXTAREA)$/.test(focused.tagName));
          var smil = document.querySelectorAll("animate, animateTransform, animateMotion, set").length;
          // The timer's own lateness in this engine, the median tick, so the rest is the page's doing.
          var sortedLates = lates.slice().sort(function (a, b) { return a - b; });
          var floor = sortedLates.length ? sortedLates[Math.floor(sortedLates.length / 2)] : 0;
          var above = lates.reduce(function (sum, l) { return sum + Math.max(0, l - floor); }, 0);
          var stallList = stalls.slice().sort(function (a, b) { return b.ms - a.ms; }).slice(0, 5)
            .map(function (s) { return s.ms.toFixed(0) + " ms at " + s.at.toFixed(1) + " s"; });
          var gaps = frameGaps.slice().sort(function (a, b) { return a - b; });
          var frameLine = gaps.length
            ? gaps.length + " gaps, median " + gaps[Math.floor(gaps.length / 2)].toFixed(1) + " ms, slowest "
              + gaps[gaps.length - 1].toFixed(1) + " ms, " + gaps.filter(function (g) { return g > 34; }).length + " over 34 ms"
            : "none";
          var slowest = resourceList.slice().sort(function (a, b) { return b.ms - a.ms; }).slice(0, 5)
            .map(function (r) { return r.name + " (" + r.type + ") " + r.ms.toFixed(0) + " ms, " + (r.bytes / 1024).toFixed(1) + " KB"; });
          var seconds = Object.keys(timeline).map(Number).sort(function (a, b) { return a - b; });
          var timelineLines = seconds.map(function (s) {
            var row = timeline[s];
            return "  " + s + " s: " + Object.keys(row).sort().map(function (k) {
              return k + " " + (k.slice(-2) === "ms" ? row[k].toFixed(1) : Math.round(row[k]));
            }).join(", ");
          });
          var pausedLine = pauseInfo && phase === "after"
            ? "Animations paused from 10 s to 20 s: " + pauseInfo.count + " running when paused, " + pauseInfo.left
              + " still running just after, " + repauses + " started and paused during the pause. Kinds: " + topMap(pausedNames, 6) + "."
            : "Animations paused from 10 s to 20 s: not completed, because the window ended first.";
          var phaseLines = PHASES.map(function (p) {
            var l = lateBy[p] || [], late = l.reduce(function (s, x) { return s + x; }, 0), time = timeBy[p] || 0;
            if (!time) return "  " + p + ": not reached";
            var med = median(l), fg = median(frameBy[p] || []), fl = median(flushBy[p] || []);
            return "  " + p + " (" + (time / 1000).toFixed(1) + " s): " + late.toFixed(0) + " ms late, "
              + (100 * late / time).toFixed(1) + "% of the time; median tick " + (med === null ? 0 : med).toFixed(1)
              + " ms late; frame gap median " + (fg === null ? "none" : fg.toFixed(1) + " ms")
              + "; layout flush median " + (fl === null ? "none" : fl.toFixed(2) + " ms") + ".";
          });
          var allFlushes = [].concat.apply([], PHASES.map(function (p) { return flushBy[p] || []; }));
          var flushLine = allFlushes.length
            ? allFlushes.length + " flushes, median " + median(allFlushes).toFixed(2) + " ms, slowest "
              + Math.max.apply(null, allFlushes).toFixed(2) + " ms, " + allFlushes.filter(function (f) { return f > 16; }).length + " over 16 ms"
            : "none";
          var lines = [
            "Result for " + location.host + redact(location.pathname, false),
            "Measured " + secs.toFixed(0) + " s. Visible: " + document.visibilityState + ". Reduced motion: " + reduced + ".",
            "Page at the start: " + startPage + " The window opened " + (startedAt / 1000).toFixed(1)
              + " s after navigation start, " + (startQuiet / 1000).toFixed(1) + " s after the last resource load.",
            "Page structure at the start: " + startSnapshot + ".",
            "Page structure at the end: " + endSnapshot + ".",
            "Time spent in page callbacks: " + jsMs.toFixed(0) + " ms, " + (jsMs / (secs * 10)).toFixed(2)
              + "% of the window. Long tasks (50 ms+): "
              + (longtaskSupported ? longTasks + ", " + longTaskMs.toFixed(0) + " ms" : "not available in this browser") + ".",
            "Main thread, measured by a 100 ms timer: " + lateMs.toFixed(0) + " ms late in total, " + (lateMs / (secs * 10)).toFixed(2)
              + "% of the window. The median tick was " + floor.toFixed(1) + " ms late; " + above.toFixed(0)
              + " ms of the lateness is above that median. Stalls of 50 ms or more: " + stalls.length
              + (stallList.length ? "; longest " + stallList.join(", ") : "") + ".",
            "Frames drawn in bursts of ten every 5 s: " + frameLine + ".",
            pausedLine,
            "Phases of the window (before, paused, after):",
            phaseLines.join("\n"),
            "Layout flushes, once a second: " + flushLine + ".",
            "Top callbacks by time:",
            topBusy.length ? topBusy.join("\n") : "  none",
            "Running animations: " + total(startRunning) + " at the start, " + total(endRunning) + " at the end, samples "
              + (samples.length ? samples.join(", ") : "none") + ". Top: " + topMap(endRunning, 6),
            "Animated elements that getAnimations() can't see: SVG animate elements " + smil + ". Images: "
              + topMap(images, 6) + ". Iframes: " + topMap(frames, 4) + ".",
            "Element count every 5 s: " + (nodeSamples.length ? nodeSamples.join(", ") : "none") + ".",
            "Focused element: " + (focused ? label(focused) : "none") + (caret ? " (text caret possible)" : "") + ".",
            "Service worker controlling this page: " + (controller ? redact(controller.scriptURL.replace(/[?#].*$/, ""), true) : "none") + ".",
            "Requests by path: " + topMap(requestPaths, 6) + ".",
            "Resource loads: " + total(resources) + " (" + topMap(resources, 8) + "), " + (resourceBytes / 1024).toFixed(0)
              + " KB over the network, " + resourceCached + " with no bytes (from cache or failed).",
            "Resource names: " + Object.keys(resourceNames).length + " distinct, " + repeatedIn(resourceNames) + " repeated; top: "
              + topMap(resourceNames, 12) + ".",
            "Slowest resource loads: " + (slowest.length ? slowest.join("; ") : "none") + ".",
            "Events reaching the window: " + topMap(eventTypes, 20),
            "Errors and console output (first 8): " + (messages.length ? "\n  " + messages.map(function (m) { return redact(m, false); }).join("\n  ") : "none"),
            "DOM changes by type: " + topMap(domTypes, 4) + ". Attributes: " + topMap(domAttrs, 6)
              + ". Elements: " + topMap(domTargets, 6),
            "Head changes, every node (from the page's own records): added " + topMap(headAdded, 12) + " ("
              + Object.keys(headAdded).length + " distinct, " + repeatedIn(headAdded) + " repeated). Removed "
              + topMap(headRemoved, 12) + " (" + Object.keys(headRemoved).length + " distinct, " + repeatedIn(headRemoved) + " repeated).",
            "Head calls (method, and the frames that made the call):",
            (Object.keys(headSites).length ? Object.keys(headSites).sort(function (a, b) { return headSites[b] - headSites[a]; })
              .slice(0, 6).map(function (k) { return "  " + k + " ×" + headSites[k]; }).join("\n") : "  none"),
            "Per second, seconds with activity only:",
            (timelineLines.length ? timelineLines.join("\n") : "  none"),
            "Media playing: " + media.length + ".",
            "Counts:"
          ].concat(countLines.length ? countLines : ["  none"]);
          // Take the probe's wrappers out, so later calls don't pay for them.
          undo.forEach(function (restore) { restore(); });
          undo = [];
          return lines.join("\n");
        }
      };
    })();
    """#
}
