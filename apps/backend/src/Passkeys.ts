import {
  generateAuthenticationOptions,
  generateRegistrationOptions,
  verifyAuthenticationResponse,
  verifyRegistrationResponse,
} from '@simplewebauthn/server'
import { Effect } from 'effect'
import type { LoginInput, RegisterInput } from './contracts.ts'
import { decodeBase64Url, encodeBase64Url } from './Crypto.ts'
import { unauthorized } from './errors.ts'
import type { PasskeyRow } from './Store.ts'

/**
 * WebAuthn ceremonies, wrapped from SimpleWebAuthn. `origin` is the API's public URL; its host is
 * the relying-party ID, so changing it stops existing passkeys from signing in.
 */
export interface RelyingParty {
  readonly origin: string
  readonly id: string
}

export const relyingParty = (origin: string): RelyingParty => ({
  origin,
  id: new URL(origin).hostname,
})

const verificationFailed = unauthorized('Passkey verification failed')

export const registrationOptions = Effect.fn('Passkeys.registrationOptions')(function* (
  rp: RelyingParty,
  userId: string,
) {
  return yield* Effect.promise(() =>
    generateRegistrationOptions({
      rpName: 'Shell',
      rpID: rp.id,
      userID: new TextEncoder().encode(userId),
      userName: `Shell ${userId.slice(0, 8)}`,
      attestationType: 'none',
      authenticatorSelection: { residentKey: 'required', userVerification: 'required' },
    }),
  )
})

export const authenticationOptions = Effect.fn('Passkeys.authenticationOptions')(function* (
  rp: RelyingParty,
) {
  return yield* Effect.promise(() =>
    generateAuthenticationOptions({ rpID: rp.id, userVerification: 'required' }),
  )
})

/** The new credential, ready to store. */
export const verifyRegistration = Effect.fn('Passkeys.verifyRegistration')(function* (
  rp: RelyingParty,
  credential: (typeof RegisterInput.Type)['credential'],
  challenge: string,
) {
  const result = yield* Effect.tryPromise({
    try: () =>
      verifyRegistrationResponse({
        response: credential,
        expectedChallenge: challenge,
        expectedOrigin: rp.origin,
        expectedRPID: rp.id,
        requireUserVerification: true,
      }),
    catch: () => verificationFailed,
  })
  if (!result.verified) return yield* verificationFailed
  const key = result.registrationInfo.credential
  return { id: key.id, publicKey: encodeBase64Url(key.publicKey), counter: key.counter }
})

/** The passkey's new signature counter. */
export const verifyAuthentication = Effect.fn('Passkeys.verifyAuthentication')(function* (
  rp: RelyingParty,
  credential: (typeof LoginInput.Type)['credential'],
  challenge: string,
  stored: PasskeyRow,
) {
  const publicKey = yield* decodeBase64Url(stored.public_key)
  const result = yield* Effect.tryPromise({
    try: () =>
      verifyAuthenticationResponse({
        response: credential,
        expectedChallenge: challenge,
        expectedOrigin: rp.origin,
        expectedRPID: rp.id,
        requireUserVerification: true,
        credential: {
          id: stored.id,
          publicKey,
          counter: stored.counter,
        },
      }),
    catch: () => verificationFailed,
  })
  if (!result.verified) return yield* verificationFailed
  return result.authenticationInfo.newCounter
})
