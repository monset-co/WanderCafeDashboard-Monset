import { useCallback, useEffect, useRef, useState } from 'react'
import { AnimatePresence, motion } from 'motion/react'
import { BadgeCheck, Bike, CalendarClock, Check, ChevronDown, Clock, ExternalLink, Hourglass, NotebookPen, ReceiptText, RotateCcw, UserRound, Wallet } from 'lucide-react'
import { Link } from 'react-router'
import { LatestUpdate } from '../components/LatestUpdate.jsx'
import { supabase } from '../lib/supabase.js'
import { cents, fmtDateTime, money, ORDER_TYPE, ORDER_TYPES, receiptNo } from '../lib/util.js'
import { useAuth } from '../auth.jsx'
import { BTN, CARD, Chips, PageHeader, Problem, Sheet, useToast } from '../components/ui.jsx'
import { TYPE_ICON } from './Register.jsx'
import { readyText, WebDetails } from '../components/WebOrder.jsx'

const time = (t) => new Date(t).toLocaleTimeString('en-PH', { timeZone: 'Asia/Manila', hour: 'numeric', minute: '2-digit' })
const mins = (from, to = Date.now()) => Math.max(0, Math.floor((new Date(to) - new Date(from)) / 60000))
// Waiting time as words and a tone: on time, getting long, overdue.
const wait = (m) => (m >= 25 ? ['bg-tomato/10 text-tomato', `${m} min`] : m >= 15 ? ['bg-honey/12 text-honey', `${m} min`] : ['bg-parchment/70 text-bean', m < 1 ? 'Just now' : `${m} min`])

