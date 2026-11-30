import { readFile } from "node:fs/promises";
import { pathToFileURL } from "node:url";

export function assertProviderRegistryFresh(registry) {
  const failures = [];
  if (registry?.sourcesUpdated?.piped !== true) {
    failures.push("Piped directory was not refreshed");
  }
  if (registry?.sourcesUpdated?.invidious !== true) {
    failures.push("Invidious directory was not refreshed");
  }
  if (registry?.refreshedDaily !== true) {
    const sourceErrors = Array.isArray(registry?.sourceErrors) ? registry.sourceErrors : [];
    failures.push(...(sourceErrors.length ? sourceErrors : ["At least one provider source is stale"]));
  }

  for (const provider of ["piped", "invidious"]) {
    const entries = Array.isArray(registry?.sources?.[provider]) ? registry.sources[provider] : [];
    const playbackReady = entries.some((entry) =>
      entry && (entry.status === "healthy" || entry.status === "degraded")
    );
    if (!playbackReady) {
      failures.push((provider === "piped" ? "Piped" : "Invidious") + " has no playback-ready instances");
    }
  }

  if (failures.length) {
    const uniqueFailures = [...new Set(failures)];
    const details = uniqueFailures.join("; ");
    console.warn(
      "::warning::Provider discovery is incomplete. The refreshed registry will not be published; the current registry remains unchanged. " +
      details
    );
    throw new Error(
      "Provider discovery is incomplete; the refreshed registry was not published:\n - " +
      uniqueFailures.join("\n - ")
    );
  }
  return true;
}

async function main() {
  const raw = await readFile(new URL("../public/video-instances.json", import.meta.url), "utf8");
  const registry = JSON.parse(raw);
  assertProviderRegistryFresh(registry);
  console.log("Both provider directories refreshed with at least one playback-ready instance each.");
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  await main();
}
