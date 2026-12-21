import { supabase } from './supabase.js'

// Menu photos (Inventory › Details), shown on the website's menu. They live in the public menu-photos bucket:
//   <name>.webp     the photo, at most 800 px on its long side (the website's item details)
//   <name>-sm.webp  a 256 px square crop (menu cards and the cart)
// The photo is shrunk here in the browser, so a 5 MB phone photo goes up as roughly 60 KB plus 12 KB. Every
// upload gets a new name, which lets the website cache photos forever: a replaced photo is a new URL.
// Browsers that can't write WebP (older Safari) send JPEG instead.

const BUCKET = 'menu-photos'
const BIG = 800
const SMALL = 256

export const photoUrl = (path) => path && `${import.meta.env.VITE_SUPABASE_URL}/storage/v1/object/public/${BUCKET}/${path}`
export const thumbOf = (path) => path?.replace(/\.(webp|jpg)$/, '-sm.$1')

function encode(bitmap, w, h, crop, type, quality) {
  const canvas = document.createElement('canvas')
  canvas.width = w
  canvas.height = h
  const ctx = canvas.getContext('2d')
  ctx.imageSmoothingQuality = 'high'
  ctx.drawImage(bitmap, crop.x, crop.y, crop.w, crop.h, 0, 0, w, h)
  return new Promise((resolve, reject) => canvas.toBlob((b) => (b ? resolve(b) : reject(new Error('Could not read that photo.'))), type, quality))
}

// file -> { big, small, ext }
async function shrink(file) {
  let bitmap
  try {
    bitmap = await createImageBitmap(file, { imageOrientation: 'from-image' })
  } catch {
    throw new Error('That file isn’t a photo this browser can open. Try a JPEG or PNG.')
  }
  const { width: W, height: H } = bitmap
  const scale = Math.min(1, BIG / Math.max(W, H))
  const side = Math.min(W, H)
  const full = { x: 0, y: 0, w: W, h: H }
  const square = { x: (W - side) / 2, y: (H - side) / 2, w: side, h: side }
  let big = await encode(bitmap, Math.round(W * scale), Math.round(H * scale), full, 'image/webp', 0.8)
  const type = big.type === 'image/webp' ? 'image/webp' : 'image/jpeg'
  if (type === 'image/jpeg') big = await encode(bitmap, Math.round(W * scale), Math.round(H * scale), full, type, 0.82)
  const n = Math.min(SMALL, side)
  const small = await encode(bitmap, n, n, square, type, 0.75)
  bitmap.close?.()
  return { big, small, type, ext: type === 'image/webp' ? 'webp' : 'jpg' }
}

const upload = (path, blob, type) =>
  supabase.storage.from(BUCKET).upload(path, blob, { contentType: type, cacheControl: '31536000', upsert: false })

const removeFiles = (path) => path && supabase.storage.from(BUCKET).remove([path, thumbOf(path)])

// Replace (file) or remove (null) a product's photo. Returns the new image_path. The old files are deleted
// only after the product points at the new ones, so the website never shows a broken photo.
export async function setPhoto(product, file) {
  let path = null
  if (file) {
    if (file.size > 30 * 1024 * 1024) throw new Error('That photo is over 30 MB. Pick a smaller one.')
    const { big, small, type, ext } = await shrink(file)
    const slug = product.code.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '') || 'item'
    path = `${slug}-${Date.now().toString(36)}${Math.random().toString(36).slice(2, 6)}.${ext}`
    const [a, b] = await Promise.all([upload(path, big, type), upload(thumbOf(path), small, type)])
    if (a.error || b.error) {
      await removeFiles(path)
      throw new Error((a.error ?? b.error).message)
    }
  }
  const { error } = await supabase.from('products').update({ image_path: path }).eq('id', product.id)
  if (error) {
    await removeFiles(path)
    throw new Error(error.message)
  }
  await removeFiles(product.image_path) // best effort: a leftover file costs a few KB, nothing else
  return path
}
