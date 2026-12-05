import tailwindcss from '@tailwindcss/vite'
import react from '@vitejs/plugin-react'
import { defineConfig } from 'vite-plus'

// Apps are served from the root of their own `miniapp://<id>/` origin.
export default defineConfig({
  base: '/',
  plugins: [react(), tailwindcss()],
})