// The kitchen and counter's board: every order rung up today, preparing until someone taps Done.
export default function Orders() {
  const notify = useToast()
  const { isManager } = useAuth()
  const [openId, setOpenId] = useState(null) // the order whose details are open
  const [orders, setOrders] = useState(null)
  const [upcoming, setUpcoming] = useState([]) // website pre-orders for a later date
  const [error, setError] = useState(null)
  const [type, setType] = useState('all')
  const [, tick] = useState(0)

  const saving = useRef(0) // a poll that lands mid-save would flash the card back
  const load = useCallback(async () => {
    const [{ data, error }, later] = await Promise.all([supabase.rpc('order_board'), supabase.rpc('upcoming_web_orders')])
    if (saving.current) return
    if (error) return setError(error.message)
    setError(null)
    setOrders(data)
    if (!later.error) setUpcoming(later.data ?? [])
  }, [])
  // ponytail: polls every 5s (staff can't receive each other's sales over realtime, RLS); fine for one cafe.
  useEffect(() => {
    load()
    const poll = setInterval(() => document.visibilityState === 'visible' && load(), 5000)
    const clock = setInterval(() => tick((n) => n + 1), 30000)
    const wake = () => document.visibilityState === 'visible' && load()
    document.addEventListener('visibilitychange', wake)
    addEventListener('wander-orders-seen', load) // "Got it" on the new-order alert
    return () => (removeEventListener('wander-orders-seen', load), clearInterval(poll), clearInterval(clock), document.removeEventListener('visibilitychange', wake))
  }, [load])

  // Optimistic: the card moves at once and goes back if the save fails.
  const setStatus = async (o, status) => {
    const patch = { order_status: status, completed_at: status === 'completed' ? new Date().toISOString() : null }
    setOrders((os) => os.map((x) => (x.id === o.id ? { ...x, ...patch } : x)))
    saving.current++
    const { error } = await supabase.rpc('set_order_status', { p_sale_id: o.id, p_status: status })
    saving.current--
    if (error) {
      notify(error.message, { tone: 'bad' })
      return load()
    }
    if (status === 'completed') notify(`${receiptNo(o.sale_no)} done`, { undo: () => setStatus(o, 'preparing') })
  }

  // Website orders: confirm a GCash / bank payment, mark a delivery as out with the rider.
  // Same optimistic pattern; the guest's tracking page on the website follows these.
  const webAction = async (o, patch, rpc, args, done) => {
    setOrders((os) => os.map((x) => (x.id === o.id ? { ...x, ...patch } : x)))
    saving.current++
    const { error } = await supabase.rpc(rpc, args)
    saving.current--
    if (error) {
      notify(error.message, { tone: 'bad' })
      return load()
    }
    if (done) notify(done)
    load() // picks up the updated note
  }
  const verifyPayment = (o) => webAction(o, { web_payment: 'paid' }, 'verify_web_payment', { p_sale_id: o.id }, `${receiptNo(o.sale_no)} payment confirmed`)
  const setDispatched = (o, out) =>
    webAction(o, { dispatched_at: out ? new Date().toISOString() : null }, 'set_web_dispatched', { p_sale_id: o.id, p_out: out }, out ? `${receiptNo(o.sale_no)} out for delivery` : null)

  const opened = openId && [...(orders ?? []), ...upcoming].find((o) => o.id === openId)
  const list = (orders ?? []).filter((o) => type === 'all' || o.order_type === type)
  const preparing = list.filter((o) => o.order_status === 'preparing').sort((a, b) => a.sold_at.localeCompare(b.sold_at))
  const done = list.filter((o) => o.order_status === 'completed').sort((a, b) => (b.completed_at ?? '').localeCompare(a.completed_at ?? ''))
  const openCount = (t) => (orders ?? []).filter((o) => o.order_status === 'preparing' && (t === 'all' || o.order_type === t)).length

  return (
    <main className="mx-auto max-w-[96rem] px-4 py-6 sm:px-6 lg:px-10 lg:py-8">
      <PageHeader title="Orders" sub="Oldest first. Tap Done when an order is served, picked up or out for delivery.">
        <Link to="/register" className={BTN.primary}>New order</Link>
      </PageHeader>
      <LatestUpdate />
      <div className="mt-6">
        <Chips id="ord-type" label="Order type" value={type} onChange={setType} options={[['all', 'All', openCount('all')], ...ORDER_TYPES.map(([v, l]) => [v, l, openCount(v)])]} />
      </div>
      {error && <div className="mt-4"><Problem onRetry={load}>Couldn't load orders. {error}</Problem></div>}

      <div className="mt-6 grid gap-6 lg:grid-cols-[minmax(0,1.6fr)_minmax(0,1fr)]">
        <section aria-labelledby="col-prep">
          <h2 id="col-prep" className="mb-3 flex items-baseline gap-2 font-display text-2xl font-semibold tracking-[-0.01em]">
            Preparing <span className="tabular font-sans text-base font-bold text-bean">{orders ? preparing.length : ''}</span>
          </h2>
          {!orders && !error && <div className="grid gap-3 sm:grid-cols-2">{[0, 1, 2, 3].map((k) => <div key={k} className="skeleton h-44 rounded-xl" style={{ animationDelay: `${k * 70}ms` }} />)}</div>}
          {orders && preparing.length === 0 && (
            <div className={`${CARD} grid min-h-44 place-items-center p-8 text-center text-bean`}>
              <p><b className="block text-lg text-espresso">All caught up</b>New orders from the register show up here.</p>
            </div>
          )}
          <motion.ul layout className="grid gap-3 sm:grid-cols-2">
            <AnimatePresence mode="popLayout" initial={false}>
              {preparing.map((o) => (
                <OrderCard key={o.id} o={o} canVerify={isManager} onDone={() => setStatus(o, 'completed')} onOpen={() => setOpenId(o.id)} onDispatch={(out) => setDispatched(o, out)} />
              ))}
            </AnimatePresence>
          </motion.ul>
        </section>

        <section aria-labelledby="col-done">
          <h2 id="col-done" className="mb-3 flex items-baseline gap-2 font-display text-2xl font-semibold tracking-[-0.01em]">
            Completed today <span className="tabular font-sans text-base font-bold text-bean">{orders ? done.length : ''}</span>
          </h2>
          {orders && done.length === 0 && <p className={`${CARD} px-5 py-10 text-center text-bean`}>Nothing completed yet today.</p>}
          <motion.ul layout className="grid gap-2">
            <AnimatePresence mode="popLayout" initial={false}>
              {done.map((o) => <DoneCard key={o.id} o={o} onOpen={() => setOpenId(o.id)} onUndo={() => setStatus(o, 'preparing')} />)}
            </AnimatePresence>
          </motion.ul>
        </section>
      </div>
      {upcoming.length > 0 && <Upcoming list={upcoming} onOpen={setOpenId} />}
      <AnimatePresence>
        {opened && (
          <OrderSheet
            key={opened.id}
            o={opened}
            canVerify={isManager}
            onClose={() => setOpenId(null)}
            onConfirm={() => (verifyPayment(opened), setOpenId(null))}
          />
        )}
      </AnimatePresence>
    </main>
  )
}

// Shared layoutId: a card slides from Preparing into Completed instead of vanishing and reappearing.
const move = { layout: true, transition: { type: 'spring', duration: 0.38, bounce: 0 } }

function TypeTag({ type }) {
  const Icon = TYPE_ICON[type] ?? TYPE_ICON.dine_in
  return (
    <span className="inline-flex items-center gap-1.5 rounded-full bg-teal/12 px-2.5 py-1 text-xs font-bold text-teal-deep">
      <Icon className="size-3.5" aria-hidden="true" /> {ORDER_TYPE[type] ?? 'Dine-in'}
    </span>
  )
}

const METHOD = { gcash: 'GCash', bank_transfer: 'Bank transfer' }

// Tapping anywhere on a card opens it, except on its own buttons and links. Keyboards use the order number.
const openCard = (onOpen) => (e) => !e.target.closest('button, a') && onOpen()
const OPENABLE = 'cursor-pointer transition-shadow hover:shadow-md'

// Website orders: how it's paid, and (delivery) whether the rider has left
function WebStatus({ o, canVerify, onCheck, onDispatch }) {
  if (!o.web_payment) return null
  const delivery = o.web_mode === 'delivery'
  return (
    <div className="mt-3 space-y-2">
      {o.web_payment === 'to_verify' ? (
        <div className="flex flex-wrap items-center gap-2 rounded-lg bg-honey/10 px-3 py-2">
          <span className="inline-flex flex-1 items-center gap-1.5 text-sm font-bold text-honey">
            <Wallet className="size-4" aria-hidden="true" /> {METHOD[o.web_method] ?? 'Payment'} to verify
          </span>
          {canVerify ? (
            <button type="button" onClick={onCheck} className={`${BTN.quiet} h-9 text-sm`}>
              <ReceiptText className="size-4 text-teal-deep" aria-hidden="true" /> Check receipt
            </button>
          ) : (
            <span className="inline-flex items-center gap-1 text-xs font-semibold text-honey/90">
              <Hourglass className="size-3.5" aria-hidden="true" /> Owner confirms
            </span>
          )}
        </div>
      ) : (
        <p className={`inline-flex items-center gap-1.5 rounded-full px-2.5 py-1 text-xs font-bold ${o.web_payment === 'paid' ? 'bg-leaf/12 text-leaf' : 'bg-parchment/70 text-bean'}`}>
          <Wallet className="size-3.5" aria-hidden="true" />
          {o.web_payment === 'paid' ? `Paid · ${METHOD[o.web_method] ?? 'online'}` : 'Older order, collect payment'}
        </p>
      )}
      {delivery && (
        o.dispatched_at ? (
          <div className="flex items-center gap-2 rounded-lg bg-teal/10 px-3 py-2 text-sm font-bold text-teal-deep">
            <Bike className="size-4" aria-hidden="true" /> <span className="flex-1">Out for delivery since {time(o.dispatched_at)}</span>
            <button type="button" onClick={() => onDispatch(false)} className="text-xs font-semibold text-bean underline underline-offset-2 hover:text-espresso">Undo</button>
          </div>
        ) : (
          <button type="button" onClick={() => onDispatch(true)} className={`${BTN.quiet} h-10 w-full text-sm`}>
            <Bike className="size-4" aria-hidden="true" /> Out for delivery
          </button>
        )
      )}
    </div>
  )
}

// Website orders: "New" until someone taps Got it on the alert, then who that was.
function Seen({ o }) {
  if (!o.web_ref) return null
  if (o.web_seen === false) return <p className="mt-2 w-fit rounded-full bg-tomato px-2.5 py-1 text-xs font-extrabold text-paper">New</p>
  return o.web_seen_by ? <p className="mt-1 text-xs text-bean">Seen by {o.web_seen_by}</p> : null
}

function OrderCard({ o, canVerify, onDone, onOpen, onDispatch }) {
  const m = mins(o.sold_at)
  const [tone, label] = wait(m)
  const isNew = o.web_seen === false && Boolean(o.web_ref) // a website order nobody has acknowledged
  const fresh = m < 1
  return (
    <motion.li
      layoutId={o.id}
      {...move}
      initial={{ opacity: 0, transform: 'scale(0.96)' }}
      animate={{ opacity: 1, transform: 'scale(1)' }}
      exit={{ opacity: 0, transition: { duration: 0.12 } }}
      onClick={openCard(onOpen)}
      className={`${CARD} ${OPENABLE} flex flex-col p-4 ${isNew ? 'ring-4 ring-tomato' : fresh ? 'ring-2 ring-tiffany' : ''}`}
    >
      <div className="flex items-start justify-between gap-3">
        <div>
          <button type="button" onClick={onOpen} aria-label={`Open order ${receiptNo(o.sale_no)}`} className="tabular font-display text-3xl leading-none font-semibold tracking-[-0.02em] hover:underline">{receiptNo(o.sale_no)}</button>
          <p className="mt-1.5 text-xs text-bean">{time(o.sold_at)} · {o.staff_name}</p>
          <Seen o={o} />
          {o.total != null && (
            <p className="tabular mt-2 text-xl leading-none font-bold text-teal-deep" aria-label={`Total ${money(o.total)}`}>{money(o.total)}</p>
          )}
        </div>
        <div className="flex flex-col items-end gap-1.5">
          <TypeTag type={o.order_type} />
          <span className={`tabular inline-flex items-center gap-1 rounded-full px-2.5 py-1 text-xs font-bold ${tone}`}>
            <Clock className="size-3.5" aria-hidden="true" /> {label}
          </span>
        </div>
      </div>
      {o.customer_name && (
        <p className="mt-3 flex items-start gap-1.5 text-sm font-bold">
          <UserRound className="mt-0.5 size-4 shrink-0 text-teal" aria-hidden="true" /> {o.customer_name}
        </p>
      )}
      <ul className="mt-3 flex-1 space-y-1 border-t border-dashed border-parchment pt-3">
        {o.items.map((i, k) => (
          <li key={k} className="flex gap-2 text-[0.95rem] leading-snug">
            <span className="tabular w-7 shrink-0 font-extrabold text-teal-deep">{i.qty}×</span>
            <span className="font-semibold">{i.name}</span>
          </li>
        ))}
      </ul>
      {o.web_ref ? (
        <div className="mt-3 border-t border-dashed border-parchment pt-3">
          <WebDetails o={{ mode: o.web_mode, ready_at: o.ready_at, phone: o.web_phone, notes: o.web_notes, address: o.web_address, lat: o.web_lat, lng: o.web_lng, fee: o.web_fee }} />
          {/* warnings the POS added (price mismatch, items not on the POS menu); the guest's note is shown above */}
          {o.note && o.note !== o.web_notes && <Note text={o.note.replace(o.web_notes ?? '\u0000', '').replace(/^ · | · $/g, '')} />}
        </div>
      ) : (
        o.note && <Note text={o.note} />
      )}
      <WebStatus o={o} canVerify={canVerify} onCheck={onOpen} onDispatch={onDispatch} />
      <button type="button" onClick={onDone} className={`${BTN.primary} mt-4 h-12 w-full text-base`}>
        <Check className="size-5" aria-hidden="true" /> Done
      </button>
    </motion.li>
  )
}

// The sale's note. Older website orders packed everything into it with " · ": one part per line.
function Note({ text }) {
  if (!text) return null
  const parts = text.split(' · ').map((x) => x.trim()).filter(Boolean)
  return (
    <div className="mt-3 flex items-start gap-1.5 rounded-lg bg-honey/10 px-3 py-2 text-sm font-semibold text-honey">
      <NotebookPen className="mt-0.5 size-4 shrink-0" aria-hidden="true" />
      {parts.length < 2 ? <p className="break-words">{text}</p> : (
        <ul className="min-w-0 space-y-0.5">
          {parts.map((p, i) => {
            const url = p.match(/https?:\/\/\S+/)?.[0]
            return <li key={i} className="break-words">{url ? <>{p.replace(url, '').replace(/:\s*$/, '')}: <a href={url} target="_blank" rel="noreferrer" className="underline underline-offset-2">open</a></> : p}</li>
          })}
        </ul>
      )}
    </div>
  )
}

// Website pre-orders for a later date: they join the board on their day; until then, here for planning.
function Upcoming({ list, onOpen }) {
  const [open, setOpen] = useState(true)
  return (
    <section aria-labelledby="col-later" className="mt-8">
      <button type="button" onClick={() => setOpen((v) => !v)} aria-expanded={open} className="mb-3 flex items-baseline gap-2 text-left">
        <h2 id="col-later" className="font-display text-2xl font-semibold tracking-[-0.01em]">Upcoming pre-orders</h2>
        <span className="tabular text-base font-bold text-bean">{list.length}</span>
        <ChevronDown className={`size-5 self-center text-bean transition-transform duration-200 ${open ? 'rotate-180' : ''}`} aria-hidden="true" />
      </button>
      {open && (
        <ul className="grid gap-3 sm:grid-cols-2 xl:grid-cols-3">
          {list.map((o) => (
            <li key={o.id} onClick={openCard(() => onOpen(o.id))} className={`${CARD} ${OPENABLE} p-4 ${o.web_seen === false ? 'ring-4 ring-tomato' : ''}`}>
              <div className="flex items-start justify-between gap-3">
                <div>
                  <p className="inline-flex items-center gap-1.5 text-sm font-bold text-teal-deep">
                    <CalendarClock className="size-4" aria-hidden="true" /> {readyText(o.ready_at)}
                  </p>
                  <p className="mt-1 text-sm font-bold">{o.customer_name ?? 'Website order'} <button type="button" onClick={() => onOpen(o.id)} aria-label={`Open order ${receiptNo(o.sale_no)}`} className="font-normal text-bean hover:underline">· {receiptNo(o.sale_no)}</button></p>
                  <Seen o={o} />
                </div>
                <div className="flex flex-col items-end gap-1.5">
                  <TypeTag type={o.order_type} />
                  <span className="tabular text-lg font-bold text-teal-deep">{money(o.total)}</span>
                </div>
              </div>
              <ul className="mt-3 space-y-0.5 border-t border-dashed border-parchment pt-2 text-sm">
                {o.items.map((i, k) => (
                  <li key={k}><span className="tabular font-extrabold text-teal-deep">{i.qty}×</span> {i.name}</li>
                ))}
              </ul>
              <div className="mt-3">
                <WebDetails showWhen={false} o={{ mode: o.web_mode, phone: o.web_phone, notes: o.web_notes, address: o.web_address, lat: o.web_lat, lng: o.web_lng }} />
              </div>
              <p className={`mt-3 inline-flex items-center gap-1.5 rounded-full px-2.5 py-1 text-xs font-bold ${o.web_payment === 'paid' ? 'bg-leaf/12 text-leaf' : 'bg-honey/10 text-honey'}`}>
                <Wallet className="size-3.5" aria-hidden="true" /> {o.web_payment === 'paid' ? `Paid · ${METHOD[o.web_method] ?? 'online'}` : `${METHOD[o.web_method] ?? 'Payment'} to verify`}
              </p>
            </li>
          ))}
        </ul>
      )}
    </section>
  )
}

function DoneCard({ o, onOpen, onUndo }) {
  return (
    <motion.li
      layoutId={o.id}
      {...move}
      initial={{ opacity: 0 }}
      animate={{ opacity: 1 }}
      exit={{ opacity: 0, transition: { duration: 0.12 } }}
      onClick={openCard(onOpen)}
      className={`${CARD} ${OPENABLE} flex items-center gap-3 px-4 py-3`}
    >
      <span className="grid size-8 shrink-0 place-items-center rounded-full bg-leaf/12 text-leaf"><Check className="size-4" aria-hidden="true" /></span>
      <div className="min-w-0 flex-1">
        <p className="truncate text-sm font-bold">
          <button type="button" onClick={onOpen} aria-label={`Open order ${receiptNo(o.sale_no)}`} className="tabular hover:underline">{receiptNo(o.sale_no)}</button> · {ORDER_TYPE[o.order_type] ?? 'Dine-in'}{o.customer_name ? ` · ${o.customer_name}` : ''}
        </p>
        <p className="tabular truncate text-xs text-bean">
          {o.completed_at ? `Done ${time(o.completed_at)} · ${mins(o.sold_at, o.completed_at)} min` : 'Done'} · {o.items.map((i) => `${i.qty}× ${i.name}`).join(', ')}
        </p>
      </div>
      <button type="button" onClick={onUndo} title="Back to preparing" aria-label={`Move ${receiptNo(o.sale_no)} back to preparing`} className="press grid size-9 shrink-0 place-items-center rounded-lg text-bean ring-1 ring-parchment hover:text-espresso">
        <RotateCcw className="size-4" aria-hidden="true" />
      </button>
    </motion.li>
  )
}

// Everything about one order: items, total, the guest's details and (website orders) the payment. Managers and
// admins also see the guest's receipt screenshot, before and after confirming it.
function OrderSheet({ o, canVerify, onClose, onConfirm }) {
  const [loaded, setLoaded] = useState(false) // the receipt has actually shown (or can be opened)
  const method = METHOD[o.web_method] ?? 'Payment'
  const web = Boolean(o.web_ref)
  const toVerify = web && o.web_payment === 'to_verify'
  const extraNote = web ? (o.note && o.note !== o.web_notes ? o.note.replace(o.web_notes ?? '\u0000', '').replace(/^ · | · $/g, '') : null) : o.note
  return (
    <Sheet
      title={`Order ${receiptNo(o.sale_no)}`}
      subtitle={[ORDER_TYPE[o.order_type] ?? 'Dine-in', o.customer_name, web ? 'Website' : o.staff_name].filter(Boolean).join(' · ')}
      onClose={onClose}
      wide
      footer={
        toVerify && canVerify && (
          <div className="flex flex-col gap-2 sm:flex-row-reverse">
            <button type="button" onClick={onConfirm} disabled={!loaded} className={`${BTN.primary} h-12 flex-1 text-base`}>
              <BadgeCheck className="size-5" aria-hidden="true" /> Payment received, confirm
            </button>
            <button type="button" onClick={onClose} className={`${BTN.quiet} h-12`}>Not yet</button>
          </div>
        )
      }
    >
      <div className="flex flex-col gap-4">
      <section className={`${CARD} p-5`} aria-label="Items">
        <ul className="space-y-1.5">
          {o.items.map((i, k) => (
            <li key={k} className="flex gap-2"><span className="tabular w-8 shrink-0 font-extrabold text-teal-deep">{i.qty}×</span><span className="font-semibold">{i.name}</span></li>
          ))}
        </ul>
        {o.total != null && (
          <p className="mt-4 flex items-end justify-between border-t border-dashed border-parchment pt-3 font-bold">Total <span className="tabular font-display text-3xl leading-none font-semibold text-teal-deep">{money(o.total)}</span></p>
        )}
        <p className="tabular mt-3 text-sm text-bean">
          Ordered {fmtDateTime(o.web_placed_at ?? o.sold_at)}{o.completed_at && ` · Done ${time(o.completed_at)}`}
        </p>
        <Seen o={o} />
        <Note text={extraNote} />
      </section>

      {web && (
        <section className={`${CARD} p-5`} aria-label="Guest details">
          <WebDetails o={{ mode: o.web_mode, ready_at: o.ready_at, phone: o.web_phone, notes: o.web_notes, address: o.web_address, lat: o.web_lat, lng: o.web_lng, fee: o.web_fee }} />
          <p className="mt-3 text-xs text-bean">Website reference <span className="font-mono font-semibold text-espresso">{o.web_ref}</span></p>
        </section>
      )}

      {web && (
        // first while it needs checking, so nobody confirms without seeing the receipt
        <section className={`${CARD} p-5 ${toVerify && canVerify ? 'order-first' : ''}`} aria-labelledby="pay-h">
          <div className="flex items-center justify-between gap-3">
            <h3 id="pay-h" className="font-bold">{method}</h3>
            <span className={`rounded-full px-2.5 py-1 text-xs font-bold ${o.web_payment === 'paid' ? 'bg-leaf/12 text-leaf' : 'bg-honey/10 text-honey'}`}>
              {o.web_payment === 'paid' ? 'Paid' : o.web_payment === 'cash' ? 'Collect payment' : 'To verify'}
            </span>
          </div>
          {canVerify ? (
            <>
              {o.web_total != null && <p className="mt-3 text-sm text-bean">Amount the guest should have sent <b className="tabular block font-display text-4xl font-semibold text-teal-deep">{cents(o.web_total)}</b></p>}
              {toVerify && (
                <p className="mt-3 text-sm text-bean">
                  Match the <b className="text-espresso">amount</b>, the <b className="text-espresso">date and time</b>, and the <b className="text-espresso">reference number</b> against your {method === 'GCash' ? 'GCash app' : 'bank app'} before confirming. The guest's tracking page updates as soon as you confirm.
                </p>
              )}
              {o.web_payment !== 'cash' && <Receipt path={o.web_proof} webRef={o.web_ref} onLoaded={() => setLoaded(true)} />}
            </>
          ) : (
            <p className="mt-2 text-sm text-bean">Only the owner and managers can see payment receipts.</p>
          )}
        </section>
      )}
      </div>
    </Sheet>
  )
}

// The guest's receipt screenshot, through a private 5-minute link.
function Receipt({ path, webRef, onLoaded }) {
  const [url, setUrl] = useState(null)
  const [problem, setProblem] = useState(null)
  const [noPreview, setNoPreview] = useState(false)
  useEffect(() => {
    if (!path) return setProblem('This order has no receipt attached.')
    let alive = true
    supabase.storage.from('payment-proofs').createSignedUrl(path, 300).then(({ data, error }) => {
      if (!alive) return
      if (error || !data?.signedUrl) setProblem(`Couldn't open the receipt. ${error?.message ?? ''}`)
      else setUrl(data.signedUrl)
    })
    return () => { alive = false }
  }, [path])
  if (problem) return <p className="mt-4 rounded-xl bg-tomato/8 p-4 text-center text-sm font-semibold text-tomato">{problem}</p>
  if (!url) return <div className="skeleton mt-4 h-96 rounded-xl" aria-label="Loading the receipt" />
  return (
    <>
      <a href={url} target="_blank" rel="noreferrer" onClick={onLoaded} className="mt-4 block overflow-hidden rounded-xl bg-roast/5 ring-1 ring-parchment">
        {/* iPhone HEIC photos don't preview in most browsers: they can still be opened and checked */}
        {noPreview
          ? <span className="block p-6 text-center text-sm font-semibold text-bean">This receipt can't be previewed here. Tap to open it.</span>
          : <img src={url} alt={`Receipt for ${webRef}`} onLoad={onLoaded} onError={() => setNoPreview(true)} className="mx-auto max-h-[70vh] w-auto" />}
      </a>
      <a href={url} target="_blank" rel="noreferrer" onClick={onLoaded} className="mt-2 inline-flex items-center gap-1.5 text-sm font-semibold text-teal-deep underline underline-offset-2">
        <ExternalLink className="size-4" aria-hidden="true" /> Open full size
      </a>
    </>
  )
}
