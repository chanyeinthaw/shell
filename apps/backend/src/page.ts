import { shellIcon } from './shellIcon.ts'

/**
 * The sign-in sheet Shell opens: Shell glyph, a sign-in button and a smaller create-account link,
 * styled like @shell/ui. /auth.js (built from browser.ts) runs the passkey ceremony.
 */
export const authorizePage = (flowId: string) =>
  `<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>Shell</title><style>:root{color-scheme:light;font:16px -apple-system,system-ui,sans-serif;color:#181818;background:#fff}body{margin:0;min-height:100svh;display:grid;place-items:center}main{width:min(340px,86vw);display:grid;justify-items:center;gap:16px;text-align:center}svg{width:120px;height:auto;margin-bottom:24px}button{font:inherit;cursor:pointer;-webkit-tap-highlight-color:transparent}#login{width:100%;height:56px;border:0;border-radius:999px;background:#181818;color:#fff;font-weight:600}#register{border:0;background:none;padding:8px;color:#717680;font-size:14px;font-weight:500}button:disabled{opacity:.4}#error{color:#c4211c;font-size:14px;margin:0;min-height:1.4em}</style><main data-flow="${flowId}">${shellIcon}<button id="login">Sign in with passkey</button><button id="register">Create account with passkey</button><p id="error" role="alert"></p></main><script type="module" src="/auth.js"></script></html>`
