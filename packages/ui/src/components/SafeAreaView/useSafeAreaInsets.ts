"use client";

import { useEffect, useState } from "react";

const defaultSafeAreaInsets = {
  top: 0,
  right: 0,
  bottom: 0,
  left: 0,
};

const pixels = (value: string) => Number.parseFloat(value) || 0;

/** Reads the webview's CSS safe-area environment values as numbers. */
function useSafeAreaInsets() {
  const [safeAreaInsets, setSafeAreaInsets] = useState(defaultSafeAreaInsets);

  useEffect(() => {
    const probe = document.createElement("div");
    probe.style.cssText = [
      "position:fixed",
      "visibility:hidden",
      "pointer-events:none",
      "padding-top:env(safe-area-inset-top,0px)",
      "padding-right:env(safe-area-inset-right,0px)",
      "padding-bottom:env(safe-area-inset-bottom,0px)",
      "padding-left:env(safe-area-inset-left,0px)",
    ].join(";");
    document.body.appendChild(probe);

    const update = () => {
      const style = getComputedStyle(probe);
      setSafeAreaInsets({
        top: pixels(style.paddingTop),
        right: pixels(style.paddingRight),
        bottom: pixels(style.paddingBottom),
        left: pixels(style.paddingLeft),
      });
    };

    update();
    window.addEventListener("resize", update);
    return () => {
      window.removeEventListener("resize", update);
      probe.remove();
    };
  }, []);

  return safeAreaInsets;
}

export { useSafeAreaInsets };
