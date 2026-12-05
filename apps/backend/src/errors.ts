import { Schema } from 'effect'

/**
 * A failure the client should see. Rendered as `{ "error": message }` with `status`, which is the
 * contract Shell's native client reads.
 */
export class ApiError extends Schema.TaggedError<ApiError>()('ApiError', {
  status: Schema.Int,
  message: Schema.String,
}) {}

export const badRequest = (message: string) => new ApiError({ status: 400, message })
export const unauthorized = (message: string) => new ApiError({ status: 401, message })

export const signInExpired = badRequest('Sign-in expired. Return to Shell and try again.')
