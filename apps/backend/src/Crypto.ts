import { Clock, Effect, Redacted, Schema } from 'effect'
import * as Base64Url from 'effect/encoding/Base64Url'
import { SigningKey } from './contracts.ts'

/** Unix seconds. */
export const now = Effect.map(Clock.currentTimeMillis, millis => Math.floor(millis / 1000))

/** 32 random bytes, base64url: 43 characters, the shape Shell's session tokens are checked against. */
export const opaqueToken = Effect.sync(() =>
  Base64Url.encode(crypto.getRandomValues(new Uint8Array(32))),
)

export const uuid = Effect.sync(() => crypto.randomUUID())

/** Stored instead of tokens and codes: SHA-256, base64url. */
export const sha256 = (value: string) =>
  Effect.promise(() => crypto.subtle.digest('SHA-256', new TextEncoder().encode(value))).pipe(
    Effect.map(digest => Base64Url.encode(new Uint8Array(digest))),
  )

export const encodeBase64Url = Base64Url.encode

/** Stored public keys must decode; corrupt persisted data is an internal failure. */
export const decodeBase64Url = (value: string) =>
  Effect.fromResult(Base64Url.decode(value)).pipe(
    Effect.map(bytes => new Uint8Array(bytes)),
    Effect.orDie,
  )

// MARK: ES256 JWTs

const decodeSigningKey = Schema.decodeUnknownEffect(Schema.fromJsonString(SigningKey))

const JwtHeader = Schema.Struct({
  alg: Schema.Literal('ES256'),
  kid: Schema.String,
  typ: Schema.Literal('JWT'),
})
const JwtClaims = Schema.Struct({
  iss: Schema.String,
  sub: Schema.String,
  aud: Schema.String,
  iat: Schema.Int,
  exp: Schema.Int,
})
export interface JwtClaims extends Schema.Schema.Type<typeof JwtClaims> {}
const encodeHeader = Schema.encodeEffect(Schema.fromJsonString(JwtHeader))
const encodeClaims = Schema.encodeEffect(Schema.fromJsonString(JwtClaims))

export const keyID = 'shell-1'

/** The signing key, from the `SHELL_SIGNING_KEY` secret (an EC P-256 private JWK). */
export const makeSigner = Effect.fn('Crypto.makeSigner')(function* (
  secret: Redacted.Redacted<string>,
) {
  const jwk = yield* decodeSigningKey(Redacted.value(secret)).pipe(Effect.orDie)
  const key = yield* Effect.promise(() =>
    crypto.subtle.importKey(
      'jwk',
      { ...jwk, ext: false },
      { name: 'ECDSA', namedCurve: 'P-256' },
      false,
      ['sign'],
    ),
  )

  /** Compact JWS. WebCrypto's ECDSA signature is already the raw r‖s that ES256 uses. */
  const sign = Effect.fn('Crypto.sign')(function* (claims: JwtClaims) {
    const header = Base64Url.encode(
      yield* encodeHeader({ alg: 'ES256', kid: keyID, typ: 'JWT' }).pipe(Effect.orDie),
    )
    const payload = Base64Url.encode(yield* encodeClaims(claims).pipe(Effect.orDie))
    const input = `${header}.${payload}`
    const signature = yield* Effect.promise(() =>
      crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, key, new TextEncoder().encode(input)),
    )
    return `${input}.${Base64Url.encode(new Uint8Array(signature))}`
  })

  /** Public half, published at /.well-known/jwks.json. */
  const publicKey = {
    kty: jwk.kty,
    crv: jwk.crv,
    x: jwk.x,
    y: jwk.y,
    kid: keyID,
    alg: 'ES256',
    use: 'sig',
  }

  return { sign, publicKey }
})
export type Signer = Effect.Success<ReturnType<typeof makeSigner>>
