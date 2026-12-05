import {
  generateAuthenticationOptions,
  generateRegistrationOptions,
  verifyAuthenticationResponse,
  verifyRegistrationResponse,
} from '@simplewebauthn/server'
import { Effect, Result, Schema } from 'effect'
import { Hono } from 'hono'
import { HTTPException } from 'hono/http-exception'
import { bodyLimit } from 'hono/body-limit'
import { base64url, importJWK, SignJWT } from 'jose'
import {
  AppTokenInput,
  ExchangeInput,
  FlowInput,
  LibraryInput,
  LoginInput,
  RegisterInput,
  SigningKey,
} from './contracts.js'
import browserScript from '../.generated/auth.txt'
import { shellIcon } from './shellIcon.js'

const decodeSigningKey = Schema.decodeUnknownSync(Schema.fromJsonString(SigningKey))
const decodeAppTokenInput = Schema.decodeEffect(AppTokenInput)

interface Bindings {
  DB: D1Database
  ORIGIN: string
  SIGNING_KEY: string
}
interface Flow {
  id: string
  pkce_challenge: string
  state: string
  challenge: string
  mode: string
  user_id: string
}
interface StoredPasskey {
  id: string
  user_id: string
  public_key: string
  counter: number
}
const app = new Hono<{ Bindings: Bindings; Variables: { userId: string; sessionHash: string } }>()
const now = () => Math.floor(Date.now() / 1000)
const opaqueToken = () => base64url.encode(crypto.getRandomValues(new Uint8Array(32)))
const hash = async (value: string) =>
  base64url.encode(
    new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(value))),
  )

// Effect Schema validates the JSON boundary; cryptographic verification stays in SimpleWebAuthn.
async function run<A, E>(effect: Effect.Effect<A, E>) {
  const result = await Effect.runPromise(Effect.result(effect))
  if (Result.isFailure(result)) throw result.failure
  return result.success
}
const input = <A>(schema: Schema.Decoder<A>, request: Request) =>
  run(
    Effect.gen(function* () {
      const json = yield* Effect.tryPromise(() => request.json())
      return yield* Schema.decodeUnknownEffect(schema)(json)
    }).pipe(Effect.mapError(() => new HTTPException(400, { message: 'Invalid request' }))),
  )
const verifyPasskey = Effect.fn('Passkeys.verify')(<A>(verify: () => Promise<A>) =>
  Effect.tryPromise({
    try: verify,
    catch: () => new HTTPException(401, { message: 'Passkey verification failed' }),
  }),
)

app.use(
  '*',
  bodyLimit({ maxSize: 65536, onError: c => c.json({ error: 'Request too large' }, 413) }),
)
app.use('*', async (c, next) => {
  await next()
  c.header('Cache-Control', 'no-store')
  c.header('X-Content-Type-Options', 'nosniff')
  c.header('Referrer-Policy', 'no-referrer')
  c.header(
    'Content-Security-Policy',
    "default-src 'none'; script-src 'self'; style-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
  )
})
app.onError((error, c) => {
  if (error instanceof HTTPException) return c.json({ error: error.message }, error.status)
  console.error('Shell request failed', error)
  return c.json({ error: 'Request failed' }, 500)
})
app.get('/health', c => c.json({ name: 'Shell', status: 'ok' }))
app.get('/auth.js', c =>
  c.body(browserScript, 200, { 'Content-Type': 'text/javascript; charset=utf-8' }),
)
app.get('/', c => c.redirect('/health'))

