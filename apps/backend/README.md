# Shell identity API

Cloudflare Worker at `https://shell-api.satslab.xyz`, with D1 for accounts, passkeys, sessions, and the user's app library. Infrastructure is managed by Alchemy 0.94.0. Mini apps keep their own backends and data.

## Sign in

Shell opens `/authorize` in `ASWebAuthenticationSession`. The website offers **Sign In** and **Create Account**, using discoverable passkeys with required user verification. The relying-party ID is `shell-api.satslab.xyz`; changing it prevents existing passkeys from signing in.

The callback contains a one-time, 60-second authorization code and the original state. Shell exchanges the code with its PKCE verifier for a 90-day session, stored in the native Keychain. The session token stays in the host. Challenges and codes are consumed once; stored session tokens are SHA-256 hashes. Sign-out revokes the current session.

Accounts have a stable UUID. There are no passwords, email addresses, or account-recovery mechanisms. Keep access to your passkey provider. Passkeys can sync through iCloud Keychain.

## App identity

Apps that use identity declare `minHostApi: 3` in their `shell` package metadata.

```ts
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
- `ALCHEMY_PASSWORD`
- `ALCHEMY_STATE_TOKEN`
- `SHELL_SIGNING_KEY`, an ES256 private JWK

Alchemy stores encrypted state in the dedicated `shell-alchemy-state` Worker. The app database is `shell-identity`; the public Worker is `shell-api`. D1 migrations are in `migrations/`. The database is retained if the infrastructure resource is removed.

For a manual deployment, provide those environment variables and run:

```sh
pnpm --filter @shell/backend run deploy
```

Do not change the state credentials or signing key during an ordinary deployment. Neither secrets nor generated deployment state belong in Git.
