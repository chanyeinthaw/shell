import { Effect, Schema } from 'effect'
import type { Json } from './Bridge.ts'
import { isShellError, ShellError } from './ShellError.ts'

/** The host validates its boundary too; a mismatched response fails visibly in the SDK. */
export const decodeReply = <A>(schema: Schema.Decoder<A>) => {
  const decode = Schema.decodeUnknownEffect(schema)
  return (reply: Effect.Effect<Json, ShellError>) =>
    reply.pipe(
      Effect.flatMap(decode),
      Effect.mapError(error =>
        isShellError(error) ? error : new ShellError({ code: 'failed', message: error.message }),
      ),
    )
}
