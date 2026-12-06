// The daily check (.github/workflows/claude-ai-check.yml). Downloads the style sheets claude.ai serves
// today, runs the iOS 17 fix on them in Chromium, and fails if:
//  - CSS that crashes iOS 17.3 (relative colours, :has()) gets through the fix, or a sheet can't be fixed;
//  - the message box rules the fix rewires (data-doc-empty) are gone, which means claude.ai changed how
//    it hides the "Type / for commands" placeholder and it may show over typed text again.
// shortcut: only checks the style sheets linked from the page itself, not ones claude.ai's scripts load
// later; if a crash comes from one of those, add it here.
// Run with: node tests/live-check.js
const { launch, openPage, sheetsDone, pageCSS, RELATIVE_COLOR, HAS } = require("./harness");

const PAGE = "https://claude.ai/code";
const OWN_HOST = /(^|\.)(claude\.ai|claude\.com|anthropic\.com)$/i;
const USER_AGENT = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_3_1 like Mac OS X) AppleWebKit/605.1.15 " +
  "(KHTML, like Gecko) Version/17.3.1 Mobile/15E148 Safari/604.1";
// What the fix turns the message box rules into (see MIRRORS in Shared/style-fix.js).
const COMPOSER_RULES = ["[data-claude-web-doc-filled]", ":is([data-claude-web-doc-filled] > *)"];

// Style rules where the fix renamed a :has() but other selectors in the same list don't use it: WebKit
// drops the whole rule, so those other selectors would be lost (keepSelectorsWithoutHas should prevent it).
function rulesLosingSelectors(css) {
  const lost = [];
  for (const match of css.matchAll(/(?:^|[{};])([^{};@][^{};]*)\{/g)) {
    const prelude = match[1];
    if (!prelude.includes("-claude-web-unsupported-has(") || /["']/.test(prelude)) continue;
    const parts = [];
    let depth = 0, from = 0;
    for (let i = 0; i < prelude.length; i++) {
      const c = prelude[i];
      if (c === "\\") i++;
      else if (c === "(" || c === "[") depth++;
      else if (c === ")" || c === "]") depth--;
      else if (c === "," && depth === 0) { parts.push(prelude.slice(from, i)); from = i + 1; }
    }
    parts.push(prelude.slice(from));
    if (parts.some((part) => !part.includes("-claude-web-unsupported-has("))) lost.push(prelude.trim().slice(0, 160));
  }
  return lost;
}

async function download(url) {
  const response = await fetch(url, { headers: { "user-agent": USER_AGENT } });
  if (!response.ok) {
    throw new Error(`${url} answered HTTP ${response.status}` +
      (response.status === 403 ? ". claude.ai may be refusing requests from GitHub's servers." : "."));
  }
  return response.text();
}

async function main() {
  const html = await download(PAGE);
  const urls = [...new Set(Array.from(html.matchAll(/href="([^"]+?\.css(?:\?[^"]*)?)"/g),
    (m) => new URL(m[1].replace(/&amp;/g, "&"), PAGE).href))]
    .filter((url) => OWN_HOST.test(new URL(url).hostname));
  if (urls.length === 0) {
    throw new Error(`No style sheets from Claude's servers on ${PAGE}; claude.ai may have changed how it loads them.`);
  }

  const sheets = {};
  for (const url of urls) sheets[url] = await download(url);

  const browser = await launch();
  try {
    const page = await openPage(browser, {
      html: urls.map((url) => `<link rel="stylesheet" href="${url}">`).join("\n"),
      sheets,
    });
    const reports = await sheetsDone(page, urls.length);
    const css = await pageCSS(page);

    for (const r of reports.filter((r) => r.fixed)) {
      console.log(`${r.fixed.split("/").pop()}: ${(sheets[r.fixed] || "").length} bytes, ` +
        `${r.count} relative colours replaced, ${r.hasCount} :has() turned off`);
    }

    const problems = [];
    for (const r of reports.filter((r) => r.failed)) problems.push(`Couldn't fix ${r.failed}: ${r.error}`);
    if (HAS.test(css)) problems.push(":has() got through the fix.");
    const lost = rulesLosingSelectors(css);
    if (lost.length) {
      problems.push(`${lost.length} rules would lose selectors that don't use :has(), e.g.\n  ${lost.slice(0, 3).join("\n  ")}`);
    }
    if (RELATIVE_COLOR.test(css)) problems.push("A relative colour got through the fix.");
    for (const rule of COMPOSER_RULES) {
      if (!css.includes(rule)) {
        problems.push(`No rule uses ${rule}: claude.ai changed how it hides the message box placeholder ` +
          "(its data-doc-empty rules), so the placeholder may show over typed text again.");
      }
    }
    if (problems.length) {
      console.error("\n" + problems.join("\n"));
      process.exitCode = 1;
    } else {
      console.log("\nAll of claude.ai's style sheets went through the iOS 17 fix cleanly.");
    }
  } finally {
    await browser.close();
  }
}

main().catch((error) => {
  console.error(error.message + (error.cause ? ` (${error.cause.message || error.cause})` : ""));
  process.exitCode = 1;
});
