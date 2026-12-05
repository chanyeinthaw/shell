import { isShellError } from '@shell/sdk'
import { shell } from '@shell/sdk/promise'
import { Button, Input, Typography } from '@shell/ui'
import { useCallback, useEffect, useState, type ReactNode } from 'react'
import { CameraScreen } from './CameraScreen'
import { ScanScreen } from './ScanScreen'

type Screen = 'home' | 'camera' | 'scan' | 'scan-scroll'

/** Exercises every bridge call. Each button logs its result to the list at the bottom. */
export function App() {
  const [screen, setScreen] = useState<Screen>('home')
  const home = () => setScreen('home')
  if (screen === 'camera') return <CameraScreen onClose={home} />
  if (screen === 'scan' || screen === 'scan-scroll')
    return <ScanScreen scrolling={screen === 'scan-scroll'} onClose={home} />
  return <Home open={setScreen} />
}

interface LogLine {
  readonly id: number
  readonly text: string
}

let nextLogID = 0

/** Fires in five seconds and opens /from-notification when tapped. */
const scheduleNotification = () =>
  shell.notifications.schedule({
    id: 'ping',
    title: 'Playground',
    body: 'Tap to open /from-notification',
    at: new Date(Date.now() + 5000),
    path: '/from-notification',
  })

function Home({ open }: { open: (screen: Screen) => void }) {
  const [log, setLog] = useState<LogLine[]>([])
  const [path, setPath] = useState(location.pathname)

  const record = useCallback(
    (text: string) => setLog(prev => [{ id: nextLogID++, text }, ...prev].slice(0, 30)),
    [],
  )

  const run =
    <A,>(label: string, fn: () => Promise<A>) =>
    async () => {
      try {
        const result = await fn()
        record(`${label} → ${JSON.stringify(result) ?? 'ok'}`)
      } catch (error) {
        record(
          `${label} ✕ ${isShellError(error) ? `${error.code}: ${error.message}` : String(error)}`,
        )
      }
    }

  useEffect(() => {
    const offs = [
      shell.on('open', event => {
        history.pushState(null, '', event.path)
        setPath(event.path)
        record(`event open ${event.path}`)
      }),
      shell.on('appearance', scheme => record(`event appearance ${scheme}`)),
      shell.on('visibility', state => record(`event visibility ${state}`)),
    ]
    return () => offs.forEach(off => off())
  }, [record])

  return (
    <main className="mx-auto flex max-w-md flex-col gap-8 px-6 pt-6 pb-[max(env(safe-area-inset-bottom),16px)] text-gray-900">
      <Typography variant="body" level={3} className="text-gray-500">
        Route: <code className="font-mono">{path}</code>
        {shell.available ? '' : ' · not running in Shell'}
      </Typography>

      <section className="flex flex-col gap-3">
        <Typography variant="subtitle" level={1}>
          Keyboard
        </Typography>
        <Input label="Name" />
      </section>

      <Section title="Camera">
        <Action onClick={() => open('camera')}>Camera</Action>
        <Action onClick={() => open('scan')}>Scan</Action>
        <Action onClick={() => open('scan-scroll')}>Scan (scrolling)</Action>
      </Section>

      <Section title="Dialogs">
        <Action
          onClick={run('alert', () =>
            shell.ui.alert({ title: 'Hello', message: 'From the playground' }),
          )}
        >
          Alert
        </Action>
        <Action
          onClick={run('confirm', () =>
            shell.ui.confirm({ title: 'Delete everything?', destructive: true }),
          )}
        >
          Confirm
        </Action>
        <Action
          onClick={run('prompt', () =>
            shell.ui.prompt({ title: 'Your name', placeholder: 'Shell' }),
          )}
        >
          Prompt
        </Action>
        <Action
          onClick={run('actionSheet', () =>
            shell.ui.actionSheet({
              title: 'Pick one',
              actions: ['Edit', 'Duplicate', 'Delete'],
              destructive: 'Delete',
            }),
          )}
        >
          Action sheet
        </Action>
        <Action onClick={run('toast', () => shell.ui.toast({ message: 'Saved', kind: 'success' }))}>
          Toast
        </Action>
        <Action
          onClick={run('share', () =>
            shell.ui.share({ text: 'Shell playground', url: 'https://example.com' }),
          )}
        >
          Share
        </Action>
      </Section>

      <Section title="Haptics">
        <Action onClick={() => shell.haptics.impact('light')}>Light</Action>
        <Action onClick={() => shell.haptics.impact('heavy')}>Heavy</Action>
        <Action onClick={() => shell.haptics.notify('success')}>Success</Action>
        <Action onClick={() => shell.haptics.selection()}>Selection</Action>
      </Section>

      <Section title="App">
        <Action
          onClick={() => shell.chrome.setTitle(`Playground ${new Date().toLocaleTimeString()}`)}
        >
          Set title
        </Action>
        <Action onClick={run('info', () => shell.app.info())}>Info</Action>
        <Action onClick={run('openURL', () => shell.app.openURL('https://github.com'))}>
          Open URL
        </Action>
        <Action onClick={() => shell.app.close()}>Close</Action>
      </Section>

      <Section title="Device">
        <Action onClick={run('scan.qr', () => shell.scan.qr())}>Scan QR</Action>
        <Action onClick={run('biometric', () => shell.auth.biometric('Unlock the playground'))}>
          Face ID
        </Action>
        <Action onClick={run('notify', scheduleNotification)}>Notify in 5s</Action>
      </Section>

      <Section title="Storage">
        <Action onClick={run('secure.set', () => shell.secure.set('token', crypto.randomUUID()))}>
          Keychain set
        </Action>
        <Action onClick={run('secure.get', () => shell.secure.get('token'))}>Keychain get</Action>
        <Action
          onClick={run('localStorage', async () => {
            const count = Number(localStorage.getItem('count') ?? 0) + 1
            localStorage.setItem('count', String(count))
            return count
          })}
        >
          localStorage++
        </Action>
      </Section>

      <Section title="Network">
        <Action
          onClick={run('net.fetch', async () => {
            const res = await shell.net.fetch('https://api.github.com/zen')
            return `${res.status} ${await res.text()}`
          })}
        >
          net.fetch
        </Action>
        <Action
          onClick={run('fetch', async () => {
            const res = await fetch('https://api.github.com/zen')
            return `${res.status} ${await res.text()}`
          })}
        >
          plain fetch
        </Action>
      </Section>

      <ol className="flex flex-col gap-1 break-all font-mono text-xs text-gray-500">
        {log.map(line => (
          <li key={line.id}>{line.text}</li>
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
