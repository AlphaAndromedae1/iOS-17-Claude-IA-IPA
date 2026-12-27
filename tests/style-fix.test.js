// Tests for Shared/style-fix.js, the iOS 17.3 crash fix the app and the Safari tweak inject into claude.ai.
// Run with: node --test tests/style-fix.test.js   (needs Playwright with Chromium)
const test = require("node:test");
const assert = require("node:assert");
const fs = require("fs");
const path = require("path");
const { launch, openPage, sheetsDone, pageCSS, RELATIVE_COLOR, HAS } = require("./harness");

let browser;
test.before(async () => { browser = await launch(); });
test.after(() => browser.close());

const SHEET = "https://assets-proxy.anthropic.com/claude-ai/v2/assets/v1/test.css";
const CRASHING_CSS = [
  "@layer base { @supports (color: rgb(from red r g b)) { .rel { color: rgb(from red r g b); } } }",
  ".box:has(.inner) { color: red; }",
  ".ok { color: rgb(0, 128, 0); }",
].join("\n");

test("Claude's style sheets are fixed, applied, and downloaded once", async () => {
  const page = await openPage(browser, {
    html: `<link rel="preload" as="style" href="${SHEET}">
           <link rel="stylesheet" href="${SHEET}" onload="window.linkLoaded = true">
           <p class="ok" id="ok">ok</p>`,
    sheets: { [SHEET]: CRASHING_CSS },
  });
  const reports = await sheetsDone(page, 1);
  assert.deepStrictEqual(reports.filter((r) => r.failed), []);

  const css = await pageCSS(page);
  assert.doesNotMatch(css, HAS);
  assert.doesNotMatch(css, RELATIVE_COLOR);
  assert.strictEqual(await page.evaluate(() => getComputedStyle(document.getElementById("ok")).color), "rgb(0, 128, 0)");
  assert.strictEqual(await page.evaluate(() => window.linkLoaded), true, "the page's link should get its load event");
  assert.strictEqual(page.downloads[SHEET], 1, "the preload and the style sheet should share one download");
  await page.close();
});

test("CSS the page adds itself has :has() turned off, and nothing is renamed twice", async () => {
  const page = await openPage(browser, {
    html: `<style id="early">.a:has(.b) { color: red; } .c { color: blue; }</style>`,
  });
  const result = await page.evaluate(() => {
    const added = document.createElement("style");
    added.textContent = ".d:has(.e) { color: red; } .f:-claude-web-unsupported-has(.g) { color: red; }";
    document.head.appendChild(added);
    const sheet = document.getElementById("early").sheet;
    sheet.insertRule(".h:has(.i) { color: red; }", sheet.cssRules.length);
    return { early: Array.from(sheet.cssRules, (r) => r.cssText).join(" "), added: added.textContent };
  });
  assert.doesNotMatch(result.early, HAS, "a <style> already in the page and insertRule");
  assert.match(result.early, /\.c/, "rules without :has() stay");
  assert.doesNotMatch(result.added, HAS, "a <style> a script adds");
  assert.strictEqual(result.added.split("-claude-web-unsupported-has(").length - 1, 2);
  assert.doesNotMatch(result.added, /unsupported-[\w-]*unsupported/);
  await page.close();
});

test("a rule with a :has() in its list is dropped whole, as WebKit on iOS 17.3 does", async () => {
  const page = await openPage(browser, {
    html: `<link rel="stylesheet" href="${SHEET}">
           <style>.from-style, .x:has(.y) { color: rgb(0, 128, 0); }</style>
           <p class="from-file" id="file">file</p><p class="from-style" id="style">style</p>
           <p class="from-script" id="script">script</p><p id="plain">plain</p>`,
    sheets: { [SHEET]: ".from-file, .x:has(.y) { color: rgb(0, 128, 0); }" },
  });
  await sheetsDone(page, 1);
  const result = await page.evaluate(() => {
    const sheet = document.querySelector("style:not([data-claude-web-fixed])").sheet;
    sheet.insertRule(".from-script, .x:has(.y) { color: rgb(0, 128, 0); }", sheet.cssRules.length);
    const color = (id) => getComputedStyle(document.getElementById(id)).color;
    return { colors: ["file", "style", "script", "plain"].map(color), sheet: Array.from(sheet.cssRules, (r) => r.cssText).join(" ") };
  });
  // Nothing in those rules applies, the same as an unstyled paragraph: the whole rule is gone.
  const plain = result.colors[3];
  assert.deepStrictEqual(result.colors.slice(0, 3), [plain, plain, plain], "file, <style>, insertRule");
  const copies = await page.evaluate(() => Array.from(document.querySelectorAll("style[data-claude-web-fixed]"), (s) => s.textContent).join(" "));
  assert.doesNotMatch(result.sheet + copies, HAS);
  await page.close();
});

