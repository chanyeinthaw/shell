import type { D1Client } from '@effect/sql-d1/D1Client'
import { Context, Effect, Layer, Option, Schema } from 'effect'

const FlowRow = Schema.Struct({
  id: Schema.String,
  pkce_challenge: Schema.String,
  state: Schema.String,
  challenge: Schema.NullOr(Schema.String),
  mode: Schema.NullOr(Schema.String),
  user_id: Schema.String,
})
export interface FlowRow extends Schema.Schema.Type<typeof FlowRow> {}

const PasskeyRow = Schema.Struct({
  id: Schema.String,
  user_id: Schema.String,
  public_key: Schema.String,
  counter: Schema.Int,
})
export interface PasskeyRow extends Schema.Schema.Type<typeof PasskeyRow> {}

const UserRow = Schema.Struct({ user_id: Schema.String })
const LibraryRow = Schema.Struct({ id: Schema.String, manifestURL: Schema.String })
export interface LibraryRow extends Schema.Schema.Type<typeof LibraryRow> {}

const decodeFlows = Schema.decodeUnknownEffect(Schema.Array(FlowRow))
const decodePasskeys = Schema.decodeUnknownEffect(Schema.Array(PasskeyRow))
const decodeUsers = Schema.decodeUnknownEffect(Schema.Array(UserRow))
const decodeLibrary = Schema.decodeUnknownEffect(Schema.Array(LibraryRow))

export interface NewPasskey {
  readonly id: string
  readonly publicKey: string
  readonly counter: number
}

export interface Interface {
  readonly createFlow: (flow: {
    readonly id: string
    readonly pkceChallenge: string
    readonly state: string
    readonly userId: string
    readonly expiresAt: number
  }) => Effect.Effect<void>
  readonly findActiveFlow: (id: string, now: number) => Effect.Effect<Option.Option<FlowRow>>
  readonly setFlowChallenge: (id: string, challenge: string, mode: string) => Effect.Effect<void>
  /** Single use: deletes the flow it returns. */
  readonly consumeFlow: (
    id: string,
    mode: string,
    now: number,
  ) => Effect.Effect<Option.Option<FlowRow>>
  readonly createAuthCode: (
    hash: string,
    userId: string,
    pkceChallenge: string,
    expiresAt: number,
  ) => Effect.Effect<void>
  /** Single use: the code's user, if the hash and PKCE verifier hash match an unexpired code. */
  readonly consumeAuthCode: (
    hash: string,
    verifierHash: string,
    now: number,
  ) => Effect.Effect<Option.Option<string>>
  readonly createSession: (hash: string, userId: string, expiresAt: number) => Effect.Effect<void>
  readonly findSessionUser: (hash: string, now: number) => Effect.Effect<Option.Option<string>>
  readonly deleteSession: (hash: string) => Effect.Effect<void>
  /** Creates the account and its first passkey together. */
  readonly createUser: (userId: string, passkey: NewPasskey) => Effect.Effect<void>
  readonly findPasskey: (id: string) => Effect.Effect<Option.Option<PasskeyRow>>
  readonly setPasskeyCounter: (id: string, counter: number) => Effect.Effect<void>
  readonly listApps: (userId: string) => Effect.Effect<ReadonlyArray<LibraryRow>>
  readonly saveApp: (userId: string, appId: string, manifestURL: string) => Effect.Effect<void>
  readonly removeApp: (userId: string, appId: string) => Effect.Effect<void>
  readonly deleteExpired: (now: number) => Effect.Effect<void>
}

/** Every query the identity API runs against D1. Database failures are defects: the API answers 500. */
export class Store extends Context.Service<Store, Interface>()('@shell/backend/Store') {}

const run = <A, E>(effect: Effect.Effect<A, E>) => Effect.orDie(effect)

/** The first row, if any. */
const first = <A, E>(query: Effect.Effect<ReadonlyArray<A>, E>) =>
  Effect.map(Effect.orDie(query), rows => Option.fromNullishOr(rows[0]))

