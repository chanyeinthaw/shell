import { Effect, Layer } from 'effect'
import * as FetchHttpClient from 'effect/http/FetchHttpClient'
import * as Native from './Native.ts'

/**
 * Effect `HttpClient` whose requests go through Shell's native networking (URLSession), so CORS
 * doesn't apply. It's the fetch client with `Native.fetch` as its `fetch`.
 */
export const layer = Layer.unwrap(
  Effect.gen(function* () {
    const shell = yield* Native.Native
    return FetchHttpClient.layer.pipe(
      Layer.provide(Layer.succeed(FetchHttpClient.Fetch, shell.fetch)),
    )
  }),
)

/** Standalone native HTTP client; the aggregate Shell layer is optional. */
export const live = layer.pipe(Layer.provide(Native.live))
