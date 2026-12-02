const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const YOUTUBE_ID = /^[A-Za-z0-9_-]{11}$/;
const SERVICE_NAME = "edall-offline-download-auth";

function json(body, status, cors) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...cors, "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" }
  });
}

async function fetchWithTimeout(fetchImpl, input, init = {}, timeoutMs = 12000) {
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), timeoutMs);
  try {
    return await fetchImpl(input, { ...init, signal: controller.signal });
  } finally {
    clearTimeout(timeout);
  }
}

async function fetchWithRetry(fetchImpl, input, init = {}, timeoutMs = 12000) {
  let lastError;
  for (let attempt = 0; attempt < 2; attempt += 1) {
    try {
      return await fetchWithTimeout(fetchImpl, input, init, timeoutMs);
    } catch (error) {
      lastError = error;
      if (attempt === 1) throw error;
      await new Promise(resolve => setTimeout(resolve, 250));
    }
  }
  throw lastError;
}

function safeErrorDetails(error) {
  return {
    errorName: error instanceof Error ? error.name : "UnknownError",
    errorMessage: error instanceof Error ? String(error.message || "").slice(0, 180) : "Unknown error"
  };
}

export function extractAuthorizedYouTubeId(value) {
  if (typeof value !== "string" || !value.trim()) return null;
  try {
    const url = new URL(value);
    if (url.protocol !== "https:") return null;
    const host = url.hostname.toLowerCase();
    let id = null;
    if (host === "youtu.be") {
      id = url.pathname.split("/").filter(Boolean)[0] || null;
    } else if (
      host === "youtube.com" || host.endsWith(".youtube.com") ||
      host === "youtube-nocookie.com" || host.endsWith(".youtube-nocookie.com")
    ) {
      id = url.searchParams.get("v");
      if (!id) {
        const match = url.pathname.match(/^\/(?:embed|shorts|live)\/([A-Za-z0-9_-]{11})(?:\/|$)/);
        id = match?.[1] || null;
      }
    }
    return id && YOUTUBE_ID.test(id) ? id : null;
  } catch {
    return null;
  }
}

function corsHeaders(origin, allowedOrigins) {
  const allowed = Boolean(origin && allowedOrigins.has(origin));
  return {
    ...(allowed ? { "Access-Control-Allow-Origin": origin } : {}),
    "Access-Control-Allow-Headers": "authorization, apikey, content-type, accept",
    "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
    "Cache-Control": "no-store",
    "Vary": "Origin"
  };
}

function supabaseUrlFromEnv(env) {
  try {
    const url = new URL(String(env.SUPABASE_URL || ""));
    if (
      url.protocol !== "https:" || url.username || url.password ||
      !(url.hostname.endsWith(".supabase.co") || url.hostname.endsWith(".lovable.cloud")) ||
      url.search || url.hash
    ) return null;
    return url;
  } catch {
    return null;
  }
}

async function readJson(response) {
  try { return await response.json(); } catch { return null; }
}

