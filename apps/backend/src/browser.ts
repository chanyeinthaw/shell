import {
  startAuthentication,
  startRegistration,
  type AuthenticationResponseJSON,
  type RegistrationResponseJSON,
} from '@simplewebauthn/browser'
import { Effect, Schema } from 'effect'
import * as FetchHttpClient from 'effect/http/FetchHttpClient'
import * as HttpClient from 'effect/http/HttpClient'
import * as HttpClientRequest from 'effect/http/HttpClientRequest'
import * as HttpClientResponse from 'effect/http/HttpClientResponse'

/**
 * The sign-in sheet's script (served as /auth.js). Each button runs one passkey ceremony against
 * this API, then sends Shell the authorization code through the `shell://` callback.
 */

const RegistrationOptions = Schema.Struct({
  challenge: Schema.String,
  rp: Schema.Struct({ id: Schema.String, name: Schema.String }),
  user: Schema.Struct({ id: Schema.String, name: Schema.String, displayName: Schema.String }),
  pubKeyCredParams: Schema.mutable(
    Schema.Array(Schema.Struct({ type: Schema.Literal('public-key'), alg: Schema.Finite })),
  ),
  authenticatorSelection: Schema.Struct({
    residentKey: Schema.Literal('required'),
    userVerification: Schema.Literal('required'),
  }),
})
const AuthenticationOptions = Schema.Struct({
  challenge: Schema.String,
  rpId: Schema.String,
  userVerification: Schema.Literal('required'),
})
const Callback = Schema.Struct({ callback: Schema.String })
const Failure = Schema.Struct({ error: Schema.String })

/** The server refused the request; `message` is its `{ error }`. */
class SignInFailed extends Schema.TaggedError<SignInFailed>()('SignInFailed', {
  message: Schema.String,
}) {}

const readFailure = HttpClientResponse.schemaBodyJson(Failure)
const readRegistrationOptions = HttpClientResponse.schemaBodyJson(RegistrationOptions)
const readAuthenticationOptions = HttpClientResponse.schemaBodyJson(AuthenticationOptions)
const readCallback = HttpClientResponse.schemaBodyJson(Callback)

type Mode = 'login' | 'register'

interface PasskeyRequest {
  readonly flowId: string | undefined
  readonly mode?: Mode
  readonly credential?: RegistrationResponseJSON | AuthenticationResponseJSON
}

/** POSTs JSON; an error status fails with the server's message. */
const post = Effect.fn('SignIn.post')(function* (path: string, body: PasskeyRequest) {
  const client = yield* HttpClient.HttpClient
  const response = yield* client.execute(
    yield* HttpClientRequest.bodyJson(HttpClientRequest.post(path), body),
  )
  if (response.status >= 400) {
    const { error } = yield* readFailure(response)
    return yield* new SignInFailed({ message: error })
  }
  return response
})

const createPasskey = Effect.fn('SignIn.createPasskey')(function* (flowId: string | undefined) {
  const optionsJSON = yield* readRegistrationOptions(
    yield* post('/passkeys/options', { flowId, mode: 'register' }),
  )
  return yield* Effect.tryPromise(() => startRegistration({ optionsJSON }))
})

const usePasskey = Effect.fn('SignIn.usePasskey')(function* (flowId: string | undefined) {
  const optionsJSON = yield* readAuthenticationOptions(
    yield* post('/passkeys/options', { flowId, mode: 'login' }),
  )
  return yield* Effect.tryPromise(() => startAuthentication({ optionsJSON }))
})

/** Runs one ceremony and hands the code back to Shell. */
const authenticate = Effect.fn('SignIn.authenticate')(function* (
  flowId: string | undefined,
  mode: Mode,
) {
  const credential = mode === 'register' ? yield* createPasskey(flowId) : yield* usePasskey(flowId)
  const { callback } = yield* readCallback(yield* post(`/passkeys/${mode}`, { flowId, credential }))
  yield* Effect.sync(() => window.location.assign(callback))
})

const main = document.querySelector('main')
const error = document.querySelector<HTMLParagraphElement>('#error')
const buttons = document.querySelectorAll<HTMLButtonElement>('button')

const setBusy = (busy: boolean) =>
  Effect.sync(() => {
    for (const button of buttons) button.disabled = busy
  })

const showFailure = (message: string) =>
  Effect.gen(function* () {
    yield* Effect.sync(() => error && (error.textContent = message))
    yield* setBusy(false)
  })

/** One tap: disable the buttons, run the ceremony, and show a retry message if it fails. */
const onTap = (mode: Mode) =>
  Effect.gen(function* () {
    yield* setBusy(true)
    yield* Effect.sync(() => error && (error.textContent = ''))
    yield* authenticate(main?.dataset.flow, mode)
  }).pipe(
    Effect.catchTag('SignInFailed', failure => showFailure(failure.message)),
    Effect.catchCause(cause =>
      Effect.andThen(
        Effect.logError('Passkey sign-in failed', cause),
        showFailure("Couldn't continue. Try again."),
      ),
    ),
    Effect.provide(FetchHttpClient.layer),
  )

for (const mode of ['login', 'register'] as const) {
  document.getElementById(mode)?.addEventListener('click', () => {
    Effect.runFork(onTap(mode))
  })
}
