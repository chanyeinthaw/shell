import * as Cloudflare from '@alchemy.run/cloudflare'
import { RemovalPolicy, Stack } from 'alchemy'
import { physicalName } from './names.ts'

/** Accounts, passkeys, sessions and app libraries. Kept when the stack is destroyed. */
export const Database = Cloudflare.D1.Database(
  'Identity',
  Stack.useSync(stack => ({
    name: physicalName('shell-identity', stack.stage),
    migrations: './migrations',
  })),
).pipe(RemovalPolicy.retain(true))
