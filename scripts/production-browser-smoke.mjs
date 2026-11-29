import assert from "node:assert/strict";
import { chromium } from "@playwright/test";

const SITE = process.env.EDALL_PRODUCTION_URL || "https://edall.lovable.app";
const browser = await chromium.launch({ headless: true });
const page = await browser.newPage({
  viewport: { width: 1440, height: 1000 },
  serviceWorkers: "block"
});
const pageErrors = [];
page.on("pageerror", error => pageErrors.push(error.message));

try {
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

  console.log("Production browser course render passed: " + JSON.stringify(result));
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
  console.error("Production browser diagnostic: " + JSON.stringify({ context, pageErrors }));
  throw error;
} finally {
  await browser.close();
}
