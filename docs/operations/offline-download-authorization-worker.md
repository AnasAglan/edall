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

From the repository root, after reviewing the code and tests:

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
