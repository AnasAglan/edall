import vm from "node:vm";
import assert from "node:assert/strict";

const SITE = process.env.EDALL_PRODUCTION_URL || "https://edall.lovable.app";
const EXPECTED_PROJECT_ID = "iuaddjoofgrirzslzqfy";
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));

async function request(url, init = {}) {
  return fetch(url, { ...init, signal: AbortSignal.timeout(15000) });
}

async function verifyOnce() {
  const [pageResponse, configResponse, workerCacheResponse] = await Promise.all([
    request(new URL("/ed_master.html", SITE)),
    request(new URL("/ed-app-config.js?v=20261129-2", SITE)),
    request(new URL("/sw.js", SITE))
  ]);
  assert.equal(pageResponse.status, 200, "Production platform HTML must return HTTP 200");
  assert.equal(configResponse.status, 200, "Versioned Production app config must return HTTP 200");
  assert.equal(workerCacheResponse.status, 200, "Production service worker must return HTTP 200");

  const [html, configSource, serviceWorker] = await Promise.all([
    pageResponse.text(),
    configResponse.text(),
    workerCacheResponse.text()
  ]);
  assert.ok(html.length > 100000, "Production platform HTML is unexpectedly short");
  assert.ok(html.includes('id="mainPage"') && html.includes('id="coursesGrid"'), "Public course catalogue shell is missing");
  assert.ok(html.includes('<\\/script></body></html>'), "Certificate popup must not terminate the main inline script");
  assert.ok(html.includes('/ed-app-config.js?v=20261129-2'), "HTML is not referencing the repaired versioned config");
  assert.ok(serviceWorker.includes('const CACHE_NAME = "edall-public-shell-v2"'), "PWA shell cache was not advanced");

  const sandbox = { window: {} };
  vm.runInNewContext(configSource, sandbox, { timeout: 1000 });
  const config = sandbox.window.ED_APP_CONFIG;
  assert.ok(config, "ED_APP_CONFIG was not initialized");
  assert.equal(config.environment, "production", "The published site must use Production config");
  assert.equal(config.projectId, EXPECTED_PROJECT_ID, "Published app config points at an unexpected Supabase project");
  assert.ok(config.supabaseUrl.startsWith("https://"), "Supabase URL must use HTTPS");
  assert.ok(typeof config.supabasePublishableKey === "string" && config.supabasePublishableKey.length > 20, "Publishable key is missing");
  assert.ok(config.assistantUrl?.includes("edall-assistant.anasaglan2011.workers.dev"), "Production assistant Worker is not configured");
  assert.ok(config.extractorUrl?.includes("edall-invidious-extractor.anasaglan2011.workers.dev"), "Production extractor Worker is not configured");
  assert.ok(config.mediaProxyUrl?.includes("edall-video-media-proxy.anasaglan2011.workers.dev"), "Production media proxy Worker is not configured");

  // The key is intentionally public/publishable. Never print it or any response headers.
  const headers = {
    apikey: config.supabasePublishableKey,
    Authorization: "Bearer " + config.supabasePublishableKey,
    "Content-Type": "application/json",
    Accept: "application/json"
  };
  const [rankedResponse, directResponse, creatorsResponse] = await Promise.all([
    request(new URL("/rest/v1/rpc/get_courses_sorted_by_enrollment", config.supabaseUrl), {
      method: "POST",
      headers,
      body: JSON.stringify({ _offset: 0, _limit: 50 })
    }),
    request(new URL("/rest/v1/courses?select=id&limit=50", config.supabaseUrl), { headers }),
    request(new URL("/rest/v1/rpc/get_course_creators_public", config.supabaseUrl), {
      method: "POST",
      headers,
      body: "{}"
    })
  ]);

  assert.equal(rankedResponse.status, 200, "Ranked course RPC must be readable by the public client");
  assert.equal(directResponse.status, 200, "Public course table fallback must be readable by the public client");
  const rankedRows = await rankedResponse.json();
  const directRows = await directResponse.json();
  assert.ok(Array.isArray(rankedRows) && rankedRows.length > 0, "Ranked course RPC returned no courses");
  assert.ok(Array.isArray(directRows) && directRows.length > 0, "Public courses table returned no courses");

  let creatorsCount = null;
  if (creatorsResponse.ok) {
    const creators = await creatorsResponse.json();
    creatorsCount = Array.isArray(creators) ? creators.length : null;
  } else {
    console.warn("Optional public-creators RPC returned HTTP " + creatorsResponse.status + "; the catalogue must remain available regardless.");
  }

  return {
    htmlBytes: Buffer.byteLength(html),
    courseCountFromRankedRpc: rankedRows.length,
    courseCountFromDirectTable: directRows.length,
    publicCreatorCount: creatorsCount,
    serviceWorkerCache: "v2"
  };
}

let lastError;
for (let attempt = 1; attempt <= 12; attempt += 1) {
  try {
    const result = await verifyOnce();
    console.log("Production site smoke test passed: " + JSON.stringify(result));
    process.exit(0);
  } catch (error) {
    lastError = error;
    console.warn("Production site smoke attempt " + attempt + "/12 failed: " + (error?.message || error));
    if (attempt < 12) await sleep(10000);
  }
}

console.error("Production site smoke test failed after 12 read-only attempts: " + (lastError?.message || lastError));
process.exit(1);
