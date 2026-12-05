import { Schema } from 'effect'

/** Why a bridge call failed. `unavailable` also covers running outside Shell. */
export const ShellErrorCode = Schema.Literals(['cancelled', 'unavailable', 'denied', 'failed'])
export type ShellErrorCode = typeof ShellErrorCode.Type

/** Every failure from the Shell bridge. */
export class ShellError extends Schema.TaggedError<ShellError>()('ShellError', {
  code: ShellErrorCode,
  message: Schema.String,
}) {}

/** Narrows a rejection from the Promise API. */
export const isShellError = Schema.is(ShellError)
