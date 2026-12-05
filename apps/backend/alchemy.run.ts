import * as Cloudflare from '@alchemy.run/cloudflare'
import { Stack } from 'alchemy'
import { Effect } from 'effect'
import Api from './src/worker.ts'

/**
 * Shell's identity backend. `alchemy deploy --stage production` updates shell-api.satslab.xyz;
 * any other stage gets its own Worker and database with suffixed names on workers.dev.
 */
export default Stack(
  'shell-backend',
  { providers: Cloudflare.providers(), state: Cloudflare.state() },
  Effect.gen(function* () {
    const api = yield* Api
    return { url: api.url }
  }),
)
