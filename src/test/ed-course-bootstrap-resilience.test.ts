import { describe, expect, it } from "vitest";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";

const html = readFileSync(resolve(process.cwd(), "public/ed_master.html"), "utf8");
const serviceWorker = readFileSync(resolve(process.cwd(), "public/sw.js"), "utf8");

function getFunction(source: string, marker: string, nextMarker: string) {
  const start = source.indexOf(marker);
  const end = source.indexOf(nextMarker, start + marker.length);
  expect(start, `missing ${marker}`).toBeGreaterThanOrEqual(0);
  expect(end, `missing boundary ${nextMarker}`).toBeGreaterThan(start);
  return source.slice(start, end);
}

describe("ED-ALL public course catalogue startup resilience", () => {
  it("keeps public courses available when the optional course-creators RPC fails", () => {
    const loadData = getFunction(html, "async function loadData()", "function isEdAllNativePlaybackApp()");

    expect(loadData).toContain("loadAllCourseMetadata()");
    expect(loadData).toContain(".catch(error => ({ data: [], error }))");
    expect(loadData).toContain("Could not load public course creators");
    expect(loadData).not.toContain("if (profilesResult.error) throw profilesResult.error;");
  });

  it("falls back to the public courses table if the ranked catalogue RPC fails", () => {
    const loader = getFunction(html, "async function loadAllCourseMetadata()", "async function loadData()");

    expect(loader).toContain("sb.rpc('get_courses_sorted_by_enrollment'");
    expect(loader).toContain("sb.from('courses')");
    expect(loader).toContain(".select('id,title,description,image_url,created_by,created_at,updated_at,price')");
    expect(loader).toContain("enrollment_count: 0");
    expect(loader).toContain("lesson_count: 0");
  });


  it("restores authenticated accounts with a missing profile only from their existing database roles", () => {
    const loader = getFunction(html, "async function loadCurrentUserFromSupabase(authUser)", "async function loadAdminUserDirectory()");

    expect(loader).toContain("if (roles.length === 0)");
    expect(loader).not.toContain("if (!profile || roles.length === 0)");
    expect(loader).toContain("const profileData = profile ||");
    expect(loader).toContain("roles: roles.map(r => r.role)");
    expect(loader).toContain("profile_state: profile ? 'ready' : 'missing'");
    expect(loader).not.toContain("roles: ['student']");
    expect(loader).toContain("if (profile) {");
  });

  it("uses a new PWA shell cache namespace for the repaired release", () => {
    expect(serviceWorker).toContain('const CACHE_NAME = "edall-public-shell-v2"');
  });
});
