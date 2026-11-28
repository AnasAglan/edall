const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const YOUTUBE_ID = /^[A-Za-z0-9_-]{11}$/;

function json(body, status, cors) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...cors, "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" }
  });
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
    "Access-Control-Allow-Methods": "POST, OPTIONS",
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

export async function handleOfflineAuthorization(request, env, fetchImpl = fetch) {
  const origin = request.headers.get("Origin");
  const allowedOrigins = new Set(
    String(env.EDALL_ALLOWED_ORIGINS || "").split(",").map(value => value.trim()).filter(Boolean)
  );
  const cors = corsHeaders(origin, allowedOrigins);

  // Native clients may omit Origin. Browser requests must match the exact origin
  // registered for this isolated Staging or Production Worker.
  if (origin && !allowedOrigins.has(origin)) {
    return json({ error: "Origin is not allowed for this backend." }, 403, cors);
  }
  if (request.method === "OPTIONS") return new Response(null, { status: 204, headers: cors });
  if (request.method !== "POST") return json({ error: "Method not allowed." }, 405, cors);

  const authorization = request.headers.get("Authorization") || "";
  if (!authorization.startsWith("Bearer ") || authorization.length < 47 || authorization.length > 8300) {
    return json({ error: "Authentication required." }, 401, cors);
  }

  const backend = supabaseUrlFromEnv(env);
  const publishableKey = String(env.SUPABASE_PUBLISHABLE_KEY || "").trim();
  if (!backend || !publishableKey || publishableKey.length > 2048) {
    return json({ error: "Authorization backend is not configured." }, 503, cors);
  }

  let body;
  try {
    body = await request.json();
  } catch {
    return json({ error: "Invalid JSON body." }, 400, cors);
  }
  if (!body || typeof body !== "object" || Array.isArray(body)) {
    return json({ error: "Invalid request body." }, 400, cors);
  }

  const courseId = String(body.course_id || "");
  const lessonId = String(body.lesson_id || "");
  const videoId = String(body.video_id || "");
  if (!UUID.test(courseId) || !UUID.test(lessonId) || !YOUTUBE_ID.test(videoId)) {
    return json({ error: "Invalid course, lesson, or video identifier." }, 400, cors);
  }

  const headers = {
    "Authorization": authorization,
    "apikey": publishableKey,
    "Accept": "application/json"
  };
  try {
    const userResponse = await fetchImpl(new URL("/auth/v1/user", backend.origin), {
      method: "GET",
      headers,
      cache: "no-store",
      redirect: "error",
      signal: AbortSignal.timeout(12000)
    });
    const userData = await readJson(userResponse);
    if (!userResponse.ok || !userData?.id || !UUID.test(String(userData.id))) {
      return json({ error: "Invalid or expired session." }, 401, cors);
    }

    const lessonUrl = new URL("/rest/v1/lessons", backend.origin);
    lessonUrl.search = new URLSearchParams({
      select: "id,course_id",
      id: "eq." + lessonId,
      course_id: "eq." + courseId,
      limit: "1"
    }).toString();
    const lessonResponse = await fetchImpl(lessonUrl, {
      method: "GET", headers, cache: "no-store", redirect: "error",
      signal: AbortSignal.timeout(12000)
    });
    const lessonRows = await readJson(lessonResponse);
    if (!lessonResponse.ok || !Array.isArray(lessonRows)) {
      console.warn("Offline lesson entitlement lookup failed", { status: lessonResponse.status });
      return json({ error: "Could not verify lesson access." }, 503, cors);
    }
    if (!lessonRows.some(row => row?.id === lessonId && row?.course_id === courseId)) {
      return json({ error: "This lesson is not available to this account." }, 403, cors);
    }

    const videosUrl = new URL("/rest/v1/lesson_videos", backend.origin);
    videosUrl.search = new URLSearchParams({
      select: "video_url",
      lesson_id: "eq." + lessonId
    }).toString();
    const videosResponse = await fetchImpl(videosUrl, {
      method: "GET", headers, cache: "no-store", redirect: "error",
      signal: AbortSignal.timeout(12000)
    });
    const videoRows = await readJson(videosResponse);
    if (!videosResponse.ok || !Array.isArray(videoRows)) {
      console.warn("Offline video entitlement lookup failed", { status: videosResponse.status });
      return json({ error: "Could not verify video access." }, 503, cors);
    }
    if (!videoRows.some(row => extractAuthorizedYouTubeId(row?.video_url) === videoId)) {
      return json({ error: "This YouTube video is not attached to the authorized lesson." }, 403, cors);
    }

    return json({
      authorized: true,
      user_id: userData.id,
      course_id: courseId,
      lesson_id: lessonId,
      video_id: videoId
    }, 200, cors);
  } catch (error) {
    console.warn("Offline download authorization request failed", {
      error: error instanceof Error ? error.name : "UnknownError"
    });
    return json({ error: "Offline download authorization failed." }, 503, cors);
  }
}

export default {
  fetch(request, env) {
    return handleOfflineAuthorization(request, env);
  }
};