test("a corrected copy the page removes is put back", async () => {
  const OTHER = SHEET.replace("test.css", "other.css");
  const page = await openPage(browser, {
    html: `<link rel="stylesheet" href="${SHEET}" id="a"><link rel="stylesheet" href="${OTHER}" id="b">
           <p class="ok" id="ok">ok</p><p class="blue" id="blue">blue</p>`,
    sheets: { [SHEET]: CRASHING_CSS, [OTHER]: ".blue { color: rgb(0, 0, 255); }" },
  });
  await sheetsDone(page, 2);
  const colors = () => page.evaluate(() => ["ok", "blue"].map((id) => getComputedStyle(document.getElementById(id)).color));
  assert.deepStrictEqual(await colors(), ["rgb(0, 128, 0)", "rgb(0, 0, 255)"]);

  // The page rebuilds its <head>: one copy removed while its link stays, the other link taken out and put back alone.
  await page.evaluate(() => {
    document.querySelector("style[data-claude-web-fixed$='test.css']").remove();
    const other = document.getElementById("b");
    document.querySelector("style[data-claude-web-fixed$='other.css']").remove();
    other.remove();
    document.head.appendChild(other);
  });
  await sheetsDone(page, 4);
  assert.deepStrictEqual(await colors(), ["rgb(0, 128, 0)", "rgb(0, 0, 255)"], "both copies back");
  assert.strictEqual(await page.evaluate(() => document.querySelectorAll("style[data-claude-web-fixed]").length), 2);
  await page.close();
});

test("a corrected copy follows its link when the page switches the link's media on", async () => {
  const page = await openPage(browser, {
    html: `<link rel="stylesheet" href="${SHEET}" media="not all" id="a"><p class="ok" id="ok">ok</p>`,
    sheets: { [SHEET]: ".ok { color: rgb(0, 128, 0); }" },
  });
  await sheetsDone(page, 1);
  const color = () => page.evaluate(() => getComputedStyle(document.getElementById("ok")).color);
  assert.notStrictEqual(await color(), "rgb(0, 128, 0)", "the copy is off while its link is 'not all'");
  // Async stylesheets start off and are switched on later; the copy has to be switched on with them.
  await page.evaluate(() => { document.getElementById("a").media = "all"; });
  await page.waitForFunction(() => getComputedStyle(document.getElementById("ok")).color === "rgb(0, 128, 0)", null, { timeout: 5000 });
  await page.close();
});

test("the page check does not name a copy switched off because its link is too", async () => {
  const page = await openPage(browser, {
    html: `<link rel="stylesheet" href="${SHEET}" media="not all"><p class="ok">ok</p>`,
    sheets: { [SHEET]: ".ok { color: rgb(0, 128, 0); }" },
  });
  await sheetsDone(page, 1);
  await page.waitForFunction(() => window.__reports.some((r) => r.check), null, { timeout: 20000 });
  const check = await page.evaluate(() => window.__reports.find((r) => r.check));
  assert.deepStrictEqual(check.off, []);
  assert.deepStrictEqual(check.mismatched, []);
  await page.close();
});

test("the page check names a copy switched off while its link is on", async () => {
  const page = await openPage(browser, {
    html: `<link rel="stylesheet" href="${SHEET}"><p class="ok">ok</p>`,
    sheets: { [SHEET]: ".ok { color: rgb(0, 128, 0); }" },
  });
  await sheetsDone(page, 1);
  await page.evaluate(() => document.querySelector("style[data-claude-web-fixed]").setAttribute("media", "not all"));
  await page.waitForFunction(() => window.__reports.some((r) => r.check), null, { timeout: 20000 });
  const check = await page.evaluate(() => window.__reports.find((r) => r.check));
  assert.deepStrictEqual(check.off, ["test.css"]);
  assert.deepStrictEqual(check.mismatched, ["test.css"]);
  await page.close();
});

const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const OTHER = SHEET.replace("test.css", "other.css");
const NEW = SHEET.replace("test.css", "new.css");

