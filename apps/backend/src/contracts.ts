import { Schema } from 'effect'

const NonEmpty = Schema.String.check(Schema.isMinLength(1), Schema.isMaxLength(4096))
const CredentialBase = {
  id: NonEmpty,
  rawId: NonEmpty,
  type: Schema.Literal('public-key'),
  clientExtensionResults: Schema.Struct({}),
  authenticatorAttachment: Schema.optionalKey(Schema.Literals(['platform', 'cross-platform'])),
}
export const FlowInput = Schema.Struct({
  flowId: Schema.String,
  mode: Schema.Literals(['register', 'login']),
})
export const RegisterInput = Schema.Struct({
  flowId: Schema.String,
  credential: Schema.Struct({
    ...CredentialBase,
    response: Schema.Struct({
      clientDataJSON: Schema.String,
      attestationObject: Schema.String,
      transports: Schema.optionalKey(
        Schema.mutable(
          Schema.Array(
            Schema.Literals(['ble', 'cable', 'hybrid', 'internal', 'nfc', 'smart-card', 'usb']),
          ),
        ),
      ),
    }),
  }),
})
export const LoginInput = Schema.Struct({
  flowId: Schema.String,
  credential: Schema.Struct({
    ...CredentialBase,
    response: Schema.Struct({
      clientDataJSON: Schema.String,
      authenticatorData: Schema.String,
      signature: Schema.String,
      userHandle: Schema.optionalKey(Schema.String),
    }),
  }),
})
export const ExchangeInput = Schema.Struct({ code: NonEmpty, verifier: NonEmpty })
export const AppTokenInput = Schema.Struct({
  appId: Schema.String.check(Schema.isPattern(/^[a-z0-9]+(?:[.-][a-z0-9]+)*$/)),
})
export const LibraryInput = Schema.Struct({ manifestURL: NonEmpty })

export const SigningKey = Schema.Struct({
  kty: Schema.Literal('EC'),
  crv: Schema.Literal('P-256'),
  x: Schema.String,
  y: Schema.String,
  d: Schema.String,
})
