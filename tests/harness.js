// Opens a page at https://claude.ai/ in Chromium with Shared/style-fix.js injected at document start,
// the way the app injects it, and the app's content rule played by Playwright: the browser's own loads
// of the listed style sheets fail, while the script's fetches of them get the text.
const { chromium } = require("playwright");
const fs = require("fs");
const path = require("path");

const fix = fs.readFileSync(path.join(__dirname, "..", "Shared", "style-fix.js"), "utf8");
// Stands in for PageScripts.styleFixHost: keeps the script's reports for the tests to read.
const host =
  "window.__reports = [];" +
  "window.__claudeStyleFixHost = {" +
  "  report: function (message) { window.__reports.push(message); }," +
  "  fetchText: function () { return Promise.reject(new Error('no app in the tests')); }" +
  "};";

function launch() {
  return chromium.launch();
}

// `sheets` maps each style sheet URL to its text. `page.downloads` counts the script's fetches per URL.
async function openPage(browser, { html, sheets = {}, allSites = false }) {
  const page = await browser.newPage();
  await page.addInitScript(host + (allSites ? "window.__claudeStyleFixHost.allSites = true;" : "") + fix);
  const downloads = {};
  await page.route("**/*", (route) => {
    const request = route.request();
    const url = request.url();
    if (url === "https://claude.ai/") {
      return route.fulfill({ contentType: "text/html", body: html });
    }
    if (url in sheets) {
      if (request.resourceType() === "stylesheet") return route.abort(); // the app's content rule
      downloads[url] = (downloads[url] || 0) + 1;
      return route.fulfill({
        contentType: "text/css",
        body: sheets[url],
        // no-store: a test can make the download slow, and a cached copy would skip that.
        headers: { "access-control-allow-origin": "https://claude.ai", "cache-control": "no-store" },
      });
    }
    return route.abort();
  });
  await page.goto("https://claude.ai/");
  page.downloads = downloads;
  return page;
}

// Waits until the script has reported `count` style sheets fixed or failed, and returns its reports.
async function sheetsDone(page, count) {
  await page.waitForFunction(
    (count) => window.__reports.filter((r) => r.fixed || r.failed).length >= count,
    count,
    { timeout: 30000 }
  );
  return page.evaluate(() => window.__reports);
}

// The text of every <style> in the page, which is where the corrected copies go.
function pageCSS(page) {
  return page.evaluate(() => Array.from(document.querySelectorAll("style"), (s) => s.textContent).join("\n"));
}

// What WebKit on iOS 17.3 crashes on (see Shared/style-fix.js), as it appears before the fix renames it.
const RELATIVE_COLOR = /(^|[^\w-])(rgba?|hsla?|hwb|lab|lch|oklab|oklch|color)\(\s*from\s/i;
const HAS = /:has\(/i;

module.exports = { launch, openPage, sheetsDone, pageCSS, RELATIVE_COLOR, HAS };
