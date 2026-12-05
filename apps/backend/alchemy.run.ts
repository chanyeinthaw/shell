import alchemy from 'alchemy'
import { D1Database, Worker } from 'alchemy/cloudflare'
import { CloudflareStateStore } from 'alchemy/state'
import { build } from 'esbuild'

// Encrypts Alchemy state secrets; deploys can't run without it.
const password = process.env.ALCHEMY_PASSWORD
if (!password) throw new Error('ALCHEMY_PASSWORD is required to deploy')

const app = await alchemy('shell-backend', {
  stage: 'production',
  password,
  stateStore: scope => new CloudflareStateStore(scope, { scriptName: 'shell-alchemy-state' }),
})
await build({
  entryPoints: ['src/browser.ts'],
  bundle: true,
  format: 'esm',
  minify: true,
  outfile: '.generated/auth.txt',
})
const database = await D1Database('identity', {
  name: 'shell-identity',
  migrationsDir: './migrations',
  delete: false,
})
export const api = await Worker('api', {
  name: 'shell-api',
  entrypoint: './src/index.ts',
  compatibilityDate: '2026-12-01',
  compatibilityFlags: ['nodejs_compat'],
  domains: ['shell-api.satslab.xyz'],
  url: false,
  crons: ['17 * * * *'],
  bindings: {
    DB: database,
    ORIGIN: 'https://shell-api.satslab.xyz',
    SIGNING_KEY: alchemy.secret.env('SHELL_SIGNING_KEY'),
  },
})
await app.finalize()
console.log('Shell API: https://shell-api.satslab.xyz')
