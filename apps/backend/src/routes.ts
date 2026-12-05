import { Context, Effect, Layer, Option, Schema } from 'effect'
import * as HttpRouter from 'effect/http/HttpRouter'
import { HttpServerError } from 'effect/http/HttpServerError'
import * as HttpServerRequest from 'effect/http/HttpServerRequest'
import * as HttpServerResponse from 'effect/http/HttpServerResponse'
import {
  AppTokenInput,
  ExchangeInput,
  FlowInput,
  LibraryInput,
  LoginInput,
  RegisterInput,
} from './contracts.ts'
import { now, opaqueToken, sha256, uuid, type Signer } from './Crypto.ts'
import { ApiError, badRequest, signInExpired, unauthorized } from './errors.ts'
import { authorizePage } from './page.ts'
import * as Passkeys from './Passkeys.ts'
import { Store } from './Store.ts'
import * as Sync from './Sync.ts'

/** The API's public URL (`https://shell-api.satslab.xyz` in production): passkey RP, JWT issuer. */
export class PublicOrigin extends Context.Service<PublicOrigin, string>()(
  '@shell/backend/routes/PublicOrigin',
) {}

/** Signs app identity tokens with the `SHELL_SIGNING_KEY` secret. */
export class TokenSigner extends Context.Service<TokenSigner, Signer>()(
  '@shell/backend/routes/TokenSigner',
) {}

const invalidRequest = badRequest('Invalid request')

const AuthorizeQuery = Schema.Struct({
  code_challenge: Schema.String.check(Schema.isPattern(/^[A-Za-z0-9_-]{43}$/)),
  state: Schema.String.check(Schema.isPattern(/^[A-Za-z0-9-]{16,128}$/)),
})
const AppPath = Schema.Struct({ id: Schema.String })

const authorizeQuery = HttpServerRequest.schemaSearchParams(AuthorizeQuery)
const flowBody = HttpServerRequest.schemaBodyJson(FlowInput)
const registerBody = HttpServerRequest.schemaBodyJson(RegisterInput)
const loginBody = HttpServerRequest.schemaBodyJson(LoginInput)
const exchangeBody = HttpServerRequest.schemaBodyJson(ExchangeInput)
const tokenBody = HttpServerRequest.schemaBodyJson(AppTokenInput)
const syncBody = HttpServerRequest.schemaBodyJson(Sync.Input)
const libraryBody = HttpServerRequest.schemaBodyJson(LibraryInput)
const appPath = HttpRouter.schemaPathParams(AppPath)
const decodeAppId = Schema.decodeEffect(AppTokenInput)

/** Any malformed input is the same 400 the native client already handles. */
const parsed = <A, E, R>(input: Effect.Effect<A, E, R>) =>
  Effect.mapError(input, error =>
    error instanceof HttpServerError &&
    error.reason._tag === 'RequestParseError' &&
    error.reason.reason === 'BodyTooLarge'
      ? new ApiError({ status: 413, message: 'Request too large' })
      : invalidRequest,
  )

const json = (body: Parameters<typeof HttpServerResponse.json>[0]) =>
  Effect.orDie(HttpServerResponse.json(body))
const noContent = HttpServerResponse.empty({ status: 204 })

const relyingParty = Effect.gen(function* () {
  return Passkeys.relyingParty(yield* PublicOrigin)
})

// MARK: Sign-in

const authorize = Effect.gen(function* () {
  const query = yield* authorizeQuery.pipe(
    Effect.mapError(() => badRequest('Invalid authorization request')),
  )
  const id = yield* uuid
  yield* (yield* Store).createFlow({
    id,
    pkceChallenge: query.code_challenge,
    state: query.state,
    userId: yield* uuid,
    expiresAt: (yield* now) + 300,
  })
  return HttpServerResponse.html(authorizePage(id))
})

const passkeyOptions = Effect.gen(function* () {
  const { flowId, mode } = yield* parsed(flowBody)
  const store = yield* Store
  const flow = yield* store.findActiveFlow(flowId, yield* now)
  if (Option.isNone(flow)) return yield* signInExpired
  const rp = yield* relyingParty
  const options =
    mode === 'register'
      ? yield* Passkeys.registrationOptions(rp, flow.value.user_id)
      : yield* Passkeys.authenticationOptions(rp)
  yield* store.setFlowChallenge(flowId, options.challenge, mode)
  return yield* json(options)
})

/** Takes a flow once: a ceremony can't be replayed. */
const consumeFlow = Effect.fn('Routes.consumeFlow')(function* (
  id: string,
  mode: 'register' | 'login',
) {
  const flow = yield* (yield* Store).consumeFlow(id, mode, yield* now)
  if (Option.isNone(flow) || flow.value.challenge === null) return yield* signInExpired
  return { ...flow.value, challenge: flow.value.challenge }
})

/** One-minute authorization code, returned to Shell through the `shell://` callback. */
const finishSignIn = Effect.fn('Routes.finishSignIn')(function* (
  flow: { readonly pkce_challenge: string; readonly state: string },
  userId: string,
) {
  const code = yield* opaqueToken
  yield* (yield* Store).createAuthCode(
    yield* sha256(code),
    userId,
    flow.pkce_challenge,
    (yield* now) + 60,
  )
  const callback = new URL('shell://auth/callback')
  callback.searchParams.set('code', code)
  callback.searchParams.set('state', flow.state)
  return yield* json({ callback: callback.toString() })
})

const register = Effect.gen(function* () {
  const { flowId, credential } = yield* parsed(registerBody)
  const flow = yield* consumeFlow(flowId, 'register')
  const passkey = yield* Passkeys.verifyRegistration(
    yield* relyingParty,
    credential,
    flow.challenge,
  )
  yield* (yield* Store).createUser(flow.user_id, passkey)
  return yield* finishSignIn(flow, flow.user_id)
})

