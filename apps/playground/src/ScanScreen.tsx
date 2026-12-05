import { shell } from '@shell/sdk/promise'
import { useEffect, useRef, useState } from 'react'
import { Pill } from './CameraScreen'
import { useCamera } from './useCamera'

let nextCodeID = 0

interface Code {
  id: number
  value: string
  symbology: string
  at: string
}

/**
 * Scanner with a framed detection region. `scrolling` puts the frame inside scrolling content
 * to exercise region tracking: the frame moves with the page and detection pauses off-screen.
 */
export function ScanScreen({ scrolling, onClose }: { scrolling: boolean; onClose: () => void }) {
  const frame = useRef<HTMLDivElement>(null)
  const error = useCamera({ detect: ['qr', 'ean13', 'code128', 'pdf417'] }, frame)
  const [codes, setCodes] = useState<Code[]>([])

  useEffect(
    () =>
      shell.on('camera.code', ({ value, symbology }) => {
        shell.haptics.notify('success')
        setCodes(prev =>
          [
            { id: nextCodeID++, value, symbology, at: new Date().toLocaleTimeString() },
            ...prev,
          ].slice(0, 8),
        )
      }),
    [],
  )

  const viewfinder = (
    <div ref={frame} className="mx-auto size-64 shrink-0 rounded-3xl border-4 border-white" />
  )

  const list = (
    <ol className="flex flex-col gap-1 rounded-2xl bg-black/50 p-3 font-mono text-xs break-all">
      {codes.length === 0 ? <li>Point the frame at a code</li> : null}
      {codes.map(code => (
        <li key={code.id}>
          {code.at} {code.symbology}: {code.value}
        </li>
      ))}
    </ol>
  )

  const top = (
    <div className="flex items-start justify-between gap-3">
      <Pill onClick={onClose}>Done</Pill>
      {error && <p className="rounded-xl bg-black/50 px-3 py-2 text-sm">{error}</p>}
    </div>
  )

  if (!scrolling) {
    return (
      <div className="fixed inset-0 flex flex-col justify-between gap-4 p-4 pb-[max(env(safe-area-inset-bottom),16px)] text-white">
        {top}
        {viewfinder}
        {list}
      </div>
    )
  }

  return (
    <div className="flex flex-col gap-4 p-4 pb-[max(env(safe-area-inset-bottom),16px)] text-white">
      {top}
      {list}
      <Filler label="Scroll down to the frame" />
      {viewfinder}
      <Filler label="Scroll the frame off-screen: detection pauses" />
    </div>
  )
}

function Filler({ label }: { label: string }) {
  return (
    <div className="flex h-[70vh] items-center justify-center rounded-3xl bg-black/40 text-sm">
      {label}
    </div>
  )
}
