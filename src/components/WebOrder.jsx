import { CalendarClock, MapPin, Navigation, NotebookPen, Phone } from 'lucide-react'
import { money } from '../lib/util.js'

// A website order's details as labelled rows, shared by the order board and the Sales receipt.
// o: { mode, ready_at, phone, notes, address, lat, lng, fee }; any of them may be missing.

// Google Maps for the pin. On a phone this opens the Maps app (or asks which app to use).
export const mapsUrl = (lat, lng) => `https://www.google.com/maps/search/?api=1&query=${Number(lat).toFixed(6)},${Number(lng).toFixed(6)}`

export const readyText = (t) =>
  new Date(t).toLocaleString('en-PH', { timeZone: 'Asia/Manila', weekday: 'short', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' })

// Phone numbers as typed by the guest ("0917 123 4567"): dialable for tel: links
const dial = (p) => p.replace(/[^\d+]/g, '')

function Row({ Icon, label, children, tone = '' }) {
  return (
    <div className={`flex items-start gap-2.5 ${tone}`}>
      <Icon className="mt-0.5 size-4 shrink-0 text-teal" aria-hidden="true" />
      <div className="min-w-0 flex-1">
        <p className="text-[11px] font-bold tracking-wider text-bean uppercase">{label}</p>
        <div className="text-sm leading-snug font-semibold break-words text-espresso">{children}</div>
      </div>
    </div>
  )
}

export function WebDetails({ o, showWhen = true }) {
  const delivery = o.mode === 'delivery'
  const pinned = o.lat != null && o.lng != null
  return (
    <div className="space-y-2.5">
      {showWhen && o.ready_at && (
        <Row Icon={CalendarClock} label={delivery ? 'Deliver at' : o.mode === 'dine-in' ? 'Table at' : 'Ready at'}>
          {readyText(o.ready_at)}
        </Row>
      )}
      {o.phone && (
        <Row Icon={Phone} label="Phone">
          <a href={`tel:${dial(o.phone)}`} className="text-teal-deep underline underline-offset-2">{o.phone}</a>
        </Row>
      )}
      {o.notes && (
        <div className="flex items-start gap-2.5 rounded-lg bg-honey/10 px-3 py-2">
          <NotebookPen className="mt-0.5 size-4 shrink-0 text-honey" aria-hidden="true" />
          <div className="min-w-0">
            <p className="text-[11px] font-bold tracking-wider text-honey uppercase">Guest's note</p>
            <p className="text-sm font-semibold break-words text-espresso">{o.notes}</p>
          </div>
        </div>
      )}
      {delivery && (
        <div className="space-y-2.5 rounded-lg bg-teal/6 p-3 ring-1 ring-teal/15">
          {o.address && (
            <Row Icon={MapPin} label="Deliver to">
              {o.address}
            </Row>
          )}
          {o.fee != null && <p className="pl-6.5 text-xs font-semibold text-bean">Delivery fee {money(o.fee)} (included in the total)</p>}
          {pinned && (
            <a
              href={mapsUrl(o.lat, o.lng)}
              target="_blank"
              rel="noreferrer"
              className="press flex h-11 w-full items-center justify-center gap-2 rounded-lg bg-teal-deep text-sm font-bold text-paper"
            >
              <Navigation className="size-4" aria-hidden="true" /> Open the pin in Maps
            </a>
          )}
        </div>
      )}
    </div>
  )
}
