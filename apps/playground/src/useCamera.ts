import { isShellError, type Shell } from '@shell/sdk'
import { shell } from '@shell/sdk/promise'
import { useEffect, useState, type RefObject } from 'react'

/**
 * Runs the camera while the calling screen is mounted: clears the page background so the preview
 * shows through, restarts after the app returns to the foreground, and restores everything on unmount.
 * `regionRef` becomes the tracked detection region once it's attached.
 */
export function useCamera(
  options: Omit<Shell.CameraOptions, 'region'>,
  regionRef?: RefObject<HTMLElement | null>,
) {
  const [error, setError] = useState<string>()

  useEffect(() => {
    const root = document.documentElement
    root.style.background = document.body.style.background = 'transparent'

    const start = () =>
      shell.camera
        .start(regionRef?.current ? { ...options, region: regionRef.current } : options)
        .then(() => setError(undefined))
        .catch((cause: unknown) =>
          setError(isShellError(cause) ? `${cause.code}: ${cause.message}` : String(cause)),
        )

    void start()
    const off = shell.on('visibility', state => state === 'foreground' && void start())
    return () => {
      off()
      void shell.camera.stop()
      root.style.background = document.body.style.background = ''
    }
    // Options are fixed for the screen's lifetime.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [])

  return error
}