const login = Effect.gen(function* () {
  const { flowId, credential } = yield* parsed(loginBody)
  const flow = yield* consumeFlow(flowId, 'login')
  const store = yield* Store
  const stored = yield* store.findPasskey(credential.id)
  if (Option.isNone(stored)) return yield* unauthorized('Passkey not recognized')
  const counter = yield* Passkeys.verifyAuthentication(
    yield* relyingParty,
    credential,
    flow.challenge,
    stored.value,
  )
  yield* store.setPasskeyCounter(stored.value.id, counter)
  return yield* finishSignIn(flow, stored.value.user_id)
})

/** Code + PKCE verifier → 90-day session token. */
const exchange = Effect.gen(function* () {
  const { code, verifier } = yield* parsed(exchangeBody)
  const store = yield* Store
  const userId = yield* store.consumeAuthCode(
    yield* sha256(code),
    yield* sha256(verifier),
    yield* now,
  )
  if (Option.isNone(userId)) return yield* unauthorized('Authorization expired')
  const token = yield* opaqueToken
  const expiresAt = (yield* now) + 90 * 86400
  yield* store.createSession(yield* sha256(token), userId.value, expiresAt)
  return yield* json({ token, user: { id: userId.value }, expiresAt })
})

const jwks = Effect.gen(function* () {
  const { publicKey } = yield* TokenSigner
  return HttpServerResponse.setHeader(
    yield* json({ keys: [publicKey] }),
    'Access-Control-Allow-Origin',
    '*',
  )
})

// MARK: Signed in (/v1)

const BearerToken = /^Bearer ([A-Za-z0-9_-]{43})$/

/** The signed-in session from the `Authorization: Bearer` header. */
const session = Effect.gen(function* () {
  const request = yield* HttpServerRequest.HttpServerRequest
  const token = BearerToken.exec(request.headers.authorization ?? '')?.[1]
  if (!token) return yield* unauthorized('Sign in to Shell')
  const hash = yield* sha256(token)
  const userId = yield* (yield* Store).findSessionUser(hash, yield* now)
  if (Option.isNone(userId)) return yield* unauthorized('Session expired. Sign in again.')
  return { userId: userId.value, hash }
})

const me = Effect.gen(function* () {
  return yield* json({ id: (yield* session).userId })
})

const signOut = Effect.gen(function* () {
  yield* (yield* Store).deleteSession((yield* session).hash)
  return noContent
})

/** Five-minute identity token for one app; the app ID is the audience. */
const appToken = Effect.gen(function* () {
  const { userId } = yield* session
  const { appId } = yield* parsed(tokenBody)
  const { sign } = yield* TokenSigner
  const issuedAt = yield* now
  const expiresAt = issuedAt + 300
  const token = yield* sign({
    iss: yield* PublicOrigin,
    sub: userId,
    aud: appId,
    iat: issuedAt,
    exp: expiresAt,
  })
  return yield* json({ token, expiresAt, user: { id: userId } })
})

const listApps = Effect.gen(function* () {
  const { userId } = yield* session
  return yield* json(yield* (yield* Store).listApps(userId))
})

const saveApp = Effect.gen(function* () {
  const { userId } = yield* session
  const { manifestURL } = yield* parsed(libraryBody)
  const url = URL.parse(manifestURL)
  if (!url || url.protocol !== 'https:' || url.username || url.password) {
    return yield* badRequest('Manifest URL must use HTTPS')
  }
  const { id } = yield* parsed(appPath)
  const { appId } = yield* decodeAppId({ appId: id }).pipe(
    Effect.mapError(() => badRequest('Invalid app ID')),
  )
  yield* (yield* Store).saveApp(userId, appId, url.href)
  return noContent
})

const removeApp = Effect.gen(function* () {
  const { userId } = yield* session
  const { id } = yield* parsed(appPath)
  yield* (yield* Store).removeApp(userId, id)
  return noContent
})

const sync = Effect.gen(function* () {
  const { userId } = yield* session
  const { id } = yield* parsed(appPath)
  const { appId } = yield* parsed(decodeAppId({ appId: id }))
  const request = yield* parsed(syncBody)
  return yield* json(yield* (yield* Sync.Sync).exchange(userId, appId, request))
})

export const layer = Layer.mergeAll(
  HttpRouter.add('GET', '/health', json({ name: 'Shell', status: 'ok' })),
  HttpRouter.add('GET', '/', HttpServerResponse.redirect('/health')),
  HttpRouter.add('GET', '/authorize', authorize),
  HttpRouter.add('POST', '/passkeys/options', passkeyOptions),
  HttpRouter.add('POST', '/passkeys/register', register),
  HttpRouter.add('POST', '/passkeys/login', login),
  HttpRouter.add('POST', '/session/exchange', exchange),
  HttpRouter.add('GET', '/.well-known/jwks.json', jwks),
  HttpRouter.add('POST', '/v1/storage/:id/sync', sync),
  HttpRouter.add('GET', '/v1/me', me),
  HttpRouter.add('DELETE', '/v1/session', signOut),
  HttpRouter.add('POST', '/v1/token', appToken),
  HttpRouter.add('GET', '/v1/apps', listApps),
  HttpRouter.add('PUT', '/v1/apps/:id', saveApp),
  HttpRouter.add('DELETE', '/v1/apps/:id', removeApp),
  HttpRouter.add(
    '*',
    '/*',
    Effect.orDie(HttpServerResponse.json({ error: 'Not found' }, { status: 404 })),
  ),
)
