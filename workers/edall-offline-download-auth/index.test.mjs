import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { handleOfflineAuthorization, extractAuthorizedYouTubeId } from "./index.mjs";

const USER_ID = "11111111-1111-4111-8111-111111111111";
const COURSE_ID = "22222222-2222-4222-8222-222222222222";
const LESSON_ID = "33333333-3333-4333-8333-333333333333";
const VIDEO_ID = "dQw4w9WgXcQ";
const env = {
  SUPABASE_URL: "https://c--staging.lovable.cloud",
  SUPABASE_PUBLISHABLE_KEY: "sb_publishable_public_test_key",
  EDALL_ALLOWED_ORIGINS: "https://id-preview--staging.lovable.app"
};

function response(body, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" }
  });
}

test("only the exact configured browser origins pass CORS", async () => {
  let called = false;
  const result = await handleOfflineAuthorization(new Request("https://worker.test", {
    method: "POST",
    headers: {
      Origin: "https://attacker.example",
      Authorization: "Bearer " + "x".repeat(64),
      "Content-Type": "application/json"
    },
    body: JSON.stringify({ course_id: COURSE_ID, lesson_id: LESSON_ID, video_id: VIDEO_ID })
  }), env, async () => { called = true; return response({}); });
  assert.equal(result.status, 403);
  assert.equal(called, false);
});

test("native requests without Origin still require a valid user JWT", async () => {
  const result = await handleOfflineAuthorization(new Request("https://worker.test", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ course_id: COURSE_ID, lesson_id: LESSON_ID, video_id: VIDEO_ID })
  }), env, async () => response({}));
  assert.equal(result.status, 401);
});

test("authorization verifies the caller and checks lesson plus exact attached video using the caller JWT", async () => {
  const requests = [];
  const fakeFetch = async (input, init) => {
    const url = new URL(String(input));
    requests.push({ url, headers: new Headers(init?.headers) });
    if (url.pathname === "/auth/v1/user") return response({ id: USER_ID });
    if (url.pathname === "/rest/v1/lessons") return response([{ id: LESSON_ID, course_id: COURSE_ID }]);
    if (url.pathname === "/rest/v1/lesson_videos") return response([{ video_url: "https://youtu.be/" + VIDEO_ID }]);
    return response({ error: "unexpected endpoint" }, 404);
  };
  const result = await handleOfflineAuthorization(new Request("https://worker.test", {
    method: "POST",
    headers: {
      Origin: "https://id-preview--staging.lovable.app",
      Authorization: "Bearer " + "x".repeat(64),
      "Content-Type": "application/json"
    },
    body: JSON.stringify({ course_id: COURSE_ID, lesson_id: LESSON_ID, video_id: VIDEO_ID })
  }), env, fakeFetch);
  const body = await result.json();
  assert.equal(result.status, 200);
  assert.equal(body.authorized, true);
  assert.equal(body.user_id, USER_ID);
  assert.equal(body.course_id, COURSE_ID);
  assert.equal(body.lesson_id, LESSON_ID);
  assert.equal(body.video_id, VIDEO_ID);
  assert.equal(requests.length, 3);
  for (const request of requests) {
    assert.equal(request.headers.get("Authorization"), "Bearer " + "x".repeat(64));
    assert.equal(request.headers.get("apikey"), env.SUPABASE_PUBLISHABLE_KEY);
  }
});

test("a video not attached to the requested lesson is denied", async () => {
  const fakeFetch = async input => {
    const url = new URL(String(input));
    if (url.pathname === "/auth/v1/user") return response({ id: USER_ID });
    if (url.pathname === "/rest/v1/lessons") return response([{ id: LESSON_ID, course_id: COURSE_ID }]);
    if (url.pathname === "/rest/v1/lesson_videos") return response([{ video_url: "https://youtu.be/AAAAAAAAAAA" }]);
    return response({}, 404);
  };
  const result = await handleOfflineAuthorization(new Request("https://worker.test", {
    method: "POST",
    headers: {
      Authorization: "Bearer " + "x".repeat(64),
      "Content-Type": "application/json"
    },
    body: JSON.stringify({ course_id: COURSE_ID, lesson_id: LESSON_ID, video_id: VIDEO_ID })
  }), env, fakeFetch);
  assert.equal(result.status, 403);
});

