// The iOS 17.3 style fix, loaded into claude.ai by the Claude Web app (see PageScripts.styleFix).
//
// WebKit in iOS 17.3 crashes on two things in claude.ai's CSS:
//  1. Relative colour syntax, such as rgb(from red r g b) in an @supports test
//     (crash in RenderThemeIOS::systemColor while parsing the style sheet).
//  2. :has() selectors, which WebKit re-checks whenever the page changes, and sometimes crashes
//     doing so (in HTMLDocument::isCaseSensitiveAttribute, reading a selector that looks damaged).
//     Every :has() is disabled, so there is nothing left to re-check.
//
// The app's content rule list (StyleFixRules) stops WebKit from loading style sheets from Claude's
// own servers, so it never parses the originals. This script loads each of those sheets itself,
// renames every relative colour and every :has() to something WebKit treats as unsupported (as a
// browser without them would), and adds the result to the page right where the <link> is. The link's blocked
// "error" is kept from the page, which gets "load" instead once the copy is in place. Style sheets
// the page preloads (<link rel="preload" as="style">) are blocked too, and answered the same way.
//
// CSS that doesn't come from those files is handled too. A <style> a script adds is rewritten just
// before it goes in; one already in the page (including inside shadow roots) has its parsed :has()
// rules swapped for inert ones as soon as it appears, since the :has() crash only happens later,
// when the page changes. Rules added by the page's scripts (insertRule, replace, replaceSync) are
// rewritten before WebKit reads them.
//
// Before this runs, the app sets window.__claudeStyleFixHost (PageScripts.styleFixHost):
//   fetchText(url) -> Promise<string>   downloads a sheet the page itself isn't allowed to read
//   report(message)                     receives { fixed, count, hasCount, how } | { failed, error } | { seen }
//                                       | { runtime, styles, rules, count, hasCount }

