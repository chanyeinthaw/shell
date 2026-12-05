# Shell identity API

Cloudflare Worker at `https://shell-api.satslab.xyz`, with D1 for accounts, passkeys, sessions, and the user's app library. Infrastructure is managed by Alchemy 2.0.0-beta.88 using Effect-based Worker and D1 bindings. Mini apps can use their own backends or opt into Shell document storage.

## Sign in

Shell opens `/authorize` in `ASWebAuthenticationSession`. The website offers **Sign In** and **Create Account**, using discoverable passkeys with required user verification. The relying-party ID is `shell-api.satslab.xyz`; changing it prevents existing passkeys from signing in.

The callback contains a one-time, 60-second authorization code and the original state. Shell exchanges the code with its PKCE verifier for a 90-day session, stored in the native Keychain. The session token stays in the host. Challenges and codes are consumed once; stored session tokens are SHA-256 hashes. Sign-out revokes the current session.

Accounts have a stable UUID. There are no passwords, email addresses, or account-recovery mechanisms. Keep access to your passkey provider. Passkeys can sync through iCloud Keychain.

## App identity

Apps that use identity declare `minHostApi: 3` in their `shell` package metadata.

```ts
import { Effect } from 'effect'
import { Shell } from '@shell/sdk'

const program = Effect.gen(function* () {
  const shell = yield* Shell.Shell
  const { token } = yield* shell.auth.token
  // call your backend with `Authorization: Bearer ${token}`
}).pipe(Effect.provide(Shell.live))
```

Without Effect, use the Promise API: `import { shell } from '@shell/sdk/promise'`, then `await shell.auth.getToken()`.

`auth.user` gives `Option<{ id }>` (`null` in the Promise API). `auth.token` requires sign-in and returns `{ token, expiresAt, user }`. Tokens expire after five minutes; request another token when needed. The native bridge supplies the app ID. The app cannot request a different audience or access Shell's login session.

An app backend verifies the token's signature, issuer, expiration, and its own app ID as the audience:

```ts
import { createRemoteJWKSet, jwtVerify } from "jose"

const issuer = "https://shell-api.satslab.xyz"
const keys = createRemoteJWKSet(new URL(`${issuer}/.well-known/jwks.json`))
const { payload } = await jwtVerify(token, keys, {
  issuer,
  audience: "dev.chan.notes",
  algorithms: ["ES256"],
})
// payload.sub is the stable Shell user ID.
```

App tokens remain valid until their five-minute expiration after host sign-out. Signing keys must be preserved across deployments; the workflow reads the same key from GitHub Secrets.

## App library

Shell saves each installed app's ID and HTTPS manifest URL under the signed-in account. At startup, sign-in, and **Sync Apps**, it remembers local installs and downloads missing apps from the saved URLs. Pull to refresh also retries library sync. An install that cannot be saved reports an error and is retried by the next library sync.

Removing the Shell host from iOS leaves the server library intact. Signing in on a fresh installation restores the saved apps. **Remove** inside Shell forgets that app from the server library before removing the local copy. Local guest installs can be added to an account at sign-in. Debug seeds have no manifest URL and are not backed up.

The library saves install references, not bundles or app data. Restoration needs working manifest URLs and an internet connection. Each mini app owns its backend and data sync. Local bundles, web data stores, and Keychain entries are separated by account; signing out switches back to the guest library.

## Deploy

Push a `backend-YYYY-MM-DD` tag on a commit in `main`, for example `backend-2026-12-05`. For more deploys the same day, add a counter: `backend-2026-12-05.2`. The backend workflow validates the tag and deploys through Alchemy. Host releases continue to use `v<version>` tags.

The workflow requires these repository secrets:

- `CLOUDFLARE_API_TOKEN`
- `CLOUDFLARE_ACCOUNT_ID`
- `SHELL_SIGNING_KEY`, an ES256 private JWK

Alchemy 2 manages state through its Cloudflare state provider and the API token. It does not use the old `ALCHEMY_PASSWORD` or `ALCHEMY_STATE_TOKEN` secrets. The app database remains `shell-identity`; the public Worker remains `shell-api`. D1 migrations are in `migrations/`. The database is retained if the infrastructure resource is removed.

For a manual deployment, provide those environment variables and run:

```sh
pnpm --filter @shell/backend run deploy --stage production --yes
```

Node 24.11 or newer is required. Other stages use separate Worker and database names and do not bind the production domain.

Before the first Alchemy 2 production deployment, inspect the adoption plan:

```sh
pnpm --filter @shell/backend run plan --stage production --adopt
```

The migration must adopt the existing `shell-api` Worker and `shell-identity` database. It must preserve the signing key, public domain, accounts, and installed-app library. Alchemy 2 imports the existing `d1_migrations` history into `__alchemy_migrations`; it leaves the old history table in place. No schema changes are needed for this rewrite.

Apply that first deployment with `run deploy --stage production --adopt --yes` only after checking the plan. Subsequent deployments and CI omit `--adopt`. Keep the same signing key. Neither secrets nor generated deployment state belong in Git.

## Implementation

`src/worker.ts` declares the Alchemy Worker, Effect HTTP router, configuration, and hourly cleanup trigger. `src/Database.ts` declares the retained D1 resource. `src/Store.ts` uses Alchemy's Effect SQL binding for all queries. `src/routes.ts` implements the existing HTTP contract with Effect; `src/Passkeys.ts` adapts SimpleWebAuthn, and `src/Crypto.ts` handles tokens with Effect-wrapped WebCrypto.

The passkey browser script also uses Effect for HTTP requests and ceremonies. SimpleWebAuthn remains the WebAuthn verifier; there is no Hono router or raw D1 Promise API. Request bodies are limited to 64 KiB, including streamed requests without a `Content-Length` header.

## Document sync

`POST /v1/storage/:appId/sync` uses the native host session. The host supplies the calling app ID. The Effect endpoint accepts a cursor and up to ten mutations, then returns acknowledgements and up to 64 ordered changes, plus a cursor and `hasMore`. The native host bounds request bytes and drains subsequent pages.

`0002_document_sync.sql` adds generic documents, mutation receipts, and an append-only change log. The authenticated user and app scope every query. Each mutation runs as an atomic D1 batch, including rejection or deduplication receipts. Top-level field patches merge independent edits; same-field writes follow server acceptance order. Tombstones reject stale resurrection. Mutation receipts and history are retained in this version. Ten mutations keep a request within D1's free-tier query budget.

The server does not register app schemas or run app-specific migrations. Effect Schema validation stays in the SDK. See [the SDK reference](../../packages/sdk/README.md) for the local SQLite database, sync queue, query API, and failure recovery.