test("a corrected copy goes once the page takes its link out", async () => {
  const page = await openPage(browser, {
    html: `<link rel="stylesheet" href="${SHEET}" id="a"><link rel="stylesheet" href="${OTHER}" id="b">
           <p class="ok" id="ok">ok</p><p class="blue" id="blue">blue</p>`,
    sheets: { [SHEET]: ".ok { color: rgb(0, 128, 0); }", [OTHER]: ".blue { color: rgb(0, 0, 255); }" },
  });
  await sheetsDone(page, 2);
  await page.evaluate(() => document.getElementById("a").remove());
  await page.waitForFunction(() => document.querySelectorAll("style[data-claude-web-fixed]").length === 1, null, { timeout: 5000 });
  const result = await page.evaluate(() => ({
    copies: document.querySelectorAll("style[data-claude-web-fixed]").length,
    ok: getComputedStyle(document.getElementById("ok")).color,
    blue: getComputedStyle(document.getElementById("blue")).color,
  }));
  assert.strictEqual(result.copies, 1, "only the copy whose link is still there");
  assert.notStrictEqual(result.ok, "rgb(0, 128, 0)", "the removed sheet's rules stop applying");
  assert.strictEqual(result.blue, "rgb(0, 0, 255)");
  await page.close();
});

test("a link the page takes out and puts back in the same change keeps its copy", async () => {
  const page = await openPage(browser, {
    html: `<link rel="stylesheet" href="${SHEET}" id="a"><p class="ok" id="ok">ok</p>`,
    sheets: { [SHEET]: ".ok { color: rgb(0, 128, 0); }" },
  });
  await sheetsDone(page, 1);
  await page.evaluate(() => { const a = document.getElementById("a"); a.remove(); document.head.appendChild(a); });
  await wait(1500);
  const result = await page.evaluate(() => ({
    copies: document.querySelectorAll("style[data-claude-web-fixed]").length,
    ok: getComputedStyle(document.getElementById("ok")).color,
  }));
  assert.strictEqual(result.copies, 1);
  assert.strictEqual(result.ok, "rgb(0, 128, 0)");
  await page.close();
});

test("a link the page gives a new address gets a copy of that address", async () => {
  const page = await openPage(browser, {
    html: `<link rel="stylesheet" href="${SHEET}" id="a"><p class="ok" id="ok">ok</p>`,
    sheets: { [SHEET]: ".ok { color: rgb(0, 128, 0); }", [NEW]: ".ok { color: rgb(255, 0, 0); }" },
  });
  await sheetsDone(page, 1);
  await page.evaluate(() => { document.getElementById("a").href = "https://assets-proxy.anthropic.com/claude-ai/v2/assets/v1/new.css"; });
  await page.waitForFunction(() => getComputedStyle(document.getElementById("ok")).color === "rgb(255, 0, 0)", null, { timeout: 5000 });
  await page.waitForFunction(() => document.querySelectorAll("style[data-claude-web-fixed]").length === 1, null, { timeout: 5000 });
  const copies = await page.evaluate(() => document.querySelectorAll("style[data-claude-web-fixed]").length);
  assert.strictEqual(copies, 1, "the copy of the old address goes");
  await page.close();
});

test("a replacement at the same address that loads slowly still has no unstyled gap", async () => {
  const page = await openPage(browser, {
    html: `<link rel="stylesheet" href="${SHEET}" id="a"><p class="ok" id="ok">ok</p>`,
    sheets: { [SHEET]: ".ok { color: rgb(0, 128, 0); }" },
  });
  await sheetsDone(page, 1);
  // The replacement's download takes 2.5 s, as it can on a phone's network. Playwright tries the newest route first.
  await page.route(SHEET, async (route) => {
    if (route.request().resourceType() === "stylesheet") return route.abort();  // the app's content rule
    await wait(2500);
    return route.fulfill({
      contentType: "text/css",
      body: ".ok { color: rgb(0, 128, 0); }",
      headers: { "access-control-allow-origin": "https://claude.ai", "cache-control": "no-store" },
    });
  });
  await page.evaluate(() => {
    const a = document.getElementById("a");
    const replacement = document.createElement("link");
    replacement.rel = "stylesheet";
    replacement.href = a.href;
    replacement.id = "b";
    a.replaceWith(replacement);
  });
  await wait(1500);
  const during = await page.evaluate(() => getComputedStyle(document.getElementById("ok")).color);
  assert.strictEqual(during, "rgb(0, 128, 0)", "still styled while the replacement is downloading");

  await page.waitForFunction(() => {
    const copy = document.querySelector("style[data-claude-web-fixed]");
    return !!copy && !!copy.__claudeWebLink && copy.__claudeWebLink.id === "b";
  }, null, { timeout: 15000 });
  await page.waitForFunction(() => document.querySelectorAll("style[data-claude-web-fixed]").length === 1, null, { timeout: 5000 });
  const after = await page.evaluate(() => ({
    copies: document.querySelectorAll("style[data-claude-web-fixed]").length,
    ok: getComputedStyle(document.getElementById("ok")).color,
  }));
  assert.strictEqual(after.copies, 1, "the old copy goes once the new one is in");
  assert.strictEqual(after.ok, "rgb(0, 128, 0)");
  await page.close();
});