async function handleHealth(env, fetchImpl, cors) {
  const backend = supabaseUrlFromEnv(env);
  const publishableKey = String(env.SUPABASE_PUBLISHABLE_KEY || "").trim();
  if (!backend || !publishableKey || publishableKey.length > 2048) {
    return json({ status: "misconfigured", service: SERVICE_NAME }, 503, cors);
  }
  try {
    const response = await fetchWithRetry(
      fetchImpl,
      new URL("/auth/v1/user", backend.origin),
      {
        method: "GET",
        headers: {
          Authorization: "Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInN1YiI6IjExMTExMTExLTExMTEtNDExMS04MTExLTExMTExMTExMTExMSIsImF1ZCI6ImF1dGhlbnRpY2F0ZWQiLCJyb2xlIjoiYXV0aGVudGljYXRlZCIsImV4cCI6NDEwMjQ0NDgwMH0.aW52YWxpZC1zaWduYXR1cmU",
          apikey: publishableKey,
          Accept: "application/json"
        },
        cache: "no-store",
        redirect: "error"
      },
      8000
    );
    const upstreamBody = response.status === 403 ? await readJson(response.clone()) : null;
    const candidateMessage = [upstreamBody?.message, upstreamBody?.msg, upstreamBody?.error_description, upstreamBody?.error]
      .find(value => typeof value === "string" && value.trim());
    // This Lovable Cloud Auth deployment reports 403 (rather than 401) when it
    // validates this deliberately invalid-signature JWT. That specific rejection
    // proves /auth/v1/user is reachable and performing JWT verification.
    const expectedInvalidSignatureRejection = response.status === 403 &&
      typeof candidateMessage === "string" &&
      /invalid jwt.*signature.*invalid/i.test(candidateMessage);
    if (response.status !== 401 && !expectedInvalidSignatureRejection) {
      const upstreamMessage = typeof candidateMessage === "string"
        ? candidateMessage
            .replace(/Bearer\s+[^\s,;]+/gi, "Bearer [redacted]")
            .replace(/eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+/g, "[redacted]")
            .slice(0, 180)
        : undefined;
      console.warn("Offline authorization backend health check returned an unexpected status", {
        status: response.status,
        ...(upstreamMessage ? { message: upstreamMessage } : {})
      });
      return json({
        status: "degraded",
        service: SERVICE_NAME,
        upstream_status: response.status,
        ...(upstreamMessage ? { upstream_message: upstreamMessage } : {})
      }, 503, cors);
    }
    return json({ status: "ok", service: SERVICE_NAME }, 200, cors);
  } catch (error) {
    const details = safeErrorDetails(error);
    console.error("Offline authorization backend health check threw", details);
    return json({
      status: "degraded",
      service: SERVICE_NAME,
      error_type: details.errorName,
      error_message: details.errorMessage
    }, 503, cors);
  }
}