export const make = (sql: D1Client) =>
  Store.of({
    createFlow: flow =>
      run(
        sql`INSERT INTO auth_flows (id, pkce_challenge, state, user_id, expires_at)
            VALUES (${flow.id}, ${flow.pkceChallenge}, ${flow.state}, ${flow.userId}, ${flow.expiresAt})`,
      ).pipe(Effect.asVoid),
    findActiveFlow: (id, now) =>
      first(
        sql`SELECT * FROM auth_flows WHERE id = ${id} AND expires_at > ${now}`.pipe(
          Effect.flatMap(decodeFlows),
        ),
      ),
    setFlowChallenge: (id, challenge, mode) =>
      run(
        sql`UPDATE auth_flows SET challenge = ${challenge}, mode = ${mode} WHERE id = ${id}`,
      ).pipe(Effect.asVoid),
    consumeFlow: (id, mode, now) =>
      first(
        sql`DELETE FROM auth_flows
            WHERE id = ${id} AND mode = ${mode} AND challenge IS NOT NULL AND expires_at > ${now}
            RETURNING *`.pipe(Effect.flatMap(decodeFlows)),
      ),
    createAuthCode: (hash, userId, pkceChallenge, expiresAt) =>
      run(
        sql`INSERT INTO auth_codes (hash, user_id, pkce_challenge, expires_at)
            VALUES (${hash}, ${userId}, ${pkceChallenge}, ${expiresAt})`,
      ).pipe(Effect.asVoid),
    consumeAuthCode: (hash, verifierHash, now) =>
      first(
        sql`DELETE FROM auth_codes
            WHERE hash = ${hash} AND pkce_challenge = ${verifierHash} AND expires_at > ${now}
            RETURNING user_id`.pipe(Effect.flatMap(decodeUsers)),
      ).pipe(Effect.map(Option.map(row => row.user_id))),
    createSession: (hash, userId, expiresAt) =>
      run(
        sql`INSERT INTO sessions (hash, user_id, expires_at) VALUES (${hash}, ${userId}, ${expiresAt})`,
      ).pipe(Effect.asVoid),
    findSessionUser: (hash, now) =>
      first(
        sql`SELECT user_id FROM sessions WHERE hash = ${hash} AND expires_at > ${now}`.pipe(
          Effect.flatMap(decodeUsers),
        ),
      ).pipe(Effect.map(Option.map(row => row.user_id))),
    deleteSession: hash => run(sql`DELETE FROM sessions WHERE hash = ${hash}`).pipe(Effect.asVoid),
    createUser: (userId, passkey) =>
      run(
        sql.batch([
          sql`INSERT INTO users (id) VALUES (${userId})`,
          sql`INSERT INTO passkeys (id, user_id, public_key, counter)
              VALUES (${passkey.id}, ${userId}, ${passkey.publicKey}, ${passkey.counter})`,
        ]),
      ).pipe(Effect.asVoid),
    findPasskey: id =>
      first(sql`SELECT * FROM passkeys WHERE id = ${id}`.pipe(Effect.flatMap(decodePasskeys))),
    setPasskeyCounter: (id, counter) =>
      run(sql`UPDATE passkeys SET counter = ${counter} WHERE id = ${id}`).pipe(Effect.asVoid),
    listApps: userId =>
      run(
        sql`SELECT app_id AS id, manifest_url AS manifestURL FROM installed_apps
            WHERE user_id = ${userId} ORDER BY app_id`.pipe(Effect.flatMap(decodeLibrary)),
      ),
    saveApp: (userId, appId, manifestURL) =>
      run(
        sql`INSERT INTO installed_apps (user_id, app_id, manifest_url) VALUES (${userId}, ${appId}, ${manifestURL})
            ON CONFLICT (user_id, app_id) DO UPDATE SET manifest_url = excluded.manifest_url`,
      ).pipe(Effect.asVoid),
    removeApp: (userId, appId) =>
      run(sql`DELETE FROM installed_apps WHERE user_id = ${userId} AND app_id = ${appId}`).pipe(
        Effect.asVoid,
      ),
    deleteExpired: now =>
      run(
        sql.batch([
          sql`DELETE FROM auth_flows WHERE expires_at < ${now}`,
          sql`DELETE FROM auth_codes WHERE expires_at < ${now}`,
          sql`DELETE FROM sessions WHERE expires_at < ${now}`,
        ]),
      ).pipe(Effect.asVoid),
  })

export const layer = (sql: D1Client) => Layer.succeed(Store, make(sql))