app.get('/authorize', async c => {
  const challenge = c.req.query('code_challenge') ?? ''
  const state = c.req.query('state') ?? ''
  if (!/^[A-Za-z0-9_-]{43}$/.test(challenge) || !/^[A-Za-z0-9-]{16,128}$/.test(state))
    throw new HTTPException(400, { message: 'Invalid authorization request' })
  const id = crypto.randomUUID()
  await c.env.DB.prepare(
    'INSERT INTO auth_flows (id, pkce_challenge, state, user_id, expires_at) VALUES (?, ?, ?, ?, ?)',
  )
    .bind(id, challenge, state, crypto.randomUUID(), now() + 300)
    .run()
  // Shell glyph, a sign-in button and a smaller create-account link. Styled like @shell/ui; nothing starts on load.
  return c.html(
    `<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>Shell</title><style>:root{color-scheme:light;font:16px -apple-system,system-ui,sans-serif;color:#181818;background:#fff}body{margin:0;min-height:100svh;display:grid;place-items:center}main{width:min(340px,86vw);display:grid;justify-items:center;gap:16px;text-align:center}svg{width:120px;height:auto;margin-bottom:24px}button{font:inherit;cursor:pointer;-webkit-tap-highlight-color:transparent}#login{width:100%;height:56px;border:0;border-radius:999px;background:#181818;color:#fff;font-weight:600}#register{border:0;background:none;padding:8px;color:#717680;font-size:14px;font-weight:500}button:disabled{opacity:.4}#error{color:#c4211c;font-size:14px;margin:0;min-height:1.4em}</style><main data-flow="${id}">${shellIcon}<button id="login">Sign in with passkey</button><button id="register">Create account with passkey</button><p id="error" role="alert"></p></main><script type="module" src="/auth.js"></script></html>`,
  )
})
app.post('/passkeys/options', async c => {
  const { flowId, mode } = await input(FlowInput, c.req.raw)
  const flow = await c.env.DB.prepare('SELECT * FROM auth_flows WHERE id = ? AND expires_at > ?')
    .bind(flowId, now())
    .first<Flow>()
  if (!flow)
    throw new HTTPException(400, { message: 'Sign-in expired. Return to Shell and try again.' })
  const rpID = new URL(c.env.ORIGIN).hostname
  const options =
    mode === 'register'
      ? await generateRegistrationOptions({
          rpName: 'Shell',
          rpID,
          userID: new TextEncoder().encode(flow.user_id),
          userName: `Shell ${flow.user_id.slice(0, 8)}`,
          attestationType: 'none',
          authenticatorSelection: { residentKey: 'required', userVerification: 'required' },
        })
      : await generateAuthenticationOptions({ rpID, userVerification: 'required' })
  await c.env.DB.prepare('UPDATE auth_flows SET challenge = ?, mode = ? WHERE id = ?')
    .bind(options.challenge, mode, flowId)
    .run()
  return c.json(options)
})

async function consumeFlow(db: D1Database, id: string, mode: string) {
  const flow = await db
    .prepare(
      'DELETE FROM auth_flows WHERE id = ? AND mode = ? AND challenge IS NOT NULL AND expires_at > ? RETURNING *',
    )
    .bind(id, mode, now())
    .first<Flow>()
  if (!flow)
    throw new HTTPException(400, { message: 'Sign-in expired. Return to Shell and try again.' })
  return flow
}
async function finish(db: D1Database, flow: Flow, userId: string) {
  const code = opaqueToken()
  await db
    .prepare(
      'INSERT INTO auth_codes (hash, user_id, pkce_challenge, expires_at) VALUES (?, ?, ?, ?)',
    )
    .bind(await hash(code), userId, flow.pkce_challenge, now() + 60)
    .run()
  const callback = new URL('shell://auth/callback')
  callback.searchParams.set('code', code)
  callback.searchParams.set('state', flow.state)
  return { callback: callback.toString() }
}
app.post('/passkeys/register', async c => {
  const { flowId, credential } = await input(RegisterInput, c.req.raw)
  const flow = await consumeFlow(c.env.DB, flowId, 'register')
  const result = await run(
    verifyPasskey(() =>
      verifyRegistrationResponse({
        response: credential,
        expectedChallenge: flow.challenge,
        expectedOrigin: c.env.ORIGIN,
        expectedRPID: new URL(c.env.ORIGIN).hostname,
        requireUserVerification: true,
      }),
    ),
  )
  if (!result.verified) throw new HTTPException(401, { message: 'Passkey verification failed' })
  const key = result.registrationInfo.credential
  await c.env.DB.batch([
    c.env.DB.prepare('INSERT INTO users (id) VALUES (?)').bind(flow.user_id),
    c.env.DB.prepare(
      'INSERT INTO passkeys (id, user_id, public_key, counter) VALUES (?, ?, ?, ?)',
    ).bind(key.id, flow.user_id, base64url.encode(key.publicKey), key.counter),
  ])
  return c.json(await finish(c.env.DB, flow, flow.user_id))
})
app.post('/passkeys/login', async c => {
  const { flowId, credential } = await input(LoginInput, c.req.raw)
  const flow = await consumeFlow(c.env.DB, flowId, 'login')
  const key = await c.env.DB.prepare('SELECT * FROM passkeys WHERE id = ?')
    .bind(credential.id)
    .first<StoredPasskey>()
  if (!key) throw new HTTPException(401, { message: 'Passkey not recognized' })
  const result = await run(
    verifyPasskey(() =>
      verifyAuthenticationResponse({
        response: credential,
        expectedChallenge: flow.challenge,
        expectedOrigin: c.env.ORIGIN,
        expectedRPID: new URL(c.env.ORIGIN).hostname,
        requireUserVerification: true,
        credential: {
          id: key.id,
          publicKey: new Uint8Array(base64url.decode(key.public_key)),
          counter: key.counter,
        },
      }),
    ),
  )
  if (!result.verified) throw new HTTPException(401, { message: 'Passkey verification failed' })
  await c.env.DB.prepare('UPDATE passkeys SET counter = ? WHERE id = ?')
    .bind(result.authenticationInfo.newCounter, key.id)
    .run()
  return c.json(await finish(c.env.DB, flow, key.user_id))
})
app.post('/session/exchange', async c => {
  const { code, verifier } = await input(ExchangeInput, c.req.raw)
  const record = await c.env.DB.prepare(
    'DELETE FROM auth_codes WHERE hash = ? AND pkce_challenge = ? AND expires_at > ? RETURNING user_id',
  )
    .bind(await hash(code), await hash(verifier), now())
    .first<{ user_id: string }>()
  if (!record) throw new HTTPException(401, { message: 'Authorization expired' })
  const token = opaqueToken()
  const expiresAt = now() + 90 * 86400
  await c.env.DB.prepare('INSERT INTO sessions (hash, user_id, expires_at) VALUES (?, ?, ?)')
    .bind(await hash(token), record.user_id, expiresAt)
    .run()
  return c.json({ token, user: { id: record.user_id }, expiresAt })
})

