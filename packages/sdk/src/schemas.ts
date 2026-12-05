import { Schema } from 'effect'

/** CSS px, relative to the viewport. */
export const Rect = Schema.Struct({
  x: Schema.Finite,
  y: Schema.Finite,
  width: Schema.Finite,
  height: Schema.Finite,
})
export interface Rect extends Schema.Schema.Type<typeof Rect> {}

export const Symbology = Schema.Literals(['qr', 'ean13', 'code128', 'pdf417'])
export type Symbology = typeof Symbology.Type

export const Facing = Schema.Literals(['back', 'front'])
export type Facing = typeof Facing.Type

export const ColorScheme = Schema.Literals(['light', 'dark'])
export type ColorScheme = typeof ColorScheme.Type

export const Visibility = Schema.Literals(['foreground', 'background'])
export type Visibility = typeof Visibility.Type

export const AppInfo = Schema.Struct({
  id: Schema.String,
  name: Schema.String,
  version: Schema.String,
  hostApi: Schema.Int,
})
export interface AppInfo extends Schema.Schema.Type<typeof AppInfo> {}

export const User = Schema.Struct({ id: Schema.String })
export interface User extends Schema.Schema.Type<typeof User> {}

export const IdentityToken = Schema.Struct({
  token: Schema.String,
  /** Unix seconds. */
  expiresAt: Schema.Int,
  user: User,
})
export interface IdentityToken extends Schema.Schema.Type<typeof IdentityToken> {}

export const Photo = Schema.Struct({
  /** Same-origin URL (`miniapp://<id>/__shell/files/<uuid>.jpg`) for <img> and fetch(). Deleted when the app closes. */
  url: Schema.String,
  width: Schema.Int,
  height: Schema.Int,
})
export interface Photo extends Schema.Schema.Type<typeof Photo> {}

export const CameraCode = Schema.Struct({ value: Schema.String, symbology: Symbology })
export interface CameraCode extends Schema.Schema.Type<typeof CameraCode> {}

export const OpenEvent = Schema.Struct({ path: Schema.String })
export interface OpenEvent extends Schema.Schema.Type<typeof OpenEvent> {}

/** Payload schema per host event. */
export const events = {
  /** A deep link or notification tap targeted this app while it was already open. */
  open: OpenEvent,
  /** A code entered the camera's detection region. Fires once per appearance. */
  'camera.code': CameraCode,
  appearance: ColorScheme,
  /** This app was shown or hidden, or Shell entered the foreground or background. */
  visibility: Visibility,
}
export type EventName = keyof typeof events
export type EventPayload<E extends EventName> = (typeof events)[E]['Type']

/** `net.fetch` reply; bodies are base64. */
export const WireResponse = Schema.Struct({
  url: Schema.String,
  status: Schema.Int,
  statusText: Schema.String,
  headers: Schema.Record(Schema.String, Schema.String),
  body: Schema.String,
})
export interface WireResponse extends Schema.Schema.Type<typeof WireResponse> {}