export async function handleOfflineAuthorization(request, env, fetchImpl = fetch) {
  const origin = request.headers.get("Origin");
  const allowedOrigins = new Set(
    String(env.EDALL_ALLOWED_ORIGINS || "").split(",").map(value => value.trim()).filter(Boolean)
  );
  const cors = corsHeaders(origin, allowedOrigins);

  if (origin && !allowedOrigins.has(origin)) {
    return json({ code: "ORIGIN_NOT_ALLOWED", error: "Origin is not allowed for this backend." }, 403, cors);
  }
  if (request.method === "OPTIONS") return new Response(null, { status: 204, headers: cors });
  if (request.method === "GET" && /(?:^|\/)health\/?$/i.test(new URL(request.url).pathname)) {
    return handleHealth(env, fetchImpl, cors);
  }
  if (request.method !== "POST") {
    return json({ code: "METHOD_NOT_ALLOWED", error: "Method not allowed." }, 405, cors);
  }

  const authorization = request.headers.get("Authorization") || "";
  if (!authorization.startsWith("Bearer ") || authorization.length < 47 || authorization.length > 8300) {
    return json({ code: "AUTHENTICATION_REQUIRED", error: "Authentication required." }, 401, cors);
  }

  const backend = supabaseUrlFromEnv(env);
  const publishableKey = String(env.SUPABASE_PUBLISHABLE_KEY || "").trim();
  if (!backend || !publishableKey || publishableKey.length > 2048) {
    return json({ code: "AUTHORIZATION_BACKEND_MISCONFIGURED", error: "Authorization backend is not configured." }, 503, cors);
  }

  let body;
  try {
    body = await request.json();
  } catch {
    return json({ code: "INVALID_JSON", error: "Invalid JSON body." }, 400, cors);
  }
  if (!body || typeof body !== "object" || Array.isArray(body)) {
    return json({ code: "INVALID_REQUEST", error: "Invalid request body." }, 400, cors);
  }

  const courseId = String(body.course_id || "");
  const lessonId = String(body.lesson_id || "");
  const videoId = String(body.video_id || "");
  if (!UUID.test(courseId) || !UUID.test(lessonId) || !YOUTUBE_ID.test(videoId)) {
    return json({ code: "INVALID_IDENTIFIERS", error: "Invalid course, lesson, or video identifier." }, 400, cors);
  }

  const headers = { Authorization: authorization, apikey: publishableKey, Accept: "application/json" };
  let stage = "verify_user_session";
  try {
    const userResponse = await fetchWithRetry(
      fetchImpl,
      new URL("/auth/v1/user", backend.origin),
      { method: "GET", headers, cache: "no-store", redirect: "error" }
    );
    const userData = await readJson(userResponse);
    if (userResponse.status === 401 || userResponse.status === 403) {
      return json({ code: "INVALID_SESSION", error: "Invalid or expired session." }, 401, cors);
    }
    if (!userResponse.ok) {
      console.warn("Offline user-session verification returned an upstream error", { status: userResponse.status });
      return json({ code: "AUTH_BACKEND_UNAVAILABLE", error: "Could not verify the ED-ALL account session. Please retry." }, 503, cors);
    }
    if (!userData?.id || !UUID.test(String(userData.id))) {
      return json({ code: "INVALID_SESSION", error: "Invalid or expired session." }, 401, cors);
    }

    stage = "verify_lesson_access";
    const lessonUrl = new URL("/rest/v1/lessons", backend.origin);
    lessonUrl.search = new URLSearchParams({
      select: "id,course_id", id: "eq." + lessonId, course_id: "eq." + courseId, limit: "1"
    }).toString();
    const lessonResponse = await fetchWithRetry(
      fetchImpl, lessonUrl, { method: "GET", headers, cache: "no-store", redirect: "error" }
    );
    const lessonRows = await readJson(lessonResponse);
    if (!lessonResponse.ok || !Array.isArray(lessonRows)) {
      console.warn("Offline lesson entitlement lookup failed", { status: lessonResponse.status });
      return json({ code: "LESSON_LOOKUP_FAILED", error: "Could not verify lesson access. Please retry." }, 503, cors);
    }
    if (!lessonRows.some(row => row?.id === lessonId && row?.course_id === courseId)) {
      return json({ code: "LESSON_NOT_AVAILABLE", error: "This lesson is not available to this account." }, 403, cors);
    }

    stage = "verify_attached_video";
    const videosUrl = new URL("/rest/v1/lesson_videos", backend.origin);
    videosUrl.search = new URLSearchParams({ select: "video_url", lesson_id: "eq." + lessonId }).toString();
    const videosResponse = await fetchWithRetry(
      fetchImpl, videosUrl, { method: "GET", headers, cache: "no-store", redirect: "error" }
    );
    const videoRows = await readJson(videosResponse);
    if (!videosResponse.ok || !Array.isArray(videoRows)) {
      console.warn("Offline video entitlement lookup failed", { status: videosResponse.status });
      return json({ code: "VIDEO_LOOKUP_FAILED", error: "Could not verify video access. Please retry." }, 503, cors);
    }
    if (!videoRows.some(row => extractAuthorizedYouTubeId(row?.video_url) === videoId)) {
      return json({ code: "VIDEO_NOT_ATTACHED", error: "This YouTube video is not attached to the authorized lesson." }, 403, cors);
    }

    return json({
      authorized: true,
      user_id: userData.id,
      course_id: courseId,
      lesson_id: lessonId,
      video_id: videoId
    }, 200, cors);
  } catch (error) {
    console.error("Offline download authorization request failed", { stage, ...safeErrorDetails(error) });
    return json({
      code: "AUTHORIZATION_UPSTREAM_FAILURE",
      error: "Offline download authorization is temporarily unavailable. Please retry in a moment."
    }, 503, cors);
  }
}

export default {
  fetch(request, env) {
    return handleOfflineAuthorization(request, env);
  }
};