(function () {
  if (window.top !== window || window.__claudeWebStyleFix) return;
  window.__claudeWebStyleFix = true;

  // Keep in step with StyleFixRules.hosts in the app.
  var CLAUDE_HOST = /(^|\.)(claude\.ai|claude\.com|anthropic\.com)$/i;
  // Not after a letter, digit or "-", so text that has already been renamed isn't renamed again.
  var RELATIVE_COLOR = /(^|[^\w-])(rgba?|hsla?|hwb|lab|lch|oklab|oklch|color)\(\s*from\s/gi;
  var HAS = /:has\(/gi;
  // What the app provides (see the top of this file).
  var host = window.__claudeStyleFixHost || {};
  // On a site added in the Safari tweak, the sheets come from anywhere (GitHub's are on another host).
  // shortcut: an @import inside a sheet stays blocked there; follow imports if a site needs them.
  var OWN_HOST = host.allSites ? /./ : CLAUDE_HOST;

  function report(message) {
    try { if (host.report) host.report(message); } catch (e) {}
  }

  // "stylesheet", "preload" or "prefetch" for a <link> to a style sheet; "" for anything else.
  function linkKind(node) {
    if (!node || node.nodeName !== "LINK") return "";
    var rel = (node.getAttribute("rel") || "").toLowerCase();
    if (/(^|\s)stylesheet(\s|$)/.test(rel)) return "stylesheet";
    var isStyle = (node.getAttribute("as") || "").toLowerCase() === "style" ||
      /\.css([?#]|$)/i.test(node.getAttribute("href") || "");
    if (isStyle && /(^|\s)preload(\s|$)/.test(rel)) return "preload";
    if (isStyle && /(^|\s)prefetch(\s|$)/.test(rel)) return "prefetch";
    return "";
  }

  function isStyleSheetLink(node) {
    return linkKind(node) === "stylesheet";
  }

  function ownURL(link) {
    try {
      var url = new URL(link.getAttribute("href") || "", document.baseURI);
      return url.protocol === "https:" && OWN_HOST.test(url.hostname) ? url : null;
    } catch (e) {
      return null;
    }
  }

  // The app blocks the original download, so the link fires "error". Keep that from the page; it gets
  // "load" (or a real "error") once the copy is in place. A preload gets "load" once the file is
  // ready here, so code that turns it into a style sheet on load carries on. Nothing waits on a prefetch.
  window.addEventListener("error", function (event) {
    var link = event.target;
    var kind = linkKind(link);
    if (!kind || link.__claudeWebDispatching || !ownURL(link)) return;
    event.stopImmediatePropagation();
    if (kind === "stylesheet") takeOver(link);
    else if (kind === "preload") answerPreload(link);
  }, true);

  // Keep the page hidden while its first style sheets load, instead of flashing it unstyled.
  var waiting = 0, safety = null;
  function hide() {
    waiting += 1;
    if (waiting === 1) {
      document.documentElement.style.setProperty("visibility", "hidden", "important");
      safety = setTimeout(function () { waiting = 1; show(); }, 6000);
    }
  }
  function show() {
    waiting = Math.max(0, waiting - 1);
    if (waiting === 0) {
      clearTimeout(safety);
      document.documentElement.style.removeProperty("visibility");
    }
  }

  // One download per file, shared by a preload and the style sheet that follows it. The text is only
  // kept until the corrected copy is in the page (or a minute after a preload, in case the page turns
  // it into a style sheet), so the page doesn't hold a second copy of every style sheet in memory.
  var texts = {};
  function forget(href) {
    delete texts[href];
  }
  function getText(href) {
    if (!texts[href]) {
      texts[href] = download(href).catch(function (error) {
        delete texts[href];
        throw error;
      });
    }
    return texts[href];
  }

  function download(href) {
    return fetch(href, { credentials: "same-origin", cache: "force-cache" })
      .then(function (response) {
        if (!response.ok) throw new Error("HTTP " + response.status);
        return response.text();
      })
      .catch(function (error) {
        // The page isn't allowed to read it (no CORS headers): the app or extension fetches it instead.
        if (!host.fetchText) throw error;
        return host.fetchText(href);
      });
  }

  function absolute(path, base) {
    if (/^([a-z][a-z0-9+.-]*:|\/\/|#)/i.test(path)) return path;
    try { return new URL(path, base).href; } catch (e) { return path; }
  }

  // claude.ai's composer hides its placeholder, a draft stand-in and a few hints once you type, with
  // :has() rules that test what the editor says about itself (data-doc-empty="false"). Those tests
  // are swapped for an attribute mirrorComposer() keeps on every ancestor of TEST, so they work with :has() off:
  //   :has(TEST)                                  -> [data-claude-web-NAME]
  //   :has(+[data-cds=ChatComposerEditor] TEST)   -> :is([data-claude-web-NAME] > *)
  // The second asks the placeholder's parent, which also holds the editor, rather than the placeholder
  // itself, so a placeholder claude.ai redraws while you're typing is hidden too.
  var EDITOR = "[data-cds=ChatComposerEditor]";
  var MIRRORS = [
    { test: "[data-doc-empty=false]", name: "doc-filled" },
    { test: "[data-doc-placeholder=false]", name: "doc-no-placeholder" },
  ];

  // Renames relative colours and :has() to names WebKit doesn't know, so it skips them instead of
  // crashing. Safe to run on text that has already been through it.
  function rewrite(css) {
    var count = 0, hasCount = 0;
    css = css.replace(RELATIVE_COLOR, function (match, before, name) {
      count++;
      return before + "-claude-web-unsupported-" + name + "(from ";
    });
    MIRRORS.forEach(function (mirror) {
      var attribute = "[data-claude-web-" + mirror.name + "]";
      css = css.split(":has(+" + EDITOR + " " + mirror.test + ")").join(":is(" + attribute + " > *)")
        .split(":has(" + mirror.test + ")").join(attribute);
    });
    css = css.replace(HAS, function () {
      hasCount++;
      return ":-claude-web-unsupported-has(";
    });
    return { css: css, count: count, hasCount: hasCount };
  }

  function needsRewrite(css) {
    RELATIVE_COLOR.lastIndex = 0;
    HAS.lastIndex = 0;
    var needed = RELATIVE_COLOR.test(css) || HAS.test(css);
    RELATIVE_COLOR.lastIndex = 0;
    HAS.lastIndex = 0;
    return needed;
  }

  function fix(css, base) {
    var result = rewrite(css);
    // Paths inside the file were relative to it; it now lives in the page, so make them absolute.
    result.css = result.css.replace(/url\(\s*(['"]?)([^'")\s]+)\1\s*\)/gi, function (match, quote, path) {
      return "url(" + quote + absolute(path, base) + quote + ")";
    }).replace(/@import\s+(['"])([^'"]+)\1/gi, function (match, quote, path) {
      return "@import " + quote + absolute(path, base) + quote;
    });
    return result;
  }

  function pageNonce() {
    var element = document.querySelector("style[nonce], script[nonce]");
    return element ? (element.nonce || element.getAttribute("nonce") || "") : "";
  }

  function insert(link, css) {
    var style = document.createElement("style");
    style.setAttribute("data-claude-web-fixed", link.href);
    var media = link.getAttribute("media");
    if (media) style.setAttribute("media", media);
    var nonce = link.nonce || pageNonce();
    if (nonce) style.setAttribute("nonce", nonce);
    nodeText.set.call(style, css);  // already rewritten; the page's text setter would rewrite it again
    style.__claudeWebLink = link;
    if (link.parentNode) {
      link.parentNode.insertBefore(style, link.nextSibling);
    } else {
      (document.head || document.documentElement).appendChild(style);
    }
    if (style.sheet) return style;
    // The page's Content Security Policy refused the <style>; constructed sheets aren't subject to it.
    style.remove();
    var sheet = new CSSStyleSheet(media ? { media: media } : undefined);
    sheet.replaceSync(css);
    document.adoptedStyleSheets = document.adoptedStyleSheets.concat([sheet]);
    return sheet;
  }

  // Whether the corrected copy of this link's style sheet is still in the page. The page can remove it
  // (or take the link out and put it back) when it rebuilds its <head>; the link is then fixed again.
  function hasCopy(link) {
    var copy = link.__claudeWebCopy;
    if (!copy || link.__claudeWebHref !== link.href) return false;
    return copy.nodeType ? copy.isConnected : document.adoptedStyleSheets.indexOf(copy) !== -1;
  }

  function dispatch(link, type) {
    link.__claudeWebDispatching = true;
    try { link.dispatchEvent(new Event(type)); } finally { link.__claudeWebDispatching = false; }
  }

  function answerPreload(link) {
    if (link.__claudeWebPreload) return;
    link.__claudeWebPreload = true;
    var href = ownURL(link).href;
    getText(href).then(function () {
      dispatch(link, "load");
      setTimeout(function () { forget(href); }, 60000);
    }, function () {
      dispatch(link, "error");
    });
  }

  var copiesMade = 0;
  // A page can switch a stylesheet on after the copy is made (it starts "not all", then changes). The copy
  // has to follow, or it never applies.
  function syncMedia(link) {
    var copy = link.__claudeWebCopy;
    if (!copy || link.nodeName !== "LINK") return;
    var media = link.getAttribute("media");
    if (copy.nodeType) {
      if (media) copy.setAttribute("media", media);
      else copy.removeAttribute("media");
    } else {
      copy.media.mediaText = media || "all";  // a constructed sheet
    }
  }

  // A copy stays while its link is in the page, and a moment after it leaves, so a link the page puts back, or
  // replaces with one at the same address, is never unstyled. Then the copy goes; otherwise its rules keep applying.
  var RETIRE_DELAY = 1000;
  var RETIRE_LIMIT = 180;  // checks; after three minutes the copy goes even if a download still hasn't finished
  function retire(link, copy) {
    var address = link.__claudeWebHref;
    var checks = 0;
    function check() {
      if (link.isConnected && link.__claudeWebCopy === copy) return;
      // Still downloading its new copy, or a replacement at the same address is: keep this one until then.
      if (loadingFor(link, address) && checks++ < RETIRE_LIMIT) return setTimeout(check, RETIRE_DELAY);
      if (link.__claudeWebCopy === copy) link.__claudeWebCopy = null;
      if (copy.nodeType) copy.remove();
      else document.adoptedStyleSheets = document.adoptedStyleSheets.filter(function (sheet) { return sheet !== copy; });
    }
    setTimeout(check, RETIRE_DELAY);
  }

  function loadingFor(link, address) {
    if (link.isConnected && link.__claudeWebPending) return true;
    var links = document.querySelectorAll("link");
    for (var i = 0; i < links.length; i++) {
      if (links[i] !== link && links[i].isConnected && links[i].__claudeWebPending && links[i].href === address) return true;
    }
    return false;
  }

  // The links a removed node holds (or is), each of which may still have a copy.
  function retireRemoved(node) {
    if (node.nodeType !== 1) return;
    var links = node.nodeName === "LINK" ? [node] : node.getElementsByTagName("link");
    for (var i = 0; i < links.length; i++) {
      if (links[i].__claudeWebCopy) retire(links[i], links[i].__claudeWebCopy);
    }
  }

  function takeOver(link) {
    if (!link.isConnected || link.__claudeWebPending || hasCopy(link) || !isStyleSheetLink(link)) return;
    // The copy was made for an address the link no longer has (or the page took it out): it goes.
    if (link.__claudeWebCopy) {
      retire(link, link.__claudeWebCopy);
      link.__claudeWebCopy = null;
    }
    var url = ownURL(link);
    if (!url) {
      // Not covered by the fix; noted in the debug log in case it's where a crash comes from.
      if (link.href && !link.__claudeWebSeen) report({ seen: link.href });
      link.__claudeWebSeen = true;
      return;
    }

    link.__claudeWebPending = true;
    var held = document.readyState !== "complete";
    if (held) hide();
    getText(url.href).then(function (css) {
      if (typeof css !== "string") throw new Error("No text came back");
      forget(url.href);
      if (link.href !== url.href) return;  // the address changed while this downloaded; the step below asks again
      var result = fix(css, url.href);
      var copy = insert(link, result.css);
      link.__claudeWebCopy = copy;
      link.__claudeWebHref = link.href;
      copiesMade++;
      report({ fixed: url.href, count: result.count, hasCount: result.hasCount, how: copy.nodeType ? "style" : "constructed" });
      dispatch(link, "load");
    }).catch(function (error) {
      report({ failed: url.href, error: String((error && error.message) || error) });
      dispatch(link, "error");
    }).then(function () {
      link.__claudeWebPending = false;
      if (held) show();
      if (link.isConnected && link.href !== url.href) takeOver(link);
    });
  }

  // For the debug log, once the page has settled: whether the corrected copies are in the page and in
  // use, so a page that still looks unstyled shows why.
  window.addEventListener("load", function () {
    setTimeout(function () {
      try {
        var links = Array.prototype.filter.call(document.querySelectorAll("link"), function (link) {
          return isStyleSheetLink(link) && ownURL(link);
        });
        var copies = document.querySelectorAll("style[data-claude-web-fixed]");
        var inUse = 0, rules = 0, media = {}, mismatched = [], off = [];
        for (var i = 0; i < copies.length; i++) {
          var sheet = copies[i].sheet;
          if (sheet && !sheet.disabled) inUse++;
          rules += sheet ? sheet.cssRules.length : 0;
          var applied = copies[i].getAttribute("media") || "";
          media[applied || "all"] = true;
          // A sheet in use can still not apply: its media is "not all", or differs from its link's.
          var name = (copies[i].getAttribute("data-claude-web-fixed") || "").split("?")[0].split("/").pop();
          var link = copies[i].__claudeWebLink;
          if (link && (link.getAttribute("media") || "") !== applied) mismatched.push(name);
          // Not reported when the link is switched off too: that's the page's choice, and the copy matches it.
          if (applied === "not all" && (!link || (link.getAttribute("media") || "") !== "not all")) off.push(name);
        }
        report({
          check: (window === window.top ? "Page " : "Frame ") + location.host + location.pathname,
          links: links.length,
          missing: links.filter(function (link) { return !hasCopy(link); }).map(function (link) {
            return (link.getAttribute("href") || "").split("?")[0].split("/").pop();
          }),
          copies: copies.length, inUse: inUse, rules: rules, media: Object.keys(media),
          mismatched: mismatched, off: off,
          made: copiesMade, adopted: document.adoptedStyleSheets.length, sheets: document.styleSheets.length,
          frames: document.querySelectorAll("iframe").length,
          font: document.body ? getComputedStyle(document.body).fontFamily.slice(0, 60) : "",
        });
      } catch (e) {}
    }, 8000);
  });

  // CSS that the page puts in <style> elements or adds from its scripts. Counted and reported
  // every couple of seconds rather than one message per rule.
  var runtime = null;
  function noteRuntime(kind, result) {
    if (!runtime) {
      runtime = { runtime: true, styles: 0, rules: 0, count: 0, hasCount: 0 };
      setTimeout(function () {
        var message = runtime;
        runtime = null;
        report(message);
      }, 2000);
    }
    runtime[kind] += 1;
    runtime.count += result.count;
    runtime.hasCount += result.hasCount;
  }

  // A <style> already in the page: WebKit has parsed it, so swap each :has() rule in the parsed
  // sheet for an inert one. Editing the parsed rules (rather than the text) keeps rules the page's
  // scripts added with insertRule, and their numbering.
  function fixStyleElement(style) {
    if (style.hasAttribute("data-claude-web-fixed")) return;  // one of ours, already fixed
    var sheet = style.sheet;
    if (!sheet) return;
    var result = { count: 0, hasCount: 0 };
    disableHasRules(sheet, result);
    if (result.hasCount) noteRuntime("styles", result);
  }

  function disableHasRules(group, result) {
    var rules;
    try { rules = group.cssRules; } catch (e) { return; }
    if (!rules) return;
    for (var i = 0; i < rules.length; i++) {
      var rule = rules[i];
      HAS.lastIndex = 0;
      if (typeof rule.selectorText === "string" && HAS.test(rule.selectorText)) {
        try {
          group.deleteRule(i);
          group.insertRule("@media not all {}", i);
          result.hasCount++;
        } catch (e) {}
      } else if (rule.cssRules) {
        disableHasRules(rule, result);  // inside @media, @supports, @layer or a nested rule
      }
    }
    HAS.lastIndex = 0;
  }

  var nodeText = Object.getOwnPropertyDescriptor(Node.prototype, "textContent");

  // A <style> a script is about to add: rewrite its text first, so WebKit never parses the original.
  function prepareStyle(node) {
    if (!node || node.nodeName !== "STYLE" || node.isConnected) return;
    var css = node.textContent || "";
    if (!css || !needsRewrite(css)) return;
    var result = rewrite(css);
    nodeText.set.call(node, result.css);
    noteRuntime("styles", result);
  }

  // What an insertion puts in: <style> elements inside it (not connected yet, so rewritten before WebKit
  // parses them), and text added to a <style> that is already in the page.
  function prepareNode(parent, node) {
    if (!node) return;
    if (node.nodeType === 3) {
      if (parent && parent.nodeName === "STYLE" && needsRewrite(node.data)) {
        var text = rewrite(node.data);
        node.data = text.css;
        noteRuntime("styles", text);
      }
    } else if (node.nodeType === 1) {
      prepareStyle(node);
      if (node.nodeName !== "STYLE" && node.firstElementChild) {  // most inserted elements have no children
        var styles = node.getElementsByTagName("style");
        for (var i = 0; i < styles.length; i++) prepareStyle(styles[i]);
      }
    } else if (node.nodeType === 11) {
      var inside = node.querySelectorAll("style");
      for (var j = 0; j < inside.length; j++) prepareStyle(inside[j]);
    }
  }

  // Wraps a method that inserts nodes (or text, for a <style>). `count` is how many leading arguments are
  // inserted: 1 for appendChild(node, ...), Infinity for append(...nodes). If the rewrite fails, the page's own
  // call still goes through unchanged.
  function wrapInsertion(prototype, name, count) {
    if (!prototype || typeof prototype[name] !== "function") return;
    var original = prototype[name];
    // before(), after() and replaceWith() insert next to the element, so its parent is the one that receives them.
    var beside = name === "before" || name === "after" || name === "replaceWith";
    prototype[name] = function () {
      var args = null;  // copied only when a string has to be rewritten
      try {
        var limit = Math.min(arguments.length, count);
        var target = beside ? this.parentNode : this;
        for (var i = 0; i < limit; i++) {
          var arg = arguments[i];
          if (typeof arg === "string") {
            if (target && target.nodeName === "STYLE" && needsRewrite(arg)) {
              args = args || Array.prototype.slice.call(arguments);
              var rewritten = rewrite(arg);
              args[i] = rewritten.css;
              noteRuntime("styles", rewritten);
            }
          } else {
            prepareNode(target, arg);
          }
        }
      } catch (error) {
        args = null;
      }
      return original.apply(this, args || arguments);
    };
  }

  // HTML text with <style> elements in it: the contents are rewritten before the HTML is parsed.
  var STYLE_TAG = /(<style\b[^>]*>)([\s\S]*?)(<\/style\s*>)/gi;
  function rewriteStyleTags(html) {
    if (!/<style/i.test(html)) return html;
    return html.replace(STYLE_TAG, function (match, open, css, close) {
      if (!needsRewrite(css)) return match;
      var result = rewrite(css);
      noteRuntime("styles", result);
      return open + result.css + close;
    });
  }

  wrapInsertion(Node.prototype, "appendChild", 1);
  wrapInsertion(Node.prototype, "insertBefore", 1);
  wrapInsertion(Node.prototype, "replaceChild", 1);
  wrapInsertion(Element.prototype, "append", Infinity);
  wrapInsertion(Element.prototype, "prepend", Infinity);
  wrapInsertion(Element.prototype, "before", Infinity);
  wrapInsertion(Element.prototype, "after", Infinity);
  wrapInsertion(Element.prototype, "replaceWith", Infinity);
  wrapInsertion(Element.prototype, "replaceChildren", Infinity);

  var innerHTML = Object.getOwnPropertyDescriptor(Element.prototype, "innerHTML");
  if (innerHTML && innerHTML.set) {
    Object.defineProperty(Element.prototype, "innerHTML", {
      configurable: true, enumerable: innerHTML.enumerable, get: innerHTML.get,
      set: function (html) {
        // Anything but a string (a TrustedHTML from a Trusted Types policy, say) goes through untouched: turning it
        // into a string would make the page's own policy refuse it.
        if (html !== null && typeof html !== "string") { innerHTML.set.call(this, html); return; }
        var text = html === null ? "" : html;
        var out = text;
        try {
          if (this.nodeName === "STYLE") {  // the whole text is CSS: rewrite all of it
            if (needsRewrite(text)) {
              var result = rewrite(text);
              noteRuntime("styles", result);
              out = result.css;
            }
          } else {
            out = rewriteStyleTags(text);
          }
        } catch (error) {
          out = text;  // the page's own value goes through as it was
        }
        innerHTML.set.call(this, out);
      },
    });
  }
  var insertAdjacent = Element.prototype.insertAdjacentHTML;
  if (typeof insertAdjacent === "function") {
    Element.prototype.insertAdjacentHTML = function (position, html) {
      var out = html;
      try {
        if (typeof html === "string") out = rewriteStyleTags(html);
      } catch (error) {
        out = html;
      }
      return insertAdjacent.call(this, position, out);
    };
  }
  if (window.HTMLStyleElement && nodeText && nodeText.set) {
    Object.defineProperty(HTMLStyleElement.prototype, "textContent", {
      configurable: true, enumerable: nodeText.enumerable, get: nodeText.get,
      set: function (text) {
        try {
          var value = text === null ? "" : String(text);
          if (needsRewrite(value)) {
            var result = rewrite(value);
            noteRuntime("styles", result);
            value = result.css;
          }
          nodeText.set.call(this, value);
        } catch (error) {
          nodeText.set.call(this, text === null ? "" : String(text));  // the page's own text, as it was
        }
      },
    });
  }

  // insertRule throws if the rule doesn't parse, which a renamed :has() makes happen. Put an inert
  // rule in its place instead, so the page's code carries on and its rule numbering stays right.
  function wrapInsertRule(prototype) {
    if (!prototype || typeof prototype.insertRule !== "function") return;
    var original = prototype.insertRule;
    prototype.insertRule = function (rule) {
      if (typeof rule !== "string" || !needsRewrite(rule)) return original.apply(this, arguments);
      var result = rewrite(rule);
      noteRuntime("rules", result);
      var args = Array.prototype.slice.call(arguments);
      args[0] = result.css;
      try {
        return original.apply(this, args);
      } catch (error) {
        args[0] = "@media not all {}";
        return original.apply(this, args);
      }
    };
  }

  // Whole style sheets given to replace()/replaceSync(): rules that no longer parse are just skipped.
  function wrapReplace(prototype, name) {
    if (!prototype || typeof prototype[name] !== "function") return;
    var original = prototype[name];
    prototype[name] = function (text) {
      if (typeof text !== "string" || !needsRewrite(text)) return original.apply(this, arguments);
      var result = rewrite(text);
      noteRuntime("rules", result);
      var args = Array.prototype.slice.call(arguments);
      args[0] = result.css;
      return original.apply(this, args);
    };
  }

  var sheetPrototype = window.CSSStyleSheet && CSSStyleSheet.prototype;
  wrapInsertRule(sheetPrototype);
  wrapInsertRule(window.CSSGroupingRule && CSSGroupingRule.prototype);
  wrapReplace(sheetPrototype, "replace");
  wrapReplace(sheetPrototype, "replaceSync");

  function scan(node) {
    if (node.nodeType !== 1) return;
    if (node.nodeName === "LINK") {
      takeOver(node);
    } else if (node.nodeName === "STYLE") {
      fixStyleElement(node);
    } else if (node.getElementsByTagName) {
      var links = node.getElementsByTagName("link");
      for (var i = 0; i < links.length; i++) takeOver(links[i]);
      var styles = node.getElementsByTagName("style");
      for (var j = 0; j < styles.length; j++) fixStyleElement(styles[j]);
    }
  }

  // Sets the attribute the composer's rewritten rules test (see MIRRORS) on every ancestor of what the
  // editor reports. Runs only when an editor's state changes or one comes or goes.
  function mirrorComposer() {
    MIRRORS.forEach(function (mirror) {
      var inside = new Set();
      var found = document.querySelectorAll(mirror.test);
      for (var i = 0; i < found.length; i++) {
        for (var el = found[i].parentElement; el; el = el.parentElement) inside.add(el);
      }
      mark("data-claude-web-" + mirror.name, inside);
    });
  }
  function mark(attribute, elements) {
    var old = document.querySelectorAll("[" + attribute + "]");
    for (var i = 0; i < old.length; i++) if (!elements.has(old[i])) old[i].removeAttribute(attribute);
    elements.forEach(function (el) { if (!el.hasAttribute(attribute)) el.setAttribute(attribute, ""); });
  }
  var EDITOR_STATE = "[data-doc-empty],[data-doc-placeholder]";
  function holdsEditorState(node) {
    return node.nodeType === 1 && (node.matches(EDITOR_STATE) || !!node.querySelector(EDITOR_STATE));
  }

  var observing = {
    childList: true, subtree: true, attributes: true, attributeOldValue: true,
    attributeFilter: ["rel", "href", "media", "data-doc-empty", "data-doc-placeholder"],
  };
  var observer = new MutationObserver(function (records) {
    var composer = false;
    var styles = new Set();  // <style> elements whose text changed in this batch: each is checked once
    for (var i = 0; i < records.length; i++) {
      var record = records[i];
      if (record.type === "attributes") {
        if (record.attributeName === "rel" || record.attributeName === "href") scan(record.target);
        else if (record.attributeName === "media") syncMedia(record.target);
        // The editor may set the same value on every keystroke; only a real change matters.
        else if (record.oldValue !== record.target.getAttribute(record.attributeName)) composer = true;
      } else if (record.target.nodeName === "STYLE") {
        styles.add(record.target);  // text added to or replaced in a <style>
      } else {
        for (var j = 0; j < record.addedNodes.length; j++) {
          scan(record.addedNodes[j]);
          composer = composer || holdsEditorState(record.addedNodes[j]);
        }
        for (var k = 0; k < record.removedNodes.length; k++) {
          var removed = record.removedNodes[k];
          if (removed.__claudeWebLink) takeOver(removed.__claudeWebLink);  // a copy taken out of the page
          retireRemoved(removed);
          composer = composer || holdsEditorState(removed);
        }
      }
    }
    styles.forEach(function (style) { fixStyleElement(style); });
    if (composer) mirrorComposer();
  });
  observer.observe(document, observing);

  // Shadow roots (web components) have their own <style> and <link> elements.
  var attachShadow = window.Element && Element.prototype.attachShadow;
  if (attachShadow) {
    Element.prototype.attachShadow = function () {
      var root = attachShadow.apply(this, arguments);
      try { observer.observe(root, observing); } catch (e) {}
      return root;
    };
  }

  if (document.documentElement) scan(document.documentElement);
})();
