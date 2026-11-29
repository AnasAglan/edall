import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { Script } from "node:vm";

const SITE = process.env.EDALL_PRODUCTION_URL || "https://edall.lovable.app";
function inspectInlineScripts(html) {
  const scripts = [...html.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script\s*>/gi)];
  const failures = [];
  scripts.forEach((match, index) => {
    const attributes = match[1] || "";
    const body = match[2] || "";
    const type = attributes.match(/\btype\s*=\s*["']([^"']+)["']/i)?.[1]?.toLowerCase() || "";
    if (/\bsrc\s*=/.test(attributes) || type === "application/ld+json" || type === "application/json" || type === "module") return;
    try {
      new Script(body, { filename: `Production inline script #${index + 1}` });
    } catch (error) {
      const lines = body.split("\n");
      const stack = String(error.stack || "");
      const stackLine = stack.match(new RegExp("Production inline script #" + (index + 1) + ":(\\d+)"));
      const line = Number(stackLine?.[1] || error.lineNumber || 0);
      failures.push({
        scriptIndex: index + 1,
        type,
        message: error.message,
        line,
        sourceLine: line > 0 ? lines[line - 1]?.slice(0, 240) : null,
        stack: stack.split("\n").slice(0, 4).join("\n")
      });
    }
  });
  return { inlineScriptCount: scripts.length, failures };
}

if (process.env.EDALL_INLINE_ONLY === "1") {
  const localHtml = readFileSync(new URL("../public/ed_master.html", import.meta.url), "utf8");
  const syntax = inspectInlineScripts(localHtml);
  if (syntax.failures.length) {
    console.error("Repository inline script syntax failures: " + JSON.stringify(syntax.failures));
    process.exit(1);
  }
  console.log("Repository inline script syntax passed: " + syntax.inlineScriptCount + " inline blocks");
  process.exit(0);
}

const { chromium } = await import("@playwright/test");
const browser = await chromium.launch({ headless: true });
const page = await browser.newPage({
  viewport: { width: 1440, height: 1000 },
  serviceWorkers: "block"
});
const pageErrors = [];
const consoleErrors = [];
page.on("pageerror", error => pageErrors.push({ message: error.message, stack: error.stack || "" }));
page.on("console", message => {
  if (message.type() === "error") consoleErrors.push({ text: message.text(), location: message.location() });
});

try {
  const sourceResponse = await page.request.get(new URL("/ed_master.html", SITE).toString());
  assert.ok(sourceResponse.ok(), "Published platform source must be readable");
  const sourceHtml = await sourceResponse.text();
  const syntax = inspectInlineScripts(sourceHtml);
  if (syntax.failures.length) {
    console.error("Production inline script syntax failures: " + JSON.stringify(syntax.failures));
    throw new Error("Production contains invalid inline JavaScript; see the script index and source line above.");
  }

  const response = await page.goto(SITE, { waitUntil: "domcontentloaded", timeout: 30000 });
  assert.ok(response && response.ok(), "Production homepage must return a successful response");
  await page.waitForURL(url => url.pathname === "/ed_master.html", { timeout: 15000 });
  await page.waitForSelector("#coursesGrid .card", { state: "visible", timeout: 45000 });

  const result = await page.evaluate(() => ({
    path: location.pathname,
    documentTitle: document.title,
    courseCards: document.querySelectorAll("#coursesGrid .card").length,
    gridText: document.getElementById("coursesGrid")?.innerText?.slice(0, 800) || "",
    loadingOverlayHidden: (() => {
      const overlay = document.getElementById("loadingOverlay");
      return !overlay || getComputedStyle(overlay).display === "none";
    })(),
    appConfigEnvironment: window.ED_APP_CONFIG?.environment || null
  }));

  assert.equal(result.path, "/ed_master.html", "Homepage should redirect to the platform page");
  assert.equal(result.appConfigEnvironment, "production", "Browser must load Production app configuration");
  assert.ok(result.courseCards > 0, "The live browser rendered no course cards");
  assert.ok(result.loadingOverlayHidden, "The platform loading overlay is still visible");
  assert.deepEqual(pageErrors, [], "Production browser page raised JavaScript runtime errors");

  console.log("Production browser course render passed: " + JSON.stringify({ ...result, inlineScriptCount: syntax.inlineScriptCount }));
} catch (error) {
  const context = await page.evaluate(() => ({
    path: location.pathname,
    title: document.title,
    readyState: document.readyState,
    configEnvironment: window.ED_APP_CONFIG?.environment || null,
    configError: window.ED_APP_CONFIG_ERROR || null,
    loadingOverlay: (() => {
      const element = document.getElementById("loadingOverlay");
      return element ? { display: getComputedStyle(element).display, text: element.innerText } : null;
    })(),
    courseGridExists: !!document.getElementById("coursesGrid"),
    courseCards: document.querySelectorAll("#coursesGrid .card").length,
    courseGridText: document.getElementById("coursesGrid")?.innerText?.slice(0, 1200) || ""
  })).catch(() => null);
  console.error("Production browser diagnostic: " + JSON.stringify({ context, pageErrors, consoleErrors }));
  throw error;
} finally {
  await browser.close();
}
