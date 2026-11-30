import test from "node:test";
import assert from "node:assert/strict";
import { assertProviderRegistryFresh } from "./assert-video-registry-fresh.mjs";
import { discoverPiped, discoverInvidious, discoverInvidiousFromMarkdown, fetchInvidiousDirectory, supportsInvidiousApi, assessSamplePlayback, SAMPLE_VIDEO_IDS, CURATED_INVIDIOUS_INSTANCES, parseHlsPlaylist, verifiedSampleHeights, classifyPlaybackHealth, fetchDirectoryResponse } from "./sync-video-instances.mjs";

test("discovers Piped API hosts from the current public directory table only", () => {
  const markdown = [
    "Instance Name | Instance API URL | Location | CDN | Registered Users",
    "Official | https://pipedapi.example | US | Yes | ![](https://pipedapi.example/registered/badge)",
    "Wrong | https://example.com | US | No | -",
    "HTTP | http://pipedapi.insecure.example | US | No | -",
    "Path | https://pipedapi.example/path | US | No | -",
  ].join("\n");
  assert.deepEqual(discoverPiped(markdown).map((item) => item.url), ["https://pipedapi.example"]);
});

test("keeps only HTTPS entries in the official Invidious list", () => {
  const rows = [
    ["inv.example", { type: "https", uri: "https://inv.example", api: true, cors: true }],
    ["http.example", { type: "http", uri: "http://http.example", api: true }],
    ["path.example", { type: "https", uri: "https://path.example/path", api: true }],
  ];
  assert.deepEqual(discoverInvidious(rows).map((item) => item.url), ["https://inv.example"]);
});

test("probes more than one public sample so one video's restricted formats do not define an instance", () => {
  assert.equal(SAMPLE_VIDEO_IDS.length >= 2, true);
  assert.equal(new Set(SAMPLE_VIDEO_IDS).size, SAMPLE_VIDEO_IDS.length);
});

test("does not mark video-only media as playback-ready without audio", () => {
  const result = assessSamplePlayback({
    mediaProbes: [{ ok: true, status: 206 }],
    audioProbes: [{ ok: false, status: 403 }],
    muxedAudio: false,
  });
  assert.equal(result.playable, false);
  assert.equal(result.audioAvailable, false);
});

test("accepts separate audio/video when both actual media URLs respond", () => {
  const result = assessSamplePlayback({
    mediaProbes: [{ ok: true, status: 206 }],
    audioProbes: [{ ok: true, status: 206 }],
    muxedAudio: false,
  });
  assert.equal(result.playable, true);
  assert.equal(result.audioAvailable, true);
});

test("accepts one verified muxed stream or a valid manifest", () => {
  assert.equal(assessSamplePlayback({
    mediaProbes: [{ ok: true, status: 206 }],
    muxedAudio: true,
  }).playable, true);
  assert.equal(assessSamplePlayback({
    manifestProbes: [{ ok: true, format: "dash", corsAllowed: true }],
  }).playable, true);
});

test("parses HLS master variants and separate audio groups", () => {
  const body = [
    "#EXTM3U",
    '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",URI="audio/index.m3u8"',
    '#EXT-X-STREAM-INF:BANDWIDTH=12000000,RESOLUTION=3840x2160,AUDIO="aud"',
    "video/2160/index.m3u8",
    '#EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=1920x1080,AUDIO="aud"',
    "video/1080/index.m3u8",
  ].join("\n");
  const parsed = parseHlsPlaylist(body, "https://media.example/master.m3u8");
  assert.equal(parsed.variants.length, 2);
  assert.equal(parsed.variants[0].height, 2160);
  assert.equal(parsed.variants[0].url, "https://media.example/video/2160/index.m3u8");
  assert.equal(parsed.audioTracks[0].url, "https://media.example/audio/index.m3u8");
  assert.equal(parsed.variants[0].audioGroup, "aud");
});

test("parses an HLS media playlist to its first actual segment", () => {
  const parsed = parseHlsPlaylist(
    ["#EXTM3U", "#EXT-X-TARGETDURATION:6", "#EXTINF:6,", "segments/0001.ts", "#EXTINF:6,", "segments/0002.ts"].join("\n"),
    "https://media.example/course/index.m3u8",
    720
  );
  assert.equal(parsed.segmentUrl, "https://media.example/course/segments/0001.ts");
});

test("counts only directly probed or manifest-segment-verified resolutions", () => {
  const heights = verifiedSampleHeights({
    videoCandidates: [{ height: 2160 }, { height: 1080 }],
    mediaProbes: [{ ok: false, status: 403 }, { ok: true, status: 206 }],
    manifestProbes: [{ ok: true, format: "hls", heights: [720, 480] }, { ok: false, heights: [4320] }],
  });
  assert.deepEqual(heights, [1080, 720, 480]);
});

