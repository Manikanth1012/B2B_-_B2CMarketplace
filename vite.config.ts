import { defineConfig, loadEnv } from 'vite'
import type { Plugin } from 'vite'
import react from '@vitejs/plugin-react'
import { netlifyHeaders } from './src/lib/securityHeaders'

/* dist/_headers for Netlify and Cloudflare Pages, built from the project's
   own Supabase URL (spec 38 part 9, SEC-18), so no placeholder is deployed.
   CSP_REPORT_URL (https) adds CSP reporting; HSTS_PRELOAD=true adds preload,
   for a production apex only. */
function securityHeaders(mode: string): Plugin {
  return {
    name: 'aventa-security-headers',
    apply: 'build',
    generateBundle() {
      const env = { ...loadEnv(mode, process.cwd(), 'VITE_'), ...process.env }
      if (!env.VITE_SUPABASE_URL) this.warn('VITE_SUPABASE_URL is not set: dist/_headers allows no Supabase origin.')
      this.emitFile({
        type: 'asset',
        fileName: '_headers',
        source: netlifyHeaders({
          supabaseUrl: env.VITE_SUPABASE_URL,
          reportUrl: env.CSP_REPORT_URL,
          preload: env.HSTS_PRELOAD === 'true',
        }),
      })
    },
  }
}

export default defineConfig(({ mode }) => ({
  plugins: [react(), securityHeaders(mode)],
  server: {
    port: 5173,
    /* Localhost only (spec 38 part 9, SEC-19): a dev server on every
       interface serves the source and .env to the whole network. Opt in
       with `npm run dev -- --host` when a phone on the LAN needs it. */
    host: false,
  },
  build: {
    rollupOptions: {
      output: {
        /* Libraries every surface needs, in chunks of their own: they change
           far less often than the app, so they stay cached across deploys,
           and they keep the entry chunk to the app's own shell. lucide-react
           is grouped too, because left alone it becomes one tiny chunk per
           icon shared between two screens. */
        manualChunks(id) {
          if (!id.includes('node_modules')) return undefined
          if (/[\\/]node_modules[\\/](react|react-dom|scheduler)[\\/]/.test(id)) return 'vendor-react'
          if (/[\\/]node_modules[\\/](@supabase|iceberg-js)[\\/]/.test(id)) return 'vendor-supabase'
          if (/[\\/]node_modules[\\/]lucide-react[\\/]/.test(id)) return 'vendor-icons'
          return undefined
        },
      },
    },
  },
  resolve: {
    alias: {
      '@': '/src',
    },
  },
}))