test("YouTube ID extraction accepts only HTTPS YouTube URLs", () => {
  assert.equal(extractAuthorizedYouTubeId("https://youtu.be/" + VIDEO_ID), VIDEO_ID);
  assert.equal(extractAuthorizedYouTubeId("https://www.youtube.com/embed/" + VIDEO_ID), VIDEO_ID);
  assert.equal(extractAuthorizedYouTubeId("http://youtu.be/" + VIDEO_ID), null);
  assert.equal(extractAuthorizedYouTubeId("https://youtube.com.evil.example/watch?v=" + VIDEO_ID), null);
  assert.equal(extractAuthorizedYouTubeId("https://example.com/watch?v=" + VIDEO_ID), null);
});

test("method and malformed bodies fail closed", async () => {
  const get = await handleOfflineAuthorization(new Request("https://worker.test"), env);
  assert.equal(get.status, 405);
  const malformed = await handleOfflineAuthorization(new Request("https://worker.test", {
    method: "POST",
    headers: { Authorization: "Bearer " + "x".repeat(64), "Content-Type": "application/json" },
    body: "{"
  }), env);
  assert.equal(malformed.status, 400);
});

test("authorization requests use AbortController signals", async () => {
  const requests = [];
  const fakeFetch = async (input, init) => {
    const url = new URL(String(input));
    requests.push({ url, signal: init.signal });
    if (url.pathname === "/auth/v1/user") return response({ id: USER_ID });
    if (url.pathname === "/rest/v1/lessons") return response([{ id: LESSON_ID, course_id: COURSE_ID }]);
    if (url.pathname === "/rest/v1/lesson_videos") return response([{ video_url: "https://youtu.be/" + VIDEO_ID }]);
    return response({}, 404);
  };
  const result = await handleOfflineAuthorization(new Request("https://worker.test", {
    method: "POST",
    headers: { Authorization: "Bearer " + "x".repeat(64), "Content-Type": "application/json" },
    body: JSON.stringify({ course_id: COURSE_ID, lesson_id: LESSON_ID, video_id: VIDEO_ID })
  }), env, fakeFetch);
  assert.equal(result.status, 200);
  assert.equal(requests.length, 3);
  for (const request of requests) assert.ok(request.signal instanceof AbortSignal);
});

test("transient upstream TypeErrors are retried and reported as retryable service errors", async () => {
  let calls = 0;
  const originalError = console.error;
  console.error = () => {};
  let result;
  try {
    result = await handleOfflineAuthorization(new Request("https://worker.test", {
      method: "POST",
      headers: { Authorization: "Bearer " + "x".repeat(64), "Content-Type": "application/json" },
      body: JSON.stringify({ course_id: COURSE_ID, lesson_id: LESSON_ID, video_id: VIDEO_ID })
    }), env, async () => {
      calls += 1;
      throw new TypeError("temporary upstream connection failure");
    });
  } finally {
    console.error = originalError;
  }
  const body = await result.json();
  assert.equal(calls, 2);
  assert.equal(result.status, 503);
  assert.equal(body.code, "AUTHORIZATION_UPSTREAM_FAILURE");
  assert.match(body.error, /temporarily unavailable/i);
});

test("health endpoint verifies the same Supabase Auth user endpoint with a deliberately invalid probe token", async () => {
  const result = await handleOfflineAuthorization(new Request("https://worker.test/health"), env, async (input, init) => {
    const url = new URL(String(input));
    assert.equal(url.pathname, "/auth/v1/user");
    assert.equal(init.method, "GET");
    assert.equal(init.headers.apikey, env.SUPABASE_PUBLISHABLE_KEY);
    assert.equal(init.headers.Authorization, "Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInN1YiI6IjExMTExMTExLTExMTEtNDExMS04MTExLTExMTExMTExMTExMSIsImF1ZCI6ImF1dGhlbnRpY2F0ZWQiLCJyb2xlIjoiYXV0aGVudGljYXRlZCIsImV4cCI6NDEwMjQ0NDgwMH0.aW52YWxpZC1zaWduYXR1cmU");
    assert.ok(init.signal instanceof AbortSignal);
    return response({ message: "Invalid token" }, 401);
  });
  const body = await result.json();
  assert.equal(result.status, 200);
  assert.equal(body.status, "ok");
  assert.equal(body.service, "edall-offline-download-auth");
});


