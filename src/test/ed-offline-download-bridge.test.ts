import { describe, expect, it } from "vitest";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";

const html = readFileSync(resolve(process.cwd(), "public/ed_master.html"), "utf8");
const edgeFunction = readFileSync(
  resolve(process.cwd(), "supabase/functions/authorize-offline-download/index.ts"),
  "utf8",
);
const lessonPolicyMigration = readFileSync(
  resolve(process.cwd(), "supabase/migrations/20261114120000_harden_platform_security.sql"),
  "utf8",
);
const lessonAccessMigration = readFileSync(
  resolve(process.cwd(), "supabase/migrations/20261115113000_enforce_course_and_admin_mfa.sql"),
  "utf8",
);

describe("native encrypted offline library account scoping", () => {
  it("passes the active Supabase session to the platform-specific native library bridge", () => {
    expect(html).toContain("window.openYouTubeOfflineLibrary = async function()");
    expect(html).toContain("const { data, error } = await sb.auth.getSession()");
    expect(html).toContain("const accessToken = session && session.access_token");
    expect(html).toContain("accessToken.length < 40");
    expect(html).toContain("bridge.openOfflineLibrary(userId, accessToken, SUPABASE_URL, SUPABASE_ANON_KEY)");
    expect(html).toContain("bridge.openOfflineLibrary(userId, accessToken, SUPABASE_URL, SUPABASE_ANON_KEY)");
    expect(html).toContain("bridge.openOfflineLibrary(userId)");
    expect(html).toContain('onclick="window.openYouTubeOfflineLibrary()"');
    expect(html).not.toContain('onclick="window.edallDesktop.openOfflineLibrary()"');
  });

  it("offers native downloads on both Windows and Android and hides the browser app-install callout inside the app", () => {
    expect(html).toContain("window.edallDesktop.isDesktop === true");
    expect(html).toContain("nativeOfflineBridgeReady");
    expect(html).toContain("window.edallDesktop.isDesktop === true) {");
    expect(html).toContain("return '<div class=\"ed-video-download-entry\">' + markup + '</div>';");
    expect(html).toContain("window.confirmNativeOfflineDownload");
    expect(html).toContain("window.edallDesktop.getYoutubeFormats");
    expect(html).toContain("downloadOfflineVideo");
    expect(html).toContain("Saved downloads");
    expect(html).toContain("edOfflineDownloadsEntry");
    expect(html).not.toContain("const androidOfflineBridgeReady");
  });

  it("keeps the app-install prompt exclusive to ordinary web browsers", () => {
    expect(html).toContain("window.openVideoAppDownloadModal()");
    expect(html).toContain("if (window.edallDesktop && window.edallDesktop.isDesktop === true)");
    expect(html).toContain("return '<div class=\"ed-video-download-entry\">' + markup + '</div>';");
  });

  it("only exposes native download actions with valid course and lesson identifiers", () => {
    expect(html).toContain("test(String(courseId || ''))");
    expect(html).toContain("test(String(lessonId || ''))");
    expect(html).toContain("nativeOfflineBridgeReady");
  });

  it("does not expose the Learning Hub to student accounts", () => {
    expect(html).toContain("const canUseLearningHub = !!(currentUser && Array.isArray(currentUser.roles)");
    expect(html).toContain("learningHubEntry.style.display = canUseLearningHub ? 'inline-flex' : 'none'");
  });

  it("relies on the platform's existing lesson entitlement RLS policy", () => {
    expect(lessonPolicyMigration).toContain('CREATE POLICY "Entitled users can view lessons"');
    expect(lessonPolicyMigration).toContain("USING (public.can_access_lesson(id))");
    expect(lessonAccessMigration).toContain("CREATE OR REPLACE FUNCTION public.can_access_lesson(_lesson_id uuid)");
    expect(lessonAccessMigration).toContain("e.course_id=c.id AND e.user_id=auth.uid()");
    expect(lessonAccessMigration).toContain("c.price <= 0");
    expect(lessonAccessMigration).toContain("l.is_free = true");
    expect(lessonAccessMigration).toContain("public.has_course_capability(c.id,'content')");
    expect(edgeFunction).toContain('.from("lessons")');
    expect(edgeFunction).toContain('.from("lesson_videos")');
  });

  it("returns the authenticated server-side user id after the lesson/video authorization succeeds", () => {
    expect(edgeFunction).toContain("const { data: userData, error: userError } = await caller.auth.getUser()");
    expect(edgeFunction).toContain("lessonContainsRequestedVideo(videos, videoId)");
    expect(edgeFunction).toContain("user_id: userData.user.id");
    expect(edgeFunction).toContain("authorized: true");
  });

  it("does not block native downloads for lessons hidden from web playback", () => {
    // Native access is not tied to the browser-only playback flag.
    expect(edgeFunction).toContain('.select("id,course_id")');
    expect(edgeFunction).not.toContain('.select("id,course_id,web_playback_enabled")');
    expect(edgeFunction).not.toContain('.eq("web_playback_enabled", true)');
    expect(edgeFunction).toContain("if (!lesson)");
    expect(edgeFunction).toContain("lessonContainsRequestedVideo(videos, videoId)");
  });

  it("uses the caller JWT and does not elevate authorization with a service-role client", () => {
    expect(edgeFunction).toContain('global: { headers: { Authorization: authorization } }');
    expect(edgeFunction).not.toContain("SUPABASE_SERVICE_ROLE_KEY");
    expect(edgeFunction).toContain('.from("lessons")');
    expect(edgeFunction).toContain('.from("lesson_videos")');
    expect(edgeFunction).toContain("const { data: userData, error: userError } = await caller.auth.getUser()");
  });
});
