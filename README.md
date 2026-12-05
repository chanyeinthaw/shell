# Shell

An iOS host for personal web mini apps. Each app runs in its own WKWebView at `miniapp://<id>/` with an isolated data store, and calls native APIs through `@shell/sdk`.

```
host/            SwiftUI host (XcodeGen spec in host/project.yml)
packages/sdk     @shell/sdk: the bridge as an Effect service, plus Promise wrappers (`@shell/sdk/promise`)
packages/ui      @shell/ui: components, based on World's mini-apps UI kit (MIT)
apps/*           mini apps
apps/backend     Cloudflare identity API and installed-app library
scripts/         pack-app.ts
```

## Commands

```sh
pnpm install
pnpm check                          # format check, lint (warnings fail), typecheck
pnpm fmt                            # format with oxfmt
pnpm host:gen                       # regenerate host/Shell.xcodeproj
pnpm pack:app playground            # release/<id>/{manifest.json, <id>-<version>.zip, icon.png}
pnpm pack:app playground --seed     # also bundle it into Debug host builds
```

Tooling comes from blob-1: vite-plus (`vp`) runs oxfmt and oxlint with the custom rule plugins in `tools/oxlint`, and `effect-tsgo` typechecks with the Effect language service. `packages/ui` is the vendored World UI kit and is excluded from lint.

## SDK

`@shell/sdk` exposes the bridge as the `Shell` Effect service. Every call returns an `Effect` that fails with `ShellError`, absent values are `Option`s, and host events are `Stream`s. `ShellHttpClient.layer` is an Effect `HttpClient` that sends requests through Shell's native networking, so CORS doesn't apply.

```ts
import { Shell, ShellHttpClient } from '@shell/sdk'

const program = Effect.gen(function* () {
  const shell = yield* Shell.Shell
  if (yield* shell.ui.confirm({ title: 'Delete?', destructive: true })) yield* shell.haptics.notify('success')
}).pipe(Effect.provide(Shell.live))
```

Apps without Effect use `import { shell } from '@shell/sdk/promise'`: the same calls as Promises, with `null` for absent values and `shell.on(event, listener)` for events. `effect` is a peer dependency in both cases.

## Install and update

Shell installs from a manifest URL. You can paste the URL in the app or open `shell://install?url=<manifest>`. The manifest's `bundle` can be absolute or relative to the manifest URL. Shell verifies the zip against `sha256`, checks that the `manifest.json` inside the zip has the same id and version, and then swaps the bundle into place. To update, long-press an app's icon and choose Check for Update. Shell re-fetches the same manifest URL. Pull-to-refresh now syncs documents and the installed-app library without checking app versions.

App metadata comes from the app's `package.json`: `version` and the `shell` key (`id`, `name`, `icon`, `entry`, `minHostApi`). Set `minHostApi` to the bridge level the app needs: 1 for the original bridge, 2 for the embedded camera, 3 for Shell identity, 4 for local document storage. Older Shell builds refuse to install apps that need a newer level. Set `iconBorder: true` for an icon that blends into the background, such as a white one; Shell then draws a hairline around it.

## Running apps

The X button returns to the app grid. Apps that opt into background retention keep their session in memory. Tapping a running app's icon resumes the same page without reloading. A blue dot before the app name marks running apps that opted into background retention. Long-press an icon and choose **Close App** to end its session. `shell.app.close()` also ends the session. Updating or removing an app closes its running session.

Apps close by default when you return to the grid or switch apps. Set `shell.runsInBackground` to `true` in the app's `package.json` to keep its session open:

```json
{
  "shell": {
    "id": "example",
    "name": "Example",
    "runsInBackground": true
  }
}
```

The packer copies `runsInBackground` into both manifests. An omitted field or `false` closes the session when you leave it. Sessions last until explicitly closed or Shell exits. They are not restored after a restart. WebKit can throttle hidden pages, and iOS can suspend Shell in the background, so retained sessions do not guarantee continuous JavaScript execution.

Apps receive `visibility` events when shown or hidden, and when Shell enters the foreground or background. Hidden applets pause camera capture while preserving their camera settings and captured photos. Returning to an applet resumes its camera unless another applet has taken it.

## Releasing Shell

Push a `v<version>` tag on a commit in `main`. [release-host.yml](.github/workflows/release-host.yml) builds an unsigned `Shell.ipa` and publishes it with a SideStore source. SideStore signs the IPA with your Apple ID when it installs it, so CI needs no certificate or team. Add this URL as a SideStore source to install Shell and get updates:

```
https://github.com/chanyeinthaw/shell/releases/latest/download/source.json
```

## Mini apps in other repos

Use one app per repo, with a `shell` key in `package.json`:

```json
{
  "version": "1.0.0",
  "shell": { "id": "dev.chan.notes", "name": "Notes", "icon": "icon.png" },
  "dependencies": {
    "effect": "^4.2.0",
    "@shell/sdk": "github:chanyeinthaw/shell#path:/packages/sdk",
    "@shell/ui": "github:chanyeinthaw/shell#path:/packages/ui"
  }
}
```

Release with the reusable workflow:

```yaml
# .github/workflows/release.yml
on: { push: { tags: ["v*"] } }
permissions: { contents: write }
jobs:
  release:
    uses: chanyeinthaw/shell/.github/workflows/release-app.yml@main
```

Push a `v<version>` tag that matches `package.json`, then install in Shell from `https://github.com/<owner>/<repo>/releases/latest/download/manifest.json`. Updates come from the same URL.

## Deep links

`shell://open/<appId>/<path>` opens an app at a route. If the app is already open, it gets an `open` event instead of reloading. Notification taps follow the same route.

## Debugging

Web views are inspectable. Open Safari, then Develop → (device) → the mini app.

## Accounts

Shell opens on a passkey sign-in screen; signing in also creates your account. Shell remembers your installed apps and restores them after sign-in on another installation. Apps receive a stable user ID and short-lived identity tokens through `shell.auth`; their data stays with their own backends. See [the identity API](apps/backend/README.md) for the token contract and deployment instructions.

Backend deployments use `backend-YYYY-MM-DD` tags (or `backend-YYYY-MM-DD.N` for more deploys that day) on `main`, independently of host releases.

## Document storage

`@shell/sdk/storage` provides a schema-validated local document database in iOS Shell, with a durable sync queue backed by Workers and D1. Reads work offline; writes commit locally before syncing. Native, auth, storage, and HTTP APIs have separate SDK import paths. See [the SDK reference](packages/sdk/README.md) for queries, search, observation, conflict rules, and sync status.