test("health endpoint reports the upstream HTTP status without exposing backend details", async () => {
  const result = await handleOfflineAuthorization(new Request("https://worker.test/health"), env, async (input, init) => {
    const url = new URL(String(input));
    assert.equal(url.pathname, "/auth/v1/user");
    assert.equal(init.headers.Authorization, "Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInN1YiI6IjExMTExMTExLTExMTEtNDExMS04MTExLTExMTExMTExMTExMSIsImF1ZCI6ImF1dGhlbnRpY2F0ZWQiLCJyb2xlIjoiYXV0aGVudGljYXRlZCIsImV4cCI6NDEwMjQ0NDgwMH0.aW52YWxpZC1zaWduYXR1cmU");
    return response({ message: "not exposed" }, 405);
  });
  const body = await result.json();
  assert.equal(result.status, 503);
  assert.equal(body.status, "degraded");
  assert.equal(body.upstream_status, 405);
  assert.equal(body.message, undefined);
});

test("health endpoint accepts Lovable Auth's explicit invalid-signature 403 as healthy", async () => {
  const result = await handleOfflineAuthorization(new Request("https://worker.test/health"), env, async (input, init) => {
    const url = new URL(String(input));
    assert.equal(url.pathname, "/auth/v1/user");
    assert.match(init.headers.Authorization, /^Bearer [A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$/);
    return response({
      message: "invalid JWT: unable to parse or verify signature, token signature is invalid: signature is invalid"
    }, 403);
  });
  const body = await result.json();
  assert.equal(result.status, 200);
  assert.equal(body.status, "ok");
  assert.equal(body.service, "edall-offline-download-auth");
});

test("health endpoint reports a sanitized upstream 403 message", async () => {
  const result = await handleOfflineAuthorization(new Request("https://worker.test/health"), env, async (input, init) => {
    const url = new URL(String(input));
    assert.equal(url.pathname, "/auth/v1/user");
    assert.match(init.headers.Authorization, /^Bearer [A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$/);
    return response({ message: "Invalid bearer token" }, 403);
  });
  const body = await result.json();
  assert.equal(result.status, 503);
  assert.equal(body.status, "degraded");
  assert.equal(body.upstream_status, 403);
  assert.equal(body.upstream_message, "Invalid Bearer [redacted]");
});

test("health endpoint reports degraded when the backend cannot be reached", async () => {
  const originalError = console.error;
  console.error = () => {};
  let result;
  try {
    result = await handleOfflineAuthorization(new Request("https://worker.test/health"), env, async () => {
      throw new TypeError("temporary connection failure");
    });
  } finally {
    console.error = originalError;
  }
  const body = await result.json();
  assert.equal(result.status, 503);
  assert.equal(body.status, "degraded");
  assert.equal(body.error_type, "TypeError");
  assert.equal(body.error_message, "temporary connection failure");
});

test("health endpoint tolerates a trailing slash", async () => {
  const result = await handleOfflineAuthorization(new Request("https://worker.test/health/"), env, async (input, init) => {
    const url = new URL(String(input));
    assert.equal(url.pathname, "/auth/v1/user");
    assert.equal(init.headers.Authorization, "Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInN1YiI6IjExMTExMTExLTExMTEtNDExMS04MTExLTExMTExMTExMTExMSIsImF1ZCI6ImF1dGhlbnRpY2F0ZWQiLCJyb2xlIjoiYXV0aGVudGljYXRlZCIsImV4cCI6NDEwMjQ0NDgwMH0.aW52YWxpZC1zaWduYXR1cmU");
    assert.ok(init.signal instanceof AbortSignal);
    return response({ message: "Invalid token" }, 401);
  });
  const body = await result.json();
  assert.equal(result.status, 200);
  assert.equal(body.status, "ok");
});




test("Wrangler enables the fetch_redirect_error compatibility flag for strict upstream requests", () => {
  const config = readFileSync(new URL("../../wrangler.offline-auth.toml", import.meta.url), "utf8");
  assert.match(config, /compatibility_flags\s*=\s*\[\s*"nodejs_compat"\s*,\s*"fetch_redirect_error"\s*\]/);
});