test("a link replaced by one at the same address keeps its styles without a gap", async () => {
  const page = await openPage(browser, {
    html: `<link rel="stylesheet" href="${SHEET}" id="a"><p class="ok" id="ok">ok</p>`,
    sheets: { [SHEET]: ".ok { color: rgb(0, 128, 0); }" },
  });
  await sheetsDone(page, 1);
  const straightAway = await page.evaluate(() => {
    const a = document.getElementById("a");
    const replacement = document.createElement("link");
    replacement.rel = "stylesheet";
    replacement.href = a.href;
    replacement.id = "b";
    a.replaceWith(replacement);
    return getComputedStyle(document.getElementById("ok")).color;
  });
  assert.strictEqual(straightAway, "rgb(0, 128, 0)", "styled at once, before the replacement's copy loads");
  await page.waitForFunction(() => {
    const copies = document.querySelectorAll("style[data-claude-web-fixed]");
    return copies.length === 1 && copies[0].__claudeWebLink && copies[0].__claudeWebLink.id === "b";
  }, null, { timeout: 5000 });
  const result = await page.evaluate(() => ({
    copies: document.querySelectorAll("style[data-claude-web-fixed]").length,
    ok: getComputedStyle(document.getElementById("ok")).color,
  }));
  assert.strictEqual(result.copies, 1);
  assert.strictEqual(result.ok, "rgb(0, 128, 0)");
  await page.close();
});

test("the message box placeholder hides once there's text, with :has() still off", async () => {
  // composer.css holds claude.ai's own rules for this, taken from its style sheet.
  const rules = fs.readFileSync(path.join(__dirname, "fixtures", "composer.css"), "utf8");
  const composer = (empty) => `<div data-cds="ChatComposer" id="composer">
      <div data-composer-placeholder id="placeholder">Type / for commands</div>
      <div data-cds="ChatComposerEditor">
        <div id="doc" data-doc-empty="${empty}" contenteditable></div>
        <div data-cds-part="draft-stand-in" id="stand-in">draft</div>
      </div>
      <span id="hint" class="[[data-cds=ChatComposer]:has([data-doc-empty=false])_&amp;]:invisible">hint</span>
    </div>`;
  const page = await openPage(browser, {
    html: `<link rel="stylesheet" href="${SHEET}"><div class="cds-root" id="root">${composer("true")}</div>`,
    sheets: { [SHEET]: rules },
  });
  await sheetsDone(page, 1);
  const css = await pageCSS(page);
  assert.doesNotMatch(css, HAS);
  assert.match(css, /-claude-web-unsupported-has\(\.x\)/, "other :has() rules stay off");

  const visibility = () => page.evaluate(() =>
    ["placeholder", "stand-in", "hint"].map((id) => getComputedStyle(document.getElementById(id)).visibility).join(" "));
  const setDoc = (value) => page.evaluate((value) => document.getElementById("doc").setAttribute("data-doc-empty", value), value);

  assert.strictEqual(await visibility(), "visible visible visible", "empty");
  await setDoc("false");
  assert.strictEqual(await visibility(), "hidden hidden hidden", "after typing");
  await setDoc("true");
  assert.strictEqual(await visibility(), "visible visible visible", "after clearing");

  // claude.ai sometimes redraws the placeholder while you type; the new one must stay hidden too.
  await setDoc("false");
  await page.evaluate(() => {
    const placeholder = document.getElementById("placeholder");
    placeholder.replaceWith(placeholder.cloneNode(true));
  });
  assert.strictEqual(await visibility(), "hidden hidden hidden", "placeholder redrawn while typing");
  await setDoc("true");

  await page.evaluate((html) => {
    document.getElementById("composer").remove();
    document.getElementById("root").insertAdjacentHTML("beforeend", html);
  }, composer("false"));
  assert.strictEqual(await visibility(), "hidden hidden hidden", "a composer that opens with a saved draft");

  await page.evaluate(() => document.getElementById("composer").remove());
  const left = await page.evaluate(() => document.querySelectorAll("[data-claude-web-doc-filled]").length);
  assert.strictEqual(left, 0, "no marks left once the composer has gone");
  await page.close();
});

