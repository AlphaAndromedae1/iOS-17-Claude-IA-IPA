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

      // Saved before anything is wrapped, so the probe's own timers and observers aren't counted.
      var nativeSetInterval = window.setInterval.bind(window);
      var nativeClearInterval = window.clearInterval.bind(window);
      var nativeAddEventListener = EventTarget.prototype.addEventListener;
      var NativeMutationObserver = window.MutationObserver;
      var listenerWrappers = new WeakMap();

      var active = false, startedAt = 0, startRunning = {};
      var counts = {}, requestPaths = {}, eventTypes = {}, busy = {};
      var resources = {}, domTypes = {}, domAttrs = {}, domTargets = {}, samples = [];
      var longTasks = 0, longTaskMs = 0, longtaskSupported = false;
      var undo = [];
      var childTime = 0;
      var sampler = null;
      var headAdded = {}, headRemoved = {}, headSites = {};

      function now() { return performance.now(); }
      function bump(map, key, n) { map[key] = (map[key] || 0) + (n || 1); }
      function count(key, n) { if (active) bump(counts, key, n); }
      function countPath(map, key) { if (active) bump(map, key); }
      function spend(where, ms) {
        var b = busy[where] || (busy[where] = { ms: 0, n: 0 });
        b.ms += ms;
        b.n += 1;
      }
      function pathOf(input) {
        var raw = typeof input === "string" ? input : (input && input.url) || String(input || "");
        try {
          var u = new URL(raw, location.href);
          return u.host + u.pathname.replace(/[A-Za-z0-9_-]{16,}/g, "{id}");
        } catch (e) { return "unreadable"; }
      }
      function hostOf(url) {
        try { return new URL(url || "about:blank", location.href).host || "about:blank"; } catch (e) { return "unreadable"; }
      }
      function label(el) {
        var name = el.tagName ? el.tagName.toLowerCase() : "node";
        var cls = typeof el.className === "string" ? el.className.trim().split(/\s+/)[0] : "";
        return (el.id ? name + "#" + el.id : name + (cls ? "." + cls : "")).slice(0, 60);
      }
      // The page's code that scheduled this call: the first stack frame outside the probe. Frames with no
      // URL (scripts injected by the app) show as "[native code]" or "<anonymous>" and are skipped.
      function cwpWhere() {
        var lines = String(new Error().stack || "").split("\n");
        for (var i = 0; i < lines.length; i++) {
          var line = lines[i].trim();
          if (!line || /^Error/.test(line) || line.indexOf("cwp") !== -1 || line.indexOf("<anonymous>") !== -1 ||
              line.indexOf("[native code]") !== -1) continue;
          var m = line.match(/([^\/\s(@]+):(\d+):\d+/);
          return m ? m[1] + ":" + m[2] : line.slice(0, 80);
        }
        return "unknown";
      }
      // The first few frames outside the probe, so a head insertion can be traced back past the framework.
      function cwpStack(depth) {
        var lines = String(new Error().stack || "").split("\n"), out = [];
        for (var i = 0; i < lines.length && out.length < depth; i++) {
          var line = lines[i].trim();
          if (!line || /^Error/.test(line) || line.indexOf("cwp") !== -1 || line.indexOf("<anonymous>") !== -1 ||
              line.indexOf("[native code]") !== -1) continue;
          var m = line.match(/([^\/\s(@]+):(\d+):\d+/);
          out.push(m ? m[1] + ":" + m[2] : line.slice(0, 80));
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
        return Reflect.apply(t, s, args);
      } });
      cwpPatch(window, "requestIdleCallback", { apply: function cwpIdle(t, s, args) {
        if (typeof args[0] === "function") args[0] = cwpTimed(cwpWhere(), args[0], "idle callback fired");
        return Reflect.apply(t, s, args);
      } });

      // Event listeners: every listener the page adds, timed where it was added. Scroll and touch
      // listeners are passive, so the probe never makes scrolling wait for it.
      var WINDOW_EVENTS = ["scroll", "wheel", "touchmove", "pointermove", "mousemove", "resize", "animationstart",
        "animationiteration", "animationend", "transitionrun", "transitionend", "timeupdate", "focus", "blur",
        "visibilitychange", "storage", "message", "error"];
      WINDOW_EVENTS.forEach(function (type) {
        nativeAddEventListener.call(window, type, function cwpSeen() { countPath(eventTypes, type); },
                                    { capture: true, passive: true });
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

      // Observers the page creates. The probe's own observer below uses the native class.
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

      // Messages between scripts, stream reads and requests.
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
        countPath(requestPaths, pathOf(args[0]));
        return Reflect.apply(t, s, args);
      } });
      if (window.XMLHttpRequest) {
        cwpPatch(XMLHttpRequest.prototype, "open", { apply: function cwpOpen(t, s, args) {
          count("requests started");
          countPath(requestPaths, pathOf(args[1]));
          return Reflect.apply(t, s, args);
        } });
      }
      if (window.WebAssembly) {
        ["compile", "instantiate", "instantiateStreaming"].forEach(function (name) {
          cwpPatch(WebAssembly, name, { apply: function cwpWasm(t, s, args) {
            count("WebAssembly " + name + " calls");
            return Reflect.apply(t, s, args);
          } });
        });
      }

      // JSON, layout reads, canvas, WebGL, animations, CSS and storage.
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
      if (window.Storage) cwpPatch(Storage.prototype, "setItem", { apply: function cwpStore(t, s, args) {
        count("storage writes");
        return Reflect.apply(t, s, args);
      } });

      // Stylesheets and style elements added to or removed from <head>: which file, and where it came from.
      function headFile(node) {
        if (node.tagName === "LINK") {
          var href = String(node.getAttribute("href") || "").split("?")[0];
          return "link " + (node.rel || "") + " " + (href.split("/").pop() || href || "(no href)");
        }
        return "style element";
      }
      function isHeadSheet(node) {
        return !!node && node.nodeType === 1 && (node.tagName === "LINK" || node.tagName === "STYLE");
      }
      ["appendChild", "insertBefore"].forEach(function (method) {
        cwpPatch(Node.prototype, method, { apply: function cwpHeadInsert(t, s, args) {
          if (active && s && s.tagName === "HEAD" && isHeadSheet(args[0])) {
            countPath(headAdded, headFile(args[0]));
            countPath(headSites, cwpStack(3));
          }
          return Reflect.apply(t, s, args);
        } });
      });
      cwpPatch(Node.prototype, "removeChild", { apply: function cwpHeadRemove(t, s, args) {
        if (active && s && s.tagName === "HEAD" && isHeadSheet(args[0])) countPath(headRemoved, headFile(args[0]));
        return Reflect.apply(t, s, args);
      } });
      cwpPatch(Element.prototype, "remove", { apply: function cwpHeadRemoveSelf(t, s, args) {
        if (active && s && s.parentNode && s.parentNode.tagName === "HEAD" && isHeadSheet(s)) {
          countPath(headRemoved, headFile(s));
        }
        return Reflect.apply(t, s, args);
      } });

      // What the page does to the DOM, seen by one observer that was created before any page code ran.
      var domObserver = new NativeMutationObserver(function cwpDom(list) {
        if (!active) return;
        for (var i = 0; i < list.length; i++) {
          var m = list[i];
          count("DOM changes");
          countPath(domTypes, m.type);
          if (m.type === "attributes") countPath(domAttrs, m.attributeName);
          var el = m.target.nodeType === 1 ? m.target : m.target.parentElement;
          if (el) countPath(domTargets, label(el));
        }
      });
      domObserver.observe(document, { subtree: true, childList: true, attributes: true, characterData: true });

      // Resource loads and long tasks, from the browser's own timing records.
      try {
        new PerformanceObserver(function cwpResources(list) {
          list.getEntries().forEach(function (e) { countPath(resources, e.initiatorType || "other"); });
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

      window.__claudeWebProbe = {
        begin: function cwpBegin() {
          counts = {}; requestPaths = {}; eventTypes = {}; busy = {};
          resources = {}; domTypes = {}; domAttrs = {}; domTargets = {}; samples = [];
          longTasks = 0; longTaskMs = 0;
          headAdded = {}; headRemoved = {}; headSites = {};
          startRunning = cwpRunning();
          startedAt = now();
          active = true;
          // Running animations every 5 seconds, so short-lived ones still show up.
          sampler = nativeSetInterval(function cwpSample() {
            if (active) samples.push(total(cwpRunning()));
          }, 5000);
          return "started";
        },
        end: function cwpEnd() {
          active = false;
          if (sampler !== null) nativeClearInterval(sampler);
          var secs = Math.max(1, (now() - startedAt) / 1000);
          var endRunning = cwpRunning();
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
          var lines = [
            "Result for " + location.host + location.pathname.replace(/[A-Za-z0-9_-]{16,}/g, "{id}"),
            "Measured " + secs.toFixed(0) + " s. Visible: " + document.visibilityState + ". Reduced motion: " + reduced + ".",
            "Time spent in page callbacks: " + jsMs.toFixed(0) + " ms, " + (jsMs / (secs * 10)).toFixed(2)
              + "% of the window. Long tasks (50 ms+): "
              + (longtaskSupported ? longTasks + ", " + longTaskMs.toFixed(0) + " ms" : "not available in this browser") + ".",
            "Top callbacks by time:",
            topBusy.length ? topBusy.join("\n") : "  none",
            "Running animations: " + total(startRunning) + " at the start, " + total(endRunning) + " at the end, samples "
              + (samples.length ? samples.join(", ") : "none") + ". Top: " + topMap(endRunning, 6),
            "Animated elements that getAnimations() can't see: SVG animate elements " + smil + ". Images: "
              + topMap(images, 6) + ". Frames: " + topMap(frames, 4) + ".",
            "Focused element: " + (focused ? label(focused) : "none") + (caret ? " (text caret possible)" : "") + ".",
            "Service worker controlling this page: " + (controller ? controller.scriptURL.replace(/[?#].*$/, "") : "none") + ".",
            "Requests by path: " + topMap(requestPaths, 6) + ". Resource loads by type: " + topMap(resources, 8),
            "Events reaching the window: " + topMap(eventTypes, 10),
            "DOM changes by type: " + topMap(domTypes, 4) + ". Attributes: " + topMap(domAttrs, 6)
              + ". Elements: " + topMap(domTargets, 6),
            "Head changes: added " + topMap(headAdded, 8) + ". Removed " + topMap(headRemoved, 8) + ".",
            "Where head changes came from (last 3 frames outside the probe):",
            (Object.keys(headSites).length ? Object.keys(headSites).sort(function (a, b) { return headSites[b] - headSites[a]; })
              .slice(0, 6).map(function (k) { return "  " + k + " ×" + headSites[k]; }).join("\n") : "  none"),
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
