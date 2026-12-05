import type { Facing, Photo } from '@shell/sdk'
import { shell } from '@shell/sdk/promise'
import { useState } from 'react'
import { useCamera } from './useCamera'

/** Plain camera: shutter, front/back, torch, zoom and a strip of captured photos. */
export function CameraScreen({ onClose }: { onClose: () => void }) {
  const error = useCamera({ facing: 'back' })
  const [facing, setFacing] = useState<Facing>('back')
  const [torch, setTorch] = useState(false)
  const [zoom, setZoom] = useState(1)
  const [photos, setPhotos] = useState<Photo[]>([])
  const [status, setStatus] = useState<string>()

  const report = (cause: unknown) =>
    setStatus(cause instanceof Error ? cause.message : String(cause))

  const shoot = async () => {
    shell.haptics.impact('medium')
    try {
      const photo = await shell.camera.capture(0.8)
      setPhotos(prev => [photo, ...prev])
      // Proves the URL is fetchable from the app's own origin.
      const blob = await (await fetch(photo.url)).blob()
      setStatus(`${photo.width}×${photo.height}, ${Math.round(blob.size / 1024)} KB`)
    } catch (e) {
      report(e)
    }
  }

  const flip = () => {
    const next = facing === 'back' ? 'front' : 'back'
    shell.camera.setFacing(next).then(() => {
      setFacing(next)
      setTorch(false)
    }, report)
  }

  return (
    <div className="fixed inset-0 flex flex-col justify-between p-4 pb-[max(env(safe-area-inset-bottom),16px)] text-white">
      <div className="flex items-start justify-between gap-3">
        <Pill onClick={onClose}>Done</Pill>
        {(error ?? status) && (
          <p className="rounded-xl bg-black/50 px-3 py-2 text-sm">{error ?? status}</p>
        )}
      </div>

      <div className="flex flex-col gap-4">
        {photos.length > 0 && (
          <div className="flex gap-2 overflow-x-auto">
            {photos.map(photo => (
              <img
                key={photo.url}
                src={photo.url}
                alt=""
                className="h-16 w-12 shrink-0 rounded-lg object-cover"
              />
            ))}
          </div>
        )}

        <label className="flex items-center gap-3 rounded-full bg-black/50 px-4 py-2 text-sm">
          {zoom.toFixed(1)}×
          <input
            type="range"
            min={1}
            max={5}
            step={0.1}
            value={zoom}
            className="flex-1"
            onChange={e => {
              const factor = Number(e.target.value)
              setZoom(factor)
              shell.camera.setZoom(factor).catch(report)
            }}
          />
        </label>

        <div className="flex items-center justify-between">
          <Pill onClick={flip}>{facing === 'back' ? 'Front' : 'Back'}</Pill>
          <button
            type="button"
            aria-label="Take photo"
            onClick={shoot}
            className="size-18 rounded-full border-4 border-white bg-white/30 active:bg-white/70"
          />
          <Pill onClick={() => shell.camera.setTorch(!torch).then(() => setTorch(!torch), report)}>
            Torch {torch ? 'on' : 'off'}
          </Pill>
        </div>
      </div>
    </div>
  )
}

export function Pill({ onClick, children }: { onClick: () => void; children: React.ReactNode }) {
  return (
    <button
      type="button"
      onClick={onClick}
      className="h-10 rounded-full bg-black/50 px-4 text-sm font-semibold text-white"
    >
      {children}
    </button>
  )
}
