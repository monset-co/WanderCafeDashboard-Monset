// npm run vapid: makes the key pair for push notifications. Run once; keep the private key secret.
import { makeVapidKeys } from '../server/push.js'

const { publicKey, privateKey } = await makeVapidKeys()
console.log(`
wrangler.jsonc › vars (the app and the Worker both read it from there):
    VAPID_PUBLIC_KEY  = ${publicKey}

Cloudflare › your Worker › Settings › Variables and Secrets:
    VAPID_PRIVATE_KEY = ${privateKey}      <- add as a Secret
`)
