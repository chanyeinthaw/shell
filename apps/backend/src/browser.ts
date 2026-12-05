import { startAuthentication, startRegistration } from "@simplewebauthn/browser"
import { Schema } from "effect"

const RegistrationOptions = Schema.Struct({
  challenge: Schema.String,
  rp: Schema.Struct({ id: Schema.String, name: Schema.String }),
  user: Schema.Struct({ id: Schema.String, name: Schema.String, displayName: Schema.String }),
  pubKeyCredParams: Schema.mutable(Schema.Array(Schema.Struct({ type: Schema.Literal("public-key"), alg: Schema.Number }))),
  authenticatorSelection: Schema.Struct({ residentKey: Schema.Literal("required"), userVerification: Schema.Literal("required") }),
})
const AuthenticationOptions = Schema.Struct({ challenge: Schema.String, rpId: Schema.String, userVerification: Schema.Literal("required") })
const Callback = Schema.Struct({ callback: Schema.String })
const Failure = Schema.Struct({ error: Schema.String })
const main = document.querySelector("main")!
const status = document.querySelector<HTMLParagraphElement>("#status")!
const hint = document.querySelector<HTMLParagraphElement>("#hint")!
const post = async <A>(path: string, body: unknown, schema: Schema.Decoder<A>) => {
  const response = await fetch(path, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) })
  const result = await response.json()
  if (!response.ok) throw new Error(Schema.decodeUnknownSync(Failure)(result).error)
  return Schema.decodeUnknownSync(schema)(result)
}

/** Runs one passkey ceremony and hands the code back to Shell through the `shell://` callback. */
const authenticate = async (mode: "login" | "register") => {
  const flowId = main.dataset.flow
  const credential = mode === "register"
    ? await startRegistration({ optionsJSON: await post("/passkeys/options", { flowId, mode }, RegistrationOptions) })
    : await startAuthentication({ optionsJSON: await post("/passkeys/options", { flowId, mode }, AuthenticationOptions) })
  const { callback } = await post(`/passkeys/${mode}`, { flowId, credential }, Callback)
  window.location.assign(callback)
}

const show = (text: string, detail = "", isError = false) => {
  status.textContent = text
  hint.textContent = detail
  hint.classList.toggle("error", isError)
}

// login (on load) → create (one tap anywhere) → failed (close and retry from Shell).
let state: "busy" | "create" | "failed" = "busy"

document.body.addEventListener("click", async () => {
  if (state !== "create") return
  state = "busy"
  show("Creating passkey…")
  try {
    await authenticate("register")
  } catch {
    state = "failed"
    show("Couldn't continue", "Close this and try again.", true)
  }
})

// Signing in with a saved passkey needs no tap, so the system sheet opens straight away.
authenticate("login").catch(() => {
  state = "create"
  show("Tap to create a passkey", "Already have one? Close this and try again.")
})
