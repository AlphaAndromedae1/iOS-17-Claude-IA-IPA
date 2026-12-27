const test = require("node:test");
const assert = require("node:assert");
const fs = require("node:fs");
const vm = require("node:vm");

const swift = fs.readFileSync(__dirname + "/../ClaudeWeb/PageScripts.swift", "utf8");
const source = swift.match(/static let errorReporter = #"""\n([\s\S]*?)"""#/)[1];

test("reports an Error passed to console.error, and nothing else", () => {
  const sent = [], logged = [];
  const context = vm.createContext({
    console: { error: (...args) => logged.push(args) },
    location: { host: "claude.ai", pathname: "/new" },
    document: { addEventListener() {} },
    addEventListener() {},
    webkit: { messageHandlers: { pageError: { postMessage: (m) => sent.push(m) } } },
  });
  context.window = context.top = context;
  vm.runInContext(source, context);
  vm.runInContext('console.error("private text"); console.error("private text", new Error("boom"))', context);
  assert.equal(logged.length, 2);
  assert.equal(sent.length, 1);
  assert.equal(sent[0].message, "console.error: boom");
  assert.ok(!JSON.stringify(sent).includes("private text"));
});
