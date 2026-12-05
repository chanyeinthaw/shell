/**
 * Builds a mini app and packs it for Shell.
 *
 *   node scripts/pack-app.ts <app> [--out <dir>] [--tag <tag>] [--seed]
 *
 * <app> is a directory, or a name under this repo's apps/ (`pnpm pack:app playground`).
 * Runs the app's `build` script, then writes to --out (default release/<id>):
 *
 *   manifest.json        bundle + sha256, paths relative to the manifest URL
 *   <id>-<version>.zip   the built dist with manifest.json at its root
 *   <icon>               so the host can preview the app before downloading
 *
 * --tag fails unless it equals `v<version>`, so a release can't ship the wrong build.
 * --seed copies the zip into host/Seed so Debug builds of the host install it on launch.
 *
 * Manifest fields come from the app's package.json: `version` plus the `shell` key (id, name, icon, entry,
 * minHostApi, iconBorder, runsInBackground). `minHostApi` defaults to 1; set it to the bridge level the app needs (2 for the camera, 3 for identity, 4 for local storage).
 * `iconBorder: true` draws a hairline around the icon, for icons that blend into the background.
 * `runsInBackground` defaults to false; true retains the session when returning to the home screen.
 * Also used by .github/workflows/release-app.yml for apps in other repos.
 */
import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { copyFileSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { join, resolve } from 'node:path'
import { parseArgs } from 'node:util'

const { positionals, values } = parseArgs({
  allowPositionals: true,
  options: {
    out: { type: 'string' },
    tag: { type: 'string' },
    seed: { type: 'boolean', default: false },
  },
})
const [app] = positionals
if (!app)
  throw new Error('usage: node scripts/pack-app.ts <app> [--out <dir>] [--tag <tag>] [--seed]')

const root = resolve(import.meta.dirname, '..')
const appDir = existsSync(join(app, 'package.json')) ? resolve(app) : join(root, 'apps', app)

interface AppPackage {
  version: string
  shell?: {
    id: string
    name: string
    icon?: string
    entry?: string
    minHostApi?: number
    iconBorder?: boolean
    runsInBackground?: boolean
  }
}
// No Effect Schema here: app repos run this script from a sparse checkout without node_modules.
// The fields used below are checked by hand.
const pkg: AppPackage = JSON.parse(readFileSync(join(appDir, 'package.json'), 'utf8'))
if (!pkg.version) throw new Error(`${appDir}/package.json has no version`)
if (!pkg.shell) throw new Error(`${appDir}/package.json has no "shell" key (id, name, icon)`)
if (values.tag && values.tag !== `v${pkg.version}`) {
  throw new Error(`tag ${values.tag} doesn't match package.json version ${pkg.version}`)
}
const manifest = { minHostApi: 1, runsInBackground: false, ...pkg.shell, version: pkg.version }

execFileSync('pnpm', ['run', 'build'], { cwd: appDir, stdio: 'inherit' })

const dist = join(appDir, 'dist')
writeFileSync(join(dist, 'manifest.json'), JSON.stringify(manifest, null, 2))

const outDir = resolve(values.out ?? join(root, 'release', manifest.id))
const zipName = `${manifest.id}-${pkg.version}.zip`
const zipPath = join(outDir, zipName)
mkdirSync(outDir, { recursive: true })
rmSync(zipPath, { force: true })
// -X drops extra attributes so identical builds produce identical zips.
execFileSync('zip', ['-qrX', zipPath, '.'], { cwd: dist })

const sha256 = createHash('sha256').update(readFileSync(zipPath)).digest('hex')
writeFileSync(
  join(outDir, 'manifest.json'),
  JSON.stringify({ ...manifest, bundle: zipName, sha256 }, null, 2),
)
if (manifest.icon) copyFileSync(join(dist, manifest.icon), join(outDir, manifest.icon))

if (values.seed) copyFileSync(zipPath, join(root, 'host', 'Seed', `${manifest.id}.zip`))

console.log(
  `${manifest.id}@${pkg.version} → ${outDir}\nsha256 ${sha256}${values.seed ? '\nseeded into host/Seed' : ''}`,
)
