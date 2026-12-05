import { snail } from "@snail/sdk";

type NotificationType = "success" | "warning" | "error";
type ImpactStyle = "light" | "medium" | "heavy";

const haptics = {
  notification: (type: NotificationType) => {
    snail.haptics.notify(type);
  },

  selection: () => {
    snail.haptics.selection();
  },

  impact: (type: ImpactStyle) => {
    snail.haptics.impact(type);
  },
};

/**
 * Wraps a function with haptic feedback.
 * @param fn The function to wrap (can be undefined)
 * @param hapticFn The haptic feedback function to call (defaults to selection)
 * @returns A new function that triggers haptic feedback and calls the original function if provided
 */
export function withHaptics<T extends (...args: any[]) => any>(
  fn: T | undefined,
  hapticFn: () => void = haptics.selection,
): T {
  return ((...args: Parameters<T>) => {
    hapticFn();

    if (!fn) {
      return undefined as ReturnType<T>;
    }

    return fn(...args) as ReturnType<T>;
  }) as T;
}

export default haptics;
export type { NotificationType, ImpactStyle };
