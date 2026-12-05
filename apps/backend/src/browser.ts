import {
  startAuthentication,
  startRegistration,
  type AuthenticationResponseJSON,
  type RegistrationResponseJSON,
} from '@simplewebauthn/browser'
import { Schema } from 'effect'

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
const decodeFailure = Schema.decodeUnknownSync(Schema.fromJsonString(Failure))
const decodeRegistrationOptions = Schema.decodeUnknownSync(
  Schema.fromJsonString(RegistrationOptions),
)
const decodeAuthenticationOptions = Schema.decodeUnknownSync(
  Schema.fromJsonString(AuthenticationOptions),
)
const decodeCallback = Schema.decodeUnknownSync(Schema.fromJsonString(Callback))

const main = document.querySelector('main')!

type Mode = 'login' | 'register'

interface PasskeyRequest {
  readonly flowId: string | undefined
  readonly mode?: Mode
  readonly credential?: RegistrationResponseJSON | AuthenticationResponseJSON
}

/** POSTs JSON and returns the response body; a failed request throws the server's message. */
const post = async (path: string, body: PasskeyRequest) => {
  const response = await fetch(path, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
  })
  const text = await response.text()
  if (!response.ok) throw new Error(decodeFailure(text).error)
  return text
}

/** Runs one passkey ceremony and hands the code back to Shell through the `shell://` callback. */
const authenticate = async (mode: Mode) => {
  const flowId = main.dataset.flow
  const credential =
    mode === 'register'
      ? await startRegistration({
          optionsJSON: decodeRegistrationOptions(await post('/passkeys/options', { flowId, mode })),
        })
      : await startAuthentication({
          optionsJSON: decodeAuthenticationOptions(
            await post('/passkeys/options', { flowId, mode }),
          ),
        })
  const { callback } = decodeCallback(await post(`/passkeys/${mode}`, { flowId, credential }))
  window.location.assign(callback)
}

const buttons = document.querySelectorAll<HTMLButtonElement>('button')
const error = document.querySelector<HTMLParagraphElement>('#error')!

for (const mode of ['login', 'register'] as const) {
  document.getElementById(mode)!.addEventListener('click', async () => {
    buttons.forEach(button => {
      button.disabled = true
    })
    error.textContent = ''
    try {
      await authenticate(mode)
    } catch {
      error.textContent = "Couldn't continue. Try again."
      buttons.forEach(button => {
        button.disabled = false
      })
    }
  })
}
