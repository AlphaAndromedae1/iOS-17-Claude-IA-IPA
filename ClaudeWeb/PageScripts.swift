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

    /// Settings > Measure the Page: counts what the page does for 30 seconds. Run once with
    /// evaluateJavaScript, so it doesn't add a user script or change how the page renders.
    static let activityProbe = #"""
    (function () {
      if (window.__claudeWebProbeRunning) return "Already measuring";
      window.__claudeWebProbeRunning = true;
      window.__claudeWebProbeResult = "";

      var seconds = 30;
      var realTimeout = window.setTimeout;
      var rafCount = 0, timerStarts = {}, timeoutCount = 0, intervalCount = 0;
      var requestCount = 0, requestPaths = {}, socketCount = 0, streamCount = 0;
      var changeCount = 0, changeTypes = {}, attributes = {}, targets = {};
      var messageCount = 0, parseCount = 0, readCount = 0;
      var undo = [];

      function count(map, key) { map[key] = (map[key] || 0) + 1; }
      function total(map) { return Object.keys(map).reduce(function (sum, k) { return sum + map[k]; }, 0); }
      function top(map, n) {
        var keys = Object.keys(map).sort(function (a, b) { return map[b] - map[a]; }).slice(0, n);
        return keys.length ? keys.map(function (k) { return k + " ×" + map[k]; }).join(", ") : "none";
      }
      function label(el) {
        var name = el.tagName ? el.tagName.toLowerCase() : "node";
        var cls = typeof el.className === "string" ? el.className.trim().split(/\s+/)[0] : "";
        return (el.id ? name + "#" + el.id : name + (cls ? "." + cls : "")).slice(0, 60);
      }
      function delayBucket(ms) {
        ms = Number(ms) || 0;
        return ms <= 20 ? "<=20 ms" : ms <= 250 ? "<=250 ms" : ms <= 1000 ? "<=1 s" : ">1 s";
      }
      function pathOf(input) {
        var raw = typeof input === "string" ? input : (input && input.url) || String(input || "");
        try {
          var u = new URL(raw, location.href);
          return u.host + u.pathname.replace(/[A-Za-z0-9_-]{16,}/g, "{id}");
        } catch (e) { return "unreadable"; }
      }
      function wrap(owner, name, trap) {
        var original = owner[name];
        if (typeof original !== "function") return;
        var proxy = new Proxy(original, trap);
        owner[name] = proxy;
        undo.push(function () { if (owner[name] === proxy) owner[name] = original; });
      }
      function animationKey(a) {
        var target = a.effect && a.effect.target;
        var where = target && target.tagName ? label(target) : "unknown element";
        if (a.animationName) return "animation " + a.animationName + " on " + where;
        if (a.transitionProperty) return "transition " + a.transitionProperty + " on " + where;
        return "other on " + where;
      }
      function runningAnimations() {
        var running = {};
        (document.getAnimations ? document.getAnimations() : []).forEach(function (a) {
          if (a.playState === "running") count(running, animationKey(a));
        });
        return running;
      }

      wrap(window, "requestAnimationFrame", {
        apply: function (target, self, args) {
          var cb = args[0];
          if (typeof cb === "function") args[0] = function (t) { rafCount += 1; return cb.call(this, t); };
          return Reflect.apply(target, self, args);
        }
      });
      wrap(window, "setTimeout", {
        apply: function (target, self, args) {
          var cb = args[0];
          count(timerStarts, delayBucket(args[1]));
          if (typeof cb === "function") args[0] = function () { timeoutCount += 1; return cb.apply(this, arguments); };
          return Reflect.apply(target, self, args);
        }
      });
      wrap(window, "setInterval", {
        apply: function (target, self, args) {
          var cb = args[0];
          count(timerStarts, "interval " + delayBucket(args[1]));
          if (typeof cb === "function") args[0] = function () { intervalCount += 1; return cb.apply(this, arguments); };
          return Reflect.apply(target, self, args);
        }
      });
      wrap(window, "fetch", {
        apply: function (target, self, args) {
          requestCount += 1;
          count(requestPaths, pathOf(args[0]));
          return Reflect.apply(target, self, args);
        }
      });
      wrap(XMLHttpRequest.prototype, "open", {
        apply: function (target, self, args) {
          requestCount += 1;
          count(requestPaths, pathOf(args[1]));
          return Reflect.apply(target, self, args);
        }
      });
      wrap(window, "WebSocket", {
        construct: function (target, args, newTarget) {
          socketCount += 1;
          return Reflect.construct(target, args, newTarget);
        }
      });
      wrap(window, "EventSource", {
        construct: function (target, args, newTarget) {
          streamCount += 1;
          return Reflect.construct(target, args, newTarget);
        }
      });

      // Work that was already running before the probe started: these are prototype methods, so
      // wrapping them also counts calls from objects created earlier (React's scheduler, open streams).
      if (window.MessagePort) {
        wrap(MessagePort.prototype, "postMessage", {
          apply: function (target, self, args) { messageCount += 1; return Reflect.apply(target, self, args); }
        });
      }
      if (window.ReadableStreamDefaultReader) {
        wrap(ReadableStreamDefaultReader.prototype, "read", {
          apply: function (target, self, args) { readCount += 1; return Reflect.apply(target, self, args); }
        });
      }
      wrap(JSON, "parse", {
        apply: function (target, self, args) { parseCount += 1; return Reflect.apply(target, self, args); }
      });

      var observer = new MutationObserver(function (list) {
        for (var i = 0; i < list.length; i++) {
          var m = list[i];
          changeCount += 1;
          count(changeTypes, m.type);
          if (m.type === "attributes") count(attributes, m.attributeName);
          var el = m.target.nodeType === 1 ? m.target : m.target.parentElement;
          if (el) count(targets, label(el));
        }
      });
      observer.observe(document, { subtree: true, childList: true, attributes: true, characterData: true });

      var reduced = window.matchMedia ? window.matchMedia("(prefers-reduced-motion: reduce)").matches : "unknown";
      var pageState = document.visibilityState;
      var animationsStart = runningAnimations();
      var startedAt = Date.now();

      realTimeout(function () {
        observer.disconnect();
        undo.forEach(function (restore) { restore(); });
        var secs = Math.max(1, (Date.now() - startedAt) / 1000);
        var animationsEnd = runningAnimations();
        window.__claudeWebProbeResult = [
          "Result for " + location.host + location.pathname.replace(/[A-Za-z0-9_-]{16,}/g, "{id}"),
          "Measured " + secs.toFixed(0) + " s. Page " + pageState + ", reduced motion: " + reduced + ".",
          "Running animations: " + total(animationsStart) + " at the start, " + total(animationsEnd)
            + " at the end. Top: " + top(animationsEnd, 6) + ".",
          "requestAnimationFrame callbacks: " + rafCount + " (" + (rafCount / secs).toFixed(1) + " a second).",
          "Timer callbacks fired: " + timeoutCount + " from setTimeout, " + intervalCount
            + " from setInterval. Timers started by delay: " + top(timerStarts, 6) + ".",
          "Requests started: " + requestCount + " (" + (requestCount / secs).toFixed(2) + " a second). Top: "
            + top(requestPaths, 6) + ".",
          "WebSockets opened: " + socketCount + ". EventSource streams opened: " + streamCount + ".",
          "Messages posted between scripts: " + messageCount + " (" + (messageCount / secs).toFixed(1)
            + " a second). JSON parses: " + parseCount + ". Stream reads: " + readCount + ".",
          "DOM changes: " + changeCount + " (" + (changeCount / secs).toFixed(1) + " a second). By type: "
            + top(changeTypes, 3) + ".",
          "Attributes changed: " + top(attributes, 6) + ".",
          "Most changed elements: " + top(targets, 6) + "."
        ].join("\n");
        window.__claudeWebProbeRunning = false;
      }, seconds * 1000);

      return "Measuring for " + seconds + " seconds";
    })();
    """#
}
