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
const error = document.querySelector<HTMLParagraphElement>("#error")!
const buttons = document.querySelectorAll<HTMLButtonElement>("button")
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

for (const mode of ["login", "register"] as const) {
  document.getElementById(mode)!.addEventListener("click", async () => {
    buttons.forEach(button => { button.disabled = true })
    error.textContent = ""
    try {
      await authenticate(mode)
    } catch (cause) {
      error.textContent = cause instanceof Error ? cause.message : "Sign-in failed"
      buttons.forEach(button => { button.disabled = false })
    }
  })
}

// Most sign-ins end here: the system passkey sheet opens straight away and the page never shows buttons.
// Any failure (no passkey for this site, cancelled, or a required tap) quietly reveals the fallback.
authenticate("login").catch(() => { main.dataset.state = "ready" })