app.get('/.well-known/jwks.json', async c => {
  const { kty, crv, x, y } = decodeSigningKey(c.env.SIGNING_KEY)
  const publicKey = { kty, crv, x, y }
  c.header('Access-Control-Allow-Origin', '*')
  return c.json({ keys: [{ ...publicKey, kid: 'shell-1', alg: 'ES256', use: 'sig' }] })
})

app.use('/v1/*', async (c, next) => {
  const token = c.req.header('Authorization')?.match(/^Bearer ([A-Za-z0-9_-]{43})$/)?.[1]
  if (!token) throw new HTTPException(401, { message: 'Sign in to Shell' })
  const sessionHash = await hash(token)
  const session = await c.env.DB.prepare(
    'SELECT user_id FROM sessions WHERE hash = ? AND expires_at > ?',
  )
    .bind(sessionHash, now())
    .first<{ user_id: string }>()
  if (!session) throw new HTTPException(401, { message: 'Session expired. Sign in again.' })
  c.set('userId', session.user_id)
  c.set('sessionHash', sessionHash)
  await next()
})
app.get('/v1/me', c => c.json({ id: c.get('userId') }))
app.delete('/v1/session', async c => {
  await c.env.DB.prepare('DELETE FROM sessions WHERE hash = ?').bind(c.get('sessionHash')).run()
  return c.body(null, 204)
})
app.post('/v1/token', async c => {
  const { appId } = await input(AppTokenInput, c.req.raw)
  const key = await importJWK(decodeSigningKey(c.env.SIGNING_KEY), 'ES256')
  const expiresAt = now() + 300
  const token = await new SignJWT({})
    .setProtectedHeader({ alg: 'ES256', kid: 'shell-1', typ: 'JWT' })
    .setIssuer(c.env.ORIGIN)
    .setSubject(c.get('userId'))
    .setAudience(appId)
    .setIssuedAt()
    .setExpirationTime(expiresAt)
    .sign(key)
  return c.json({ token, expiresAt, user: { id: c.get('userId') } })
})
app.get('/v1/apps', async c => {
  const result = await c.env.DB.prepare(
    'SELECT app_id AS id, manifest_url AS manifestURL FROM installed_apps WHERE user_id = ? ORDER BY app_id',
  )
    .bind(c.get('userId'))
    .all<{ id: string; manifestURL: string }>()
  return c.json(result.results)
})
app.put('/v1/apps/:id', async c => {
  const { manifestURL } = await input(LibraryInput, c.req.raw)
  const url = URL.parse(manifestURL)
  if (!url || url.protocol !== 'https:' || url.username || url.password)
    throw new HTTPException(400, { message: 'Manifest URL must use HTTPS' })
  const { appId } = await run(
    decodeAppTokenInput({ appId: c.req.param('id') }).pipe(
      Effect.mapError(() => new HTTPException(400, { message: 'Invalid app ID' })),
    ),
  )
  await c.env.DB.prepare(
    'INSERT INTO installed_apps (user_id, app_id, manifest_url) VALUES (?, ?, ?) ON CONFLICT (user_id, app_id) DO UPDATE SET manifest_url = excluded.manifest_url',
  )
    .bind(c.get('userId'), appId, url.href)
    .run()
  return c.body(null, 204)
})
app.delete('/v1/apps/:id', async c => {
  await c.env.DB.prepare('DELETE FROM installed_apps WHERE user_id = ? AND app_id = ?')
    .bind(c.get('userId'), c.req.param('id'))
    .run()
  return c.body(null, 204)
})

export default {
  fetch: app.fetch,
  async scheduled(_event: ScheduledController, env: Bindings) {
    await env.DB.batch(
      ['auth_flows', 'auth_codes', 'sessions'].map(table =>
        env.DB.prepare(`DELETE FROM ${table} WHERE expires_at < ?`).bind(now()),
      ),
    )
  },
} satisfies ExportedHandler<Bindings>
