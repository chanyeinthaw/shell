import { snail, SnailError } from "@snail/sdk"
import { Button, Input, Typography } from "@snail/ui"
import { useEffect, useState, type ReactNode } from "react"
import { CameraScreen } from "./CameraScreen"
import { ScanScreen } from "./ScanScreen"

type Screen = "home" | "camera" | "scan" | "scan-scroll"

/** Exercises every bridge call. Each button logs its result to the list at the bottom. */
export function App() {
  const [screen, setScreen] = useState<Screen>("home")
  const home = () => setScreen("home")
  if (screen === "camera") return <CameraScreen onClose={home} />
  if (screen === "scan" || screen === "scan-scroll") return <ScanScreen scrolling={screen === "scan-scroll"} onClose={home} />
  return <Home open={setScreen} />
}

function Home({ open }: { open: (screen: Screen) => void }) {
  const [log, setLog] = useState<string[]>([])
  const [path, setPath] = useState(location.pathname)

  const record = (line: string) => setLog((prev) => [line, ...prev].slice(0, 30))

  const run = (label: string, fn: () => Promise<unknown>) => async () => {
    try {
      const result = await fn()
      record(`${label} → ${JSON.stringify(result) ?? "ok"}`)
    } catch (error) {
      record(`${label} ✕ ${error instanceof SnailError ? `${error.code}: ${error.message}` : String(error)}`)
    }
  }

  useEffect(() => {
    const offs = [
      snail.on("open", ({ path }) => {
        history.pushState(null, "", path)
        setPath(path)
        record(`event open ${path}`)
      }),
      snail.on("appearance", (scheme) => record(`event appearance ${scheme}`)),
      snail.on("visibility", (state) => record(`event visibility ${state}`)),
    ]
    return () => offs.forEach((off) => off())
  }, [])

  return (
    <main className="mx-auto flex max-w-md flex-col gap-8 px-6 pt-6 pb-[max(env(safe-area-inset-bottom),16px)] text-gray-900">
      <Typography variant="body" level={3} className="text-gray-500">
        Route: <code className="font-mono">{path}</code>
        {snail.available ? "" : " · not running in Snail"}
      </Typography>

      <section className="flex flex-col gap-3">
        <Typography variant="subtitle" level={1}>
          Keyboard
        </Typography>
        <Input label="Name" />
      </section>

      <Section title="Camera">
        <Action onClick={() => open("camera")}>Camera</Action>
        <Action onClick={() => open("scan")}>Scan</Action>
        <Action onClick={() => open("scan-scroll")}>Scan (scrolling)</Action>
      </Section>

      <Section title="Dialogs">
        <Action onClick={run("alert", () => snail.ui.alert({ title: "Hello", message: "From the playground" }))}>Alert</Action>
        <Action onClick={run("confirm", () => snail.ui.confirm({ title: "Delete everything?", destructive: true }))}>Confirm</Action>
        <Action onClick={run("prompt", () => snail.ui.prompt({ title: "Your name", placeholder: "Snail" }))}>Prompt</Action>
        <Action
          onClick={run("actionSheet", () =>
            snail.ui.actionSheet({ title: "Pick one", actions: ["Edit", "Duplicate", "Delete"], destructive: "Delete" }),
          )}
        >
          Action sheet
        </Action>
        <Action onClick={run("toast", () => snail.ui.toast({ message: "Saved", kind: "success" }))}>Toast</Action>
        <Action onClick={run("share", () => snail.ui.share({ text: "Snail playground", url: "https://example.com" }))}>Share</Action>
      </Section>

      <Section title="Haptics">
        <Action onClick={() => snail.haptics.impact("light")}>Light</Action>
        <Action onClick={() => snail.haptics.impact("heavy")}>Heavy</Action>
        <Action onClick={() => snail.haptics.notify("success")}>Success</Action>
        <Action onClick={() => snail.haptics.selection()}>Selection</Action>
      </Section>

      <Section title="App">
        <Action onClick={() => snail.chrome.setTitle(`Playground ${new Date().toLocaleTimeString()}`)}>Set title</Action>
        <Action onClick={run("info", () => snail.app.info())}>Info</Action>
        <Action onClick={run("openURL", () => snail.app.openURL("https://github.com"))}>Open URL</Action>
        <Action onClick={() => snail.app.close()}>Close</Action>
      </Section>

      <Section title="Device">
        <Action onClick={run("scan.qr", () => snail.scan.qr())}>Scan QR</Action>
        <Action onClick={run("biometric", () => snail.auth.biometric("Unlock the playground"))}>Face ID</Action>
        <Action
          onClick={run("notify", () =>
            snail.notifications.schedule({
              id: "ping",
              title: "Playground",
              body: "Tap to open /from-notification",
              at: new Date(Date.now() + 5000),
              path: "/from-notification",
            }),
          )}
        >
          Notify in 5s
        </Action>
      </Section>

      <Section title="Storage">
        <Action onClick={run("secure.set", () => snail.secure.set("token", crypto.randomUUID()))}>Keychain set</Action>
        <Action onClick={run("secure.get", () => snail.secure.get("token"))}>Keychain get</Action>
        <Action
          onClick={run("localStorage", async () => {
            const count = Number(localStorage.getItem("count") ?? 0) + 1
            localStorage.setItem("count", String(count))
            return count
          })}
        >
          localStorage++
        </Action>
      </Section>

      <Section title="Network">
        <Action
          onClick={run("net.fetch", async () => {
            const res = await snail.net.fetch("https://api.github.com/zen")
            return `${res.status} ${await res.text()}`
          })}
        >
          net.fetch
        </Action>
        <Action
          onClick={run("fetch", async () => {
            const res = await fetch("https://api.github.com/zen")
            return `${res.status} ${await res.text()}`
          })}
        >
          plain fetch
        </Action>
      </Section>

      <ol className="flex flex-col gap-1 break-all font-mono text-xs text-gray-500">
        {log.map((line, i) => (
          <li key={log.length - i}>{line}</li>
        ))}
      </ol>
    </main>
  )
}

function Section({ title, children }: { title: string; children: ReactNode }) {
  return (
    <section className="flex flex-col gap-3">
      <Typography variant="subtitle" level={1}>
        {title}
      </Typography>
      <div className="grid grid-cols-2 gap-2">{children}</div>
    </section>
  )
}

function Action({ onClick, children }: { onClick: () => void; children: ReactNode }) {
  return (
    <Button variant="tertiary" size="lg" fullWidth onClick={onClick}>
      {children}
    </Button>
  )
}