// Every way a <style> can enter the page must have its CSS rewritten before WebKit parses it.
const INSERT_CSS = ".a{color:rgb(from red r g b)} .b:has(.c){color:red}";
const INSERTION_CASES = [
  ["append(style)", `const s=document.createElement('style'); s.textContent=CSS; document.body.append(s); return s;`],
  ["innerHTML", `const d=document.createElement('div'); d.innerHTML='<style>'+CSS+'</style>'; document.body.append(d); return d.querySelector('style');`],
  ["insertAdjacentHTML", `const d=document.createElement('div'); document.body.append(d); d.insertAdjacentHTML('beforeend','<style>'+CSS+'</style>'); return d.querySelector('style');`],
  ["textContent on connected style", `const s=document.createElement('style'); document.body.append(s); s.textContent=CSS; return s;`],
  ["text appended to connected style", `const s=document.createElement('style'); document.body.append(s); s.appendChild(document.createTextNode(CSS)); return s;`],
  ["replaceChildren(style)", `const s=document.createElement('style'); s.textContent=CSS; document.body.replaceChildren(s); return s;`],
  ["appendChild(fragment with style)", `const f=document.createDocumentFragment(); const s=document.createElement('style'); s.textContent=CSS; f.append(s); document.body.appendChild(f); return s;`],
  ["appendChild(div holding style)", `const d=document.createElement('div'); const s=document.createElement('style'); s.textContent=CSS; d.appendChild(s); document.body.appendChild(d); return s;`],
  ["innerHTML set on a connected style", `const s=document.createElement('style'); document.body.append(s); s.innerHTML=CSS; return s;`],
  ["style filled while detached, then its div appended", `const d=document.createElement('div'); const s=document.createElement('style'); d.appendChild(s); s.textContent=CSS; document.body.appendChild(d); return s;`],
  ["text appended while detached, then its div appended", `const d=document.createElement('div'); const s=document.createElement('style'); d.appendChild(s); s.appendChild(document.createTextNode(CSS)); document.body.appendChild(d); return s;`],
  ["style added by insertAdjacentElement, then its div appended", `const d=document.createElement('div'); const s=document.createElement('style'); s.textContent=CSS; d.insertAdjacentElement('beforeend', s); document.body.appendChild(d); return s;`],
];

test("every insertion path rewrites a <style> before WebKit parses it", async () => {
  const page = await openPage(browser, { html: "<!doctype html><body></body>" });
  for (const [label, body] of INSERTION_CASES) {
    const text = await page.evaluate(
      ([source, css]) => (new Function("CSS", source))(css).textContent,
      [body, INSERT_CSS]
    );
    assert.ok(text.includes("-claude-web-unsupported-rgb(from"), `${label}: relative colour not rewritten`);
    assert.ok(!/(^|[^-\w])rgb\(from/.test(text), `${label}: relative colour left as written`);
    assert.ok(text.includes(":-claude-web-unsupported-has("), `${label}: :has() not rewritten`);
    assert.ok(!text.includes(":has("), `${label}: :has() left as written`);
  }
  await page.close();
});

// A page that requires Trusted Types must still accept its own TrustedHTML: turning it into a string would be
// refused by the page's policy and break the page.
test("a page that requires Trusted Types still accepts its own TrustedHTML", async () => {
  const page = await openPage(browser, {
    html: `<!doctype html><head><meta http-equiv="Content-Security-Policy" content="require-trusted-types-for 'script'; trusted-types ct"></head><body></body>`,
  });
  const text = await page.evaluate(() => {
    const policy = trustedTypes.createPolicy("ct", { createHTML: (s) => s });
    const div = document.createElement("div");
    div.innerHTML = policy.createHTML("<p>hi</p>");
    return div.textContent;
  });
  assert.strictEqual(text, "hi");
  await page.close();
});

test("another host's style sheet is fixed only on a site added in the Safari tweak", async () => {
  const other = "https://github.githubassets.com/assets/a.css";
  const html = `<link rel="stylesheet" href="${other}">`;
  const added = await openPage(browser, { html, sheets: { [other]: CRASHING_CSS }, allSites: true });
  await sheetsDone(added, 1);
  assert.doesNotMatch(await pageCSS(added), HAS);
  await added.close();
  const untouched = await openPage(browser, { html, sheets: { [other]: CRASHING_CSS } });
  await untouched.waitForTimeout(500);
  assert.strictEqual(untouched.downloads[other], undefined);
  await untouched.close();
});