test("marks a source healthy only when every sample has verified video and audio", () => {
  assert.equal(classifyPlaybackHealth({
    sampleChecks: [
      { playable: true, audioAvailable: true },
      { playable: true, audioAvailable: true },
    ],
    heights: [1080, 720],
  }), "healthy");
  assert.equal(classifyPlaybackHealth({
    sampleChecks: [
      { playable: true, audioAvailable: true },
      { playable: false, audioAvailable: false },
    ],
    heights: [1080],
  }), "degraded");
  assert.equal(classifyPlaybackHealth({
    sampleChecks: [
      { playable: true, audioAvailable: true },
    ],
    heights: [360],
  }), "degraded");
  assert.equal(classifyPlaybackHealth({
    sampleChecks: [
      { playable: false, audioAvailable: false },
      { playable: false, audioAvailable: false },
    ],
    heights: [],
  }), "unhealthy");
});

test("rejects a server when every media path is blocked", () => {
  const result = assessSamplePlayback({
    mediaProbes: [{ ok: false, status: 403 }],
    audioProbes: [{ ok: false, status: 403 }],
    muxedAudio: false,
  });
  assert.equal(result.playable, false);
});

test("preserves the official directory's API capability flag", () => {
  const entries = discoverInvidious([
    ["api.example", { type: "https", uri: "https://api.example", api: true, cors: true }],
    ["web-only.example", { type: "https", uri: "https://web-only.example", api: false, cors: false }],
  ]);
  assert.equal(entries.find((item) => item.url === "https://api.example").directoryApiListed, true);
  assert.equal(entries.find((item) => item.url === "https://web-only.example").directoryApiListed, false);
  assert.equal(entries.find((item) => item.url === "https://web-only.example").apiProbeCandidate, true);
});

test("probes Invidious API=false entries and only the four currently approved curated Clearnet candidates", () => {
  assert.equal(supportsInvidiousApi({ provider: "invidious", apiListed: false }), false);
  assert.equal(supportsInvidiousApi({ provider: "invidious", apiListed: false, apiProbeCandidate: true }), true);
  assert.equal(supportsInvidiousApi({ provider: "invidious", apiListed: true }), true);
  assert.equal(supportsInvidiousApi({ provider: "piped" }), true);
  assert.deepEqual(CURATED_INVIDIOUS_INSTANCES.map((item) => item.url), [
    "https://inv.nadeko.net",
    "https://invidious.nerdvpn.de",
    "https://yt.chocolatemoo53.com",
    "https://invidious.tiekoetter.com",
  ]);
  assert.ok(CURATED_INVIDIOUS_INSTANCES.every((item) => item.curated && item.apiProbeCandidate));
});


test("retries transient directory network failures and recovers on the next attempt", async () => {
  let calls = 0;
  const response = await fetchDirectoryResponse(
    "https://api.invidious.io/instances.json",
    { Accept: "application/json" },
    async () => {
      calls += 1;
      if (calls < 3) throw new TypeError("fetch failed");
      return { ok: true, status: 200 };
    }
  );
  assert.equal(response.status, 200);
  assert.equal(calls, 3);
});

test("does not retry permanent client errors such as a forbidden directory response", async () => {
  let calls = 0;
  await assert.rejects(
    fetchDirectoryResponse(
      "https://api.invidious.io/instances.json",
      { Accept: "application/json" },
      async () => {
        calls += 1;
        return { ok: false, status: 403 };
      }
    ),
    /Directory fetch failed after 1 attempt: HTTP 403/
  );
  assert.equal(calls, 1);
});

test("retries rate limits and upstream server errors", async () => {
  let calls = 0;
  const response = await fetchDirectoryResponse(
    "https://api.invidious.io/instances.json",
    { Accept: "application/json" },
    async () => {
      calls += 1;
      if (calls === 1) return { ok: false, status: 503 };
      return { ok: true, status: 200 };
    }
  );
  assert.equal(response.status, 200);
  assert.equal(calls, 2);
});


test("daily provider refresh reports a stale registry while preserving last-known providers", () => {
  const stale = {
    refreshedDaily: false,
    sourcesUpdated: { piped: true, invidious: false },
    sourceErrors: ["Invidious source: fetch failed"]
  };
  assert.throws(() => assertProviderRegistryFresh(stale), /Invidious directory was not refreshed/);
  assert.throws(() => assertProviderRegistryFresh(stale), /Invidious source: fetch failed/);
});

test("daily provider refresh accepts only a complete dual-source update with playable instances for both providers", () => {
  assert.equal(assertProviderRegistryFresh({
    refreshedDaily: true,
    sourcesUpdated: { piped: true, invidious: true },
    sources: {
      piped: [{ url: "https://piped.example", status: "healthy" }],
      invidious: [{ url: "https://invidious.example", status: "degraded" }]
    },
    sourceErrors: []
  }), true);
});

