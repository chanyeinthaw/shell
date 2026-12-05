import { Effect, Layer } from 'effect'
import * as FetchHttpClient from 'effect/http/FetchHttpClient'
import { Shell } from './Shell.ts'

/**
 * Effect `HttpClient` whose requests go through Shell's native networking (URLSession), so CORS
 * doesn't apply. It's the fetch client with `Shell.fetch` as its `fetch`.
 */
export const layer = Layer.unwrap(
  Effect.gen(function* () {
    const shell = yield* Shell
    return FetchHttpClient.layer.pipe(
      Layer.provide(Layer.succeed(FetchHttpClient.Fetch, shell.fetch)),
    )
  }),
)
