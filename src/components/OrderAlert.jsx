import { useCallback, useEffect, useRef, useState } from 'react'
import { AnimatePresence, motion } from 'motion/react'
import { BellRing, Check, CircleAlert, VolumeX } from 'lucide-react'
import { useNavigate } from 'react-router'
import { chime, useSoundReady } from '../lib/chime.js'
import { supabase } from '../lib/supabase.js'
import { money, ORDER_TYPE, plural, receiptNo } from '../lib/util.js'
import { BTN, EASE_OUT, useToast } from './ui.jsx'
import { readyText } from './WebOrder.jsx'

const POLL = 5000
const CHIMES = 3
const GAP = 4000

// Website orders nobody has acknowledged yet, on any page. Shell runs this once.
export function useNewOrders() {
  const notify = useToast()
  const sound = useSoundReady()
  const [orders, setOrders] = useState([])
  const [problem, setProblem] = useState(null)
  const acked = useRef(new Set()) // tapped here: a poll already on its way must not bring them back
  const heard = useRef(new Set())
  const ringing = useRef()

  // ponytail: polls like the order board (RLS keeps website orders out of realtime for staff), but in the
  // background too: that's when a sound matters most.
  useEffect(() => {
    let live = true
    let timer
    let fails = 0
    const load = async () => {
      const { data, error } = await supabase.rpc('new_web_orders').then((r) => r, (e) => ({ error: e }))
      if (!live) return
      if (error) {
        if (++fails >= 3) setProblem(error.message)
      } else {
        fails = 0
        setProblem(null)
        setOrders(data.filter((o) => !acked.current.has(o.id)))
      }
      timer = setTimeout(load, POLL)
    }
    load()
    return () => ((live = false), clearTimeout(timer))
  }, [])

  // Each order rings once (three chimes). One that came while sound was blocked rings when it's allowed.
  useEffect(() => {
    if (!orders.length) return clearTimeout(ringing.current)
    const fresh = orders.filter((o) => !heard.current.has(o.id))
    if (!sound || !fresh.length) return
    fresh.forEach((o) => heard.current.add(o.id))
    clearTimeout(ringing.current)
    let left = CHIMES
    const ring = () => {
      chime()
      if (--left) ringing.current = setTimeout(ring, GAP)
    }
    ring()
  }, [orders, sound])
  useEffect(() => () => clearTimeout(ringing.current), [])

  const count = orders.length
  useEffect(() => {
    if (!count) return
    const title = document.title
    document.title = `(${count}) New order${count === 1 ? '' : 's'}`
    return () => (document.title = title)
  }, [count])

  const ack = useCallback(async () => {
    const taken = orders
    const ids = taken.map((o) => o.id)
    ids.forEach((id) => acked.current.add(id))
    setOrders((os) => os.filter((o) => !ids.includes(o.id)))
    const { error } = await supabase.rpc('ack_web_orders', { p_sale_ids: ids }).then((r) => r, (e) => ({ error: e }))
    if (error) {
      ids.forEach((id) => acked.current.delete(id))
      setOrders((os) => [...taken, ...os.filter((o) => !ids.includes(o.id))])
      return notify(`Couldn't save that: ${error.message}`, { tone: 'bad' })
    }
    dispatchEvent(new Event('wander-orders-seen'))
  }, [orders, notify])

  return { orders, problem, sound, ack }
}

export function OrderAlert({ orders, problem, sound, ack }) {
  const navigate = useNavigate()
  const n = orders.length
  return (
    <>
      <div role="alert" className="pointer-events-none fixed inset-x-0 top-16 z-[65] flex justify-center px-3 lg:top-4">
        <AnimatePresence>
          {n > 0 && (
            <motion.div
              initial={{ opacity: 0, transform: 'translateY(-24px) scale(0.97)' }}
              animate={{ opacity: 1, transform: 'translateY(0px) scale(1)' }}
              exit={{ opacity: 0, transition: { duration: 0.15 } }}
              transition={{ duration: 0.3, ease: EASE_OUT }}
              className="pointer-events-auto w-full max-w-2xl rounded-2xl bg-tomato p-4 text-paper shadow-[0_20px_60px_-12px_rgb(51_36_28/0.7)] ring-4 ring-paper sm:p-5"
            >
              <div className="flex items-center gap-3">
                <BellRing className="size-8 shrink-0" aria-hidden="true" />
                <p className="font-display text-2xl leading-tight font-semibold sm:text-3xl">{n === 1 ? 'New website order' : `${n} new website orders`}</p>
              </div>
              <ul className="mt-3 max-h-[40dvh] space-y-2 overflow-y-auto">
                {orders.map((o) => (
                  <li key={o.id} className="flex items-start justify-between gap-3 border-t border-paper/30 pt-2">
                    <div className="min-w-0">
                      <p className="text-lg font-bold break-words">{o.customer_name ?? 'Website order'} <span className="tabular text-base font-semibold">{receiptNo(o.sale_no)}</span></p>
                      <p className="font-semibold">{ORDER_TYPE[o.order_type] ?? 'Order'} · {plural(Number(o.item_count), 'item')}{o.ready_at && ` · ${readyText(o.ready_at)}`}</p>
                    </div>
                    <p className="tabular shrink-0 text-xl font-bold">{money(o.total)}</p>
                  </li>
                ))}
              </ul>
              <div className="mt-4 grid grid-cols-2 gap-2">
                <button type="button" onClick={ack} className="press inline-flex h-13 items-center justify-center gap-2 rounded-lg bg-paper px-4 text-lg font-bold text-tomato focus-visible:outline-paper">
                  <Check className="size-5" aria-hidden="true" /> Got it
                </button>
                <button type="button" onClick={() => (ack(), navigate('/orders'))} className="press h-13 rounded-lg px-4 text-lg font-bold text-paper ring-2 ring-paper/70 focus-visible:outline-paper">
                  {n === 1 ? 'View order' : 'View orders'}
                </button>
              </div>
            </motion.div>
          )}
        </AnimatePresence>
      </div>

      <div className="pointer-events-none fixed inset-x-0 bottom-[max(5rem,env(safe-area-inset-bottom))] z-[64] flex flex-col items-center gap-2 px-4">
        {problem && (
          <p role="status" className="flex max-w-lg items-start gap-2 rounded-xl bg-tomato px-4 py-3 text-sm font-semibold text-paper shadow-lg">
            <CircleAlert className="mt-0.5 size-4 shrink-0" aria-hidden="true" /> <span>Order alerts aren't working. {problem}</span>
          </p>
        )}
        {/* Any tap turns sound on (lib/chime.js), this button included. Late, so it doesn't flash where sound is allowed. */}
        {!sound && (
          <motion.button type="button" initial={{ opacity: 0 }} animate={{ opacity: 1 }} transition={{ delay: 1, duration: 0.2 }} className={`${BTN.primary} pointer-events-auto shadow-lg`}>
            <VolumeX className="size-5" aria-hidden="true" /> Tap to turn on order sounds
          </motion.button>
        )}
      </div>
    </>
  )
}
