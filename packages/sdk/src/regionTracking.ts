import { Effect, Queue, Stream } from 'effect'
import type { Rect } from './schemas.ts'

export const emptyRect: Rect = { x: 0, y: 0, width: 0, height: 0 }

/** The element's box in the visible viewport (what the native preview shows), clipped; empty when off-screen. */
export const measure = (element: HTMLElement): Rect => {
  const box = element.getBoundingClientRect()
  const viewport = window.visualViewport
  const offsetX = viewport?.offsetLeft ?? 0
  const offsetY = viewport?.offsetTop ?? 0
  const left = Math.max(box.left - offsetX, 0)
  const top = Math.max(box.top - offsetY, 0)
  const right = Math.min(box.right - offsetX, viewport?.width ?? window.innerWidth)
  const bottom = Math.min(box.bottom - offsetY, viewport?.height ?? window.innerHeight)
  return right > left && bottom > top
    ? { x: left, y: top, width: right - left, height: bottom - top }
    : emptyRect
}

const sameRect = (a: Rect, b: Rect) =>
  a.x === b.x && a.y === b.y && a.width === b.width && a.height === b.height

/** One animation-frame tick per burst of scroll, resize, visual-viewport or element-size changes. */
const frames = (element: HTMLElement) =>
  Stream.callback<void>(queue =>
    Effect.acquireRelease(
      Effect.sync(() => {
        let frame = 0
        const tick = () => {
          frame = 0
          Queue.offerUnsafe(queue, undefined)
        }
        const schedule = () => {
          frame ||= requestAnimationFrame(tick)
        }
        const options = { capture: true, passive: true } as const
        // oxlint-disable-next-line web/no-raw-resize-observer -- tracks an app element for the native camera, not React layout
        const resize = new ResizeObserver(schedule)
        resize.observe(element)
        window.addEventListener('scroll', schedule, options)
        window.addEventListener('resize', schedule)
        window.visualViewport?.addEventListener('resize', schedule)
        window.visualViewport?.addEventListener('scroll', schedule)
        schedule()
        return () => {
          cancelAnimationFrame(frame)
          resize.disconnect()
          window.removeEventListener('scroll', schedule, options)
          window.removeEventListener('resize', schedule)
          window.visualViewport?.removeEventListener('resize', schedule)
          window.visualViewport?.removeEventListener('scroll', schedule)
        }
      }),
      cleanup => Effect.sync(cleanup),
    ),
  )

/**
 * The element's visible rect whenever it changes, measured at most once per animation frame.
 * Scroll listeners use the capture phase, so nested scroll containers count. When the element
 * leaves the DOM the stream emits an empty rect (pausing detection) and ends.
 */
export const trackElement = (element: HTMLElement): Stream.Stream<Rect> =>
  frames(element).pipe(
    Stream.map(() => (element.isConnected ? measure(element) : undefined)),
    Stream.takeUntil(rect => rect === undefined),
    Stream.map(rect => rect ?? emptyRect),
    Stream.changesWith(sameRect),
  )
