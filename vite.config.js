import { readFileSync } from 'node:fs'
import { defineConfig } from 'vite'
import react from '@vitejs/plugin-react'
import tailwindcss from '@tailwindcss/vite'

// Libraries get their own files so a deploy only changes the app's small chunk;
// devices keep the cached React / Supabase / motion files between updates.
const vendor = (name, pkgs) => ({ name, test: new RegExp(`node_modules[\\\\/](${pkgs})[\\\\/]`) })

// The push public key comes from wrangler.jsonc, the same one the Worker signs with, so the two can't differ.
// A damaged key stops the build here instead of failing on people's phones.
const vapid = readFileSync(new URL('wrangler.jsonc', import.meta.url), 'utf8').match(/"VAPID_PUBLIC_KEY":\s*"([^"]*)"/)?.[1] ?? ''
const bytes = Buffer.from(vapid, 'base64url')
if (vapid && (bytes.length !== 65 || bytes[0] !== 4)) throw new Error('VAPID_PUBLIC_KEY in wrangler.jsonc is not a complete key (npm run vapid prints one).')

export default defineConfig({
  define: { __VAPID_PUBLIC_KEY__: JSON.stringify(vapid) },
  plugins: [react(), tailwindcss()],
  build: {
    rolldownOptions: {
      output: {
        codeSplitting: {
          groups: [
            vendor('react', 'react|react-dom|scheduler|react-router'),
            vendor('supabase', '@supabase'),
            vendor('motion', 'motion|motion-dom|motion-utils|framer-motion'),
          ],
        },
      },
    },
  },
})
