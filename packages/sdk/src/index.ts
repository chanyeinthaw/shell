/**
 * `@shell/sdk`: the Shell host bridge for mini apps.
 *
 * Effect API: provide `Shell.live` and use the `Shell` service.
 *
 * ```ts
 * import { Shell } from '@shell/sdk'
 * const program = Effect.gen(function* () {
 *   const shell = yield* Shell.Shell
 *   yield* shell.ui.alert({ title: 'Hello' })
 * }).pipe(Effect.provide(Shell.live))
 * ```
 *
 * Promise API for apps without Effect: `import { shell } from '@shell/sdk/promise'`.
 */
export * as Shell from './Shell.ts'
export * as ShellHttpClient from './ShellHttpClient.ts'
export { isShellError, ShellError, ShellErrorCode } from './ShellError.ts'
export * from './schemas.ts'

export * as Native from './Native.ts'
export * as Auth from './Auth.ts'
export * as Storage from './Storage.ts'
export * as Speech from './Speech.ts'
export * as SpeechModels from './SpeechModels.ts'
export * as Activities from './Activities.ts'