test("daily provider refresh rejects a provider when none of its instances is playback-ready", () => {
  assert.throws(() => assertProviderRegistryFresh({
    refreshedDaily: true,
    sourcesUpdated: { piped: true, invidious: true },
    sources: {
      piped: [{ url: "https://piped.example", status: "degraded" }],
      invidious: [
        { url: "https://invidious-one.example", status: "unhealthy" },
        { url: "https://invidious-two.example", status: "unhealthy" }
      ]
    },
    sourceErrors: []
  }), /Invidious has no playback-ready instances/);
});

test("daily provider refresh rejects Piped when none of its instances is playback-ready", () => {
  assert.throws(() => assertProviderRegistryFresh({
    refreshedDaily: true,
    sourcesUpdated: { piped: true, invidious: true },
    sources: {
      piped: [{ url: "https://piped-one.example", status: "unhealthy" }],
      invidious: [{ url: "https://invidious.example", status: "healthy" }]
    },
    sourceErrors: []
  }), /Piped has no playback-ready instances/);
});


test("uses only the official public Clearnet section of Invidious documentation as the fallback source", () => {
  const markdown = [
    "# Invidious Instances",
    "## Instances API",
    "## List of public Invidious Instances (sorted from oldest to newest):",
    "* [inv.nadeko.net](https://inv.nadeko.net) - official public node",
    "* [invidious.nerdvpn.de](https://invidious.nerdvpn.de) - official public node",
    "* [yt.chocolatemoo53.com](https://yt.chocolatemoo53.com) - official public node",
    "* [invidious.tiekoetter.com](https://invidious.tiekoetter.com) - official public node",
    "### Tor Onion Services:",
    "* [mirror.onion](http://mirror.onion) - onion only",
    "### I2P Eepsites:",
    "* [mirror.i2p](http://mirror.i2p) - I2P only",
    "### Yggdrasil Network:",
    "* [inv-ygg.nadeko.net](https://inv-ygg.nadeko.net) - overlay network only",
    "## Rules to have your instance in this list:",
    "* [not-an-instance.example](https://not-an-instance.example)"
  ].join("\n");

  const entries = discoverInvidiousFromMarkdown(markdown);
  assert.deepEqual(entries.map((item) => item.url), [
    "https://inv.nadeko.net",
    "https://invidious.nerdvpn.de",
    "https://yt.chocolatemoo53.com",
    "https://invidious.tiekoetter.com"
  ]);
  assert.ok(entries.every((item) =>
    item.official === true &&
    item.apiProbeCandidate === true &&
    item.source === "official-documentation-fallback"
  ));
});

test("does not accept unlisted links outside the Invidious public-instance section", () => {
  assert.deepEqual(discoverInvidiousFromMarkdown(
    "# Invidious\n* [other](https://other.example)\n## Rules\n* [extra](https://extra.example)"
  ), []);
});


test("merges official documentation candidates even when the API returns a non-empty older list", async () => {
  let docsCalled = false;
  const instances = await fetchInvidiousDirectory({
    fetchApi: async () => [
      ["api.example", { type: "https", uri: "https://api.example", api: true, cors: true }]
    ],
    fetchDocs: async () => {
      docsCalled = true;
      return "## List of public Invidious Instances\n* [fallback.example](https://fallback.example)";
    }
  });
  assert.deepEqual(instances.map((item) => item.url), [
    "https://fallback.example"
  ]);
  assert.equal(docsCalled, true);
  assert.equal(instances[0].official, true);
  assert.equal(instances[0].apiListed, false);
});

test("filters API-only Invidious hosts through the known-approved list when documentation is unavailable", async () => {
  const instances = await fetchInvidiousDirectory({
    fetchApi: async () => [
      ["inv.nadeko.net", { type: "https", uri: "https://inv.nadeko.net", api: true, cors: true }],
      ["untrusted.example", { type: "https", uri: "https://untrusted.example", api: true, cors: true }]
    ],
    fetchDocs: async () => { throw new Error("temporary documentation outage"); }
  });
  assert.deepEqual(instances.map((item) => item.url), [
    "https://inv.nadeko.net"
  ]);
  assert.equal(instances[0].apiListed, true);
});

test("falls back to the official Invidious documentation after the API fails", async () => {
  let docsCalled = false;
  const instances = await fetchInvidiousDirectory({
    fetchApi: async () => { throw new Error("simulated API network failure"); },
    fetchDocs: async () => {
      docsCalled = true;
      return [
        "## List of public Invidious Instances",
        "* [inv.nadeko.net](https://inv.nadeko.net)",
        "* [invidious.nerdvpn.de](https://invidious.nerdvpn.de)",
        "### Tor Onion Services:",
        "* [not-public-clearnet.onion](http://not-public-clearnet.onion)"
      ].join("\n");
    }
  });
  assert.equal(docsCalled, true);
  assert.deepEqual(instances.map((item) => item.url), [
    "https://inv.nadeko.net",
    "https://invidious.nerdvpn.de"
  ]);
  assert.ok(instances.every((item) =>
    item.official === true &&
    item.apiProbeCandidate === true &&
    item.source === "official-documentation-fallback"
  ));
});
