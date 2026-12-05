import * as Cloudflare from '@alchemy.run/cloudflare'
import * as SQL from '@alchemy.run/cloudflare/D1/SQL'
import { Stack } from 'alchemy'
import { ByteSize, Cause, Config, Effect, Layer, Schema } from 'effect'
import * as HttpIncomingMessage from 'effect/http/HttpIncomingMessage'
import * as HttpRouter from 'effect/http/HttpRouter'
import * as HttpServerRequest from 'effect/http/HttpServerRequest'
import * as HttpServerResponse from 'effect/http/HttpServerResponse'
import { makeSigner, now } from './Crypto.ts'
import { Database } from './Database.ts'
import { ApiError } from './errors.ts'

import { physicalName, productionStage } from './names.ts'
import * as Routes from './routes.ts'
import * as Store from './Store.ts'
import * as Sync from './Sync.ts'

const isApiError = Schema.is(ApiError)
const maxBodyBytes = 262_144

const securityHeaders = {
  'Cache-Control': 'no-store',
  'X-Content-Type-Options': 'nosniff',
  'Referrer-Policy': 'no-referrer',
  'Content-Security-Policy':
    "default-src 'none'; script-src 'self'; style-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
}

const errorResponse = (status: number, error: string) =>
  Effect.orDie(HttpServerResponse.json({ error }, { status }))

/** Reject declared oversized bodies early; MaxBodySize also caps streamed body reads. */
const limitBody = <E, R>(app: Effect.Effect<HttpServerResponse.HttpServerResponse, E, R>) =>
  Effect.gen(function* () {
    const request = yield* HttpServerRequest.HttpServerRequest
    const length = Number(request.headers['content-length'] ?? 0)
    if (length > maxBodyBytes) return yield* errorResponse(413, 'Request too large')
    return yield* app
  })

/** `ApiError` → `{ error }` with its status; unknown routes → 404; anything else → logged 500. */
const renderErrors = <E, R>(app: Effect.Effect<HttpServerResponse.HttpServerResponse, E, R>) =>
  app.pipe(
    Effect.catchCause(cause => {
      const failure = Cause.findErrorOption(cause)
      if (failure._tag === 'Some' && isApiError(failure.value)) {
        return errorResponse(failure.value.status, failure.value.message)
      }
      if (failure._tag === 'Some' && HttpServerResponse.isHttpServerResponse(failure.value)) {
        return Effect.succeed(failure.value)
      }
      return Effect.andThen(
        Effect.logError('Shell request failed', cause),
        errorResponse(500, 'Request failed'),
      )
    }),
  )

/** Shell's identity API: passkey sign-in, sessions, app identity tokens and the app library. */
export default class Api extends Cloudflare.Worker<Api>()(
  'Api',
  Stack.useSync(stack => {
    const props = {
      main: import.meta.url,
      name: physicalName('shell-api', stack.stage),
      // /auth.js, the sign-in page's script (built from src/browser.ts).
      assets: './public',
      compatibility: { date: '2026-11-24', flags: ['nodejs_compat'] },
    }
    return stack.stage === productionStage ? { ...props, domain: 'shell-api.satslab.xyz' } : props
  }),
  Effect.gen(function* () {
    const sql = yield* SQL.D1(yield* Cloudflare.D1.QueryDatabase(Database))
    const store = Store.make(sql)
    const signingKey = yield* Config.Redacted('SHELL_SIGNING_KEY')
    const signer = yield* Effect.cached(makeSigner(signingKey))
    const origin = yield* Cloudflare.Worker.URL

    // Hourly: drop expired sign-in flows, codes and sessions.
    yield* Cloudflare.Workers.cron('17 * * * *', () => Effect.flatMap(now, store.deleteExpired))

    const app = yield* HttpRouter.toHttpEffect(Routes.layer)

    return {
      fetch: limitBody(app).pipe(
        renderErrors,
        Effect.provideService(HttpIncomingMessage.MaxBodySize, ByteSize.bytes(maxBodyBytes)),
        Effect.map(HttpServerResponse.setHeaders(securityHeaders)),
        Effect.provideService(Store.Store, store),
        Effect.provideService(Sync.Sync, Sync.make(sql)),
        Effect.provideServiceEffect(Routes.TokenSigner, signer),
        Effect.provideServiceEffect(Routes.PublicOrigin, origin),
      ),
    }
  }).pipe(
    Effect.provide(
      Layer.mergeAll(Cloudflare.D1.QueryDatabaseBinding, Cloudflare.Workers.CronEventSourceLive),
    ),
  ),
) {}
