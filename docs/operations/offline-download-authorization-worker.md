# ED-ALL offline-download authorization Worker

This Worker is a Cloudflare-hosted alternative transport for the existing
`authorize-offline-download` check. It intentionally uses only the caller's
Supabase JWT and the project's public Publishable/anon key. It never stores or
uses a service-role key.

## Environments

- Production: `edall-offline-download-auth`
- Staging: `edall-offline-download-auth-staging`

The Wrangler configuration keeps separate Supabase URLs, public keys and exact
browser-origin allowlists. Native clients may omit Origin but must still present
an active user JWT; browser requests are restricted to the matching ED-ALL app
origin. RLS is enforced by Supabase on every lesson and video read.

## Deploy

Production and Staging Worker deployments are automated by `.github/workflows/test-offline-auth-worker.yml` after authorization unit tests pass on a push to `main`. The workflow deploys Staging first, retries its backend health probe briefly to allow Worker version propagation, verifies origin isolation, and only then deploys Production. Pull-request runs never deploy either environment.

For deliberate manual recovery from the repository root:

```powershell
npx wrangler deploy --config wrangler.offline-auth.toml --env staging
npx wrangler deploy --config wrangler.offline-auth.toml
```

Deploy Staging first and verify allowed/denied entitlements with real Staging
accounts. Deploy Production only after Staging validation. The deployment
identifiers use the account's workers.dev subdomain.

## Request

POST JSON body: `course_id`, `lesson_id`, `video_id`. Required header:
`Authorization: Bearer <user access token>`; `apikey` may also be sent by
clients for parity with the Supabase Edge Function contract. The Worker validates
the session via `/auth/v1/user`, then reads the lesson and attached video with
the same caller JWT so the backend's RLS policies remain authoritative.

## Current consumers

- Windows desktop (Electron) calls the Production Worker directly with the current user's short-lived bearer token and the exact course, lesson, and video IDs. The Worker owns the Production backend URL and publishable key.
- The Worker is separate from the public course-catalog loading path. It does not route desktop playback through Piped or Invidious; the desktop still uses yt-dlp.
- The Android native application source is not part of this repository. The Android/NewPipe app must be updated in its own source repository before this Worker can be considered an Android integration.
- The GitHub smoke workflow checks both environments: Production accepts only the Production origin and rejects Staging; Staging accepts only Staging and rejects Production. Unauthenticated requests remain rejected.

