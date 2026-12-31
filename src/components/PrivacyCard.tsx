import { useState, useEffect, useCallback } from 'react'
import { ShieldCheck, Download, TriangleAlert } from 'lucide-react'
import { supabase } from '../lib/supabase'
import { requestWalletReturn, cancelWalletReturn } from '../lib/walletRepo'
import { requestAccountClosure, cancelAccountClosure } from '../lib/ownFieldsRepo'
import type { ConsumerProfile } from '../types'
import {
  SHARING, REQUEST_KINDS, REQUEST_IMPACT, dueDate, toIsoDate, ERASURE_KIND, ERASURE_IMPACT, requestLabel,
  CLOSURE_REASONS, CLOSURE_CONFIRM_WORD, CLOSURE_NOTICE_DAYS,
  closureEffective, closureImpact, canScheduleClosure,
  type RequestKind,
} from '../lib/privacy'
import { formatDateOnly } from '../lib/subscriptions'
import { useMarket } from '../lib/MarketContext'
import { StatusBadge } from './ui/StatusBadge'
import { Btn } from './ui/Btn'
import { TextInput } from './operator/shared'

interface DataRequest { id: string; kind: string; raised: string; due: string; status: string }

/* Privacy, in the shape the prototype uses: a statement of what is shared, the data
   requests already raised, and account closure on notice. */

export function PrivacyCard({ profile, showToast }: {
  profile: ConsumerProfile
  showToast: (m: string) => void
}) {
  const { fmtIn } = useMarket()
  const [requests, setRequests] = useState<DataRequest[]>([])
  const [asking, setAsking] = useState(false)
  const [askingErase, setAskingErase] = useState(false)
  const [kind, setKind] = useState<RequestKind>(REQUEST_KINDS[0])
  const [closing, setClosing] = useState(false)
  const [typed, setTyped] = useState('')
  const [reason, setReason] = useState<string>(CLOSURE_REASONS[0])
  const [impact, setImpact] = useState<string[]>([])
  const [closure, setClosure] = useState<string | null>(profile.closure_effective ?? null)

  const load = useCallback(async () => {
    const { data } = await supabase
      .from('consumer_data_requests').select('*').order('raised', { ascending: false })
    if (data) setRequests(data as DataRequest[])
  }, [])

  useEffect(() => { load() }, [load])

  const audit = async (action: string, label: string, detail: string, severity = 'notice') => {
    const now = new Date()
    await supabase.from('consumer_audit_log').insert({
      id: 'AUD-CU-' + Date.now(),
      when_date: now.toLocaleDateString('en-GB', { day: '2-digit', month: 'short', year: 'numeric' }) + ' ' +
                 now.toLocaleTimeString('en-GB', { hour: '2-digit', minute: '2-digit' }),
      action, label, category: 'Privacy', severity, detail,
    })
  }

  const raiseRequest = async () => {
    const raised = new Date()
    const ref = `DSR-${Date.now().toString().slice(-6)}`
    const { error } = await supabase.from('consumer_data_requests').insert({
      id: ref, kind, raised: toIsoDate(raised), due: toIsoDate(dueDate(raised)), status: 'open',
    })
    if (error) { showToast('We could not raise that just now'); return }
    await audit('data.requested', 'Data export requested', kind)
    setAsking(false)
    await load()
    showToast(`Request raised — ${ref}, due ${formatDateOnly(toIsoDate(dueDate(raised)))}`)
  }

  /* Spec 38 part 8: an erasure is asked for here and carried out by the
     marketplace once approved. The database takes an open request only. */
  const raiseErasure = async () => {
    const raised = new Date()
    const ref = `DSR-${Date.now().toString().slice(-6)}`
    const { error } = await supabase.from('consumer_data_requests').insert({
      id: ref, kind: ERASURE_KIND, raised: toIsoDate(raised), due: toIsoDate(dueDate(raised)), status: 'open',
    })
    if (error) { showToast('We could not raise that just now'); return }
    await audit('data.erasure_requested', 'Erasure requested', ref, 'warning')
    setAskingErase(false)
    await load()
    showToast(`Erasure asked for — ${ref}, answered by ${formatDateOnly(toIsoDate(dueDate(raised)))}`)
  }
  const erasureInHand = requests.find(r => r.kind === ERASURE_KIND && (r.status === 'open' || r.status === 'approved'))

  /* The impact is worked out from live data when the dialog opens, not written into
     the markup — somebody about to close an account is owed the specifics. */
  const openClosure = async () => {
    const [subs, orders, household, wallet, cards] = await Promise.all([
      supabase.from('subscriptions').select('price, status'),
      supabase.from('orders').select('status'),
      supabase.from('consumer_household').select('id'),
      /* The two pots, read rather than assumed. Only one of them comes back,
         and telling somebody otherwise is a complaint already earned. */
      supabase.from('wallets').select('cash, promo, balance').maybeSingle(),
      supabase.from('consumer_payment_methods').select('detail, is_primary')
        .order('is_primary', { ascending: false }).limit(1),
    ])
    const active = (subs.data ?? []).filter(s => s.status === 'active') as { price: number }[]
    const inFlight = (orders.data ?? []).filter(o => !['refunded', 'cancelled', 'delivered'].includes(o.status)).length
    const effective = toIsoDate(closureEffective(new Date()))
    setImpact(closureImpact({
      activeSubscriptions: active,
      ordersInFlight: inFlight,
      walletBalance: Number(wallet.data?.balance ?? profile.wallet),
      walletCash: wallet.data ? Number(wallet.data.cash) : undefined,
      walletPromo: wallet.data ? Number(wallet.data.promo) : undefined,
      refundInstrument: (cards.data ?? [])[0]?.detail ?? null,
      householdMembers: (household.data ?? []).length,
    }, formatDateOnly(effective)))
    setTyped('')
    setClosing(true)
  }

  /* The notice is worked out by the database (request_account_closure, spec
     38 part 4): the closure dates are not the shopper's to write. The date it
     answers is the one the wallet return is registered for. */
  const scheduleClosure = async () => {
    const asked = await requestAccountClosure(reason)
    if (!asked.ok) { showToast(asked.reason); return }
    const effective = asked.value.effective
    /* The wallet is frozen and the return is registered now, but no money moves
       until the closure actually completes — they can still change their mind. */
    const { data: w } = await supabase.from('wallets').select('id, currency').maybeSingle()
    const { data: card } = await supabase.from('consumer_payment_methods')
      .select('detail').order('is_primary', { ascending: false }).limit(1)
    let walletNote = ''
    /* A closure already scheduled already registered its wallet return
       (review M12): asking again does not register it twice. */
    if (w && !asked.value.already) {
      const res = await requestWalletReturn({
        walletId: w.id,
        instrument: (card ?? [])[0]?.detail ?? null,
        /* ISO: the database reads it as a date. */
        effective,
      })
      if (!res.ok) { showToast(res.reason); return }
      if (res.cashReturned && res.cashReturned > 0) {
        /* The wallet's own currency, not the market the storefront is set to —
           money already in a wallet comes back in the money it went in as. */
        walletNote = ` · ${fmtIn(res.cashReturned, w.currency)} will be returned to you`
      }
    }

    await audit('account.closure_scheduled', 'Account closure scheduled', `Effective ${effective} · ${reason}`, 'warning')
    setClosure(effective)
    setClosing(false)
    showToast(`Closure scheduled for ${formatDateOnly(effective)} — you can stop it any time before then${walletNote}`)
  }

  const cancelClosure = async () => {
    const kept = await cancelAccountClosure()
    if (!kept.ok) { showToast(kept.reason); return }
    const { data: w } = await supabase.from('wallets').select('id, currency').maybeSingle()
    if (w) await cancelWalletReturn(w.id)
    await audit('account.closure_cancelled', 'Account closure withdrawn', 'Account stays open')
    setClosure(null)
    showToast('Closure cancelled — your account and wallet stay open')
  }

  return (
    <div className="av-panel">
      <div className="av-head">
        <span className="av-head__icon"><ShieldCheck size={18} aria-hidden="true" /></span>
        <h2 className="av-head__title">Privacy</h2>
      </div>
      <p className="av-lede">
        What sellers see, and what you can ask us for
      </p>
      {/* Spec 35: the one thing a reseller sees. */}
      <p className="av-hint">If a reseller referred you to the marketplace, it sees that you bought, but not who you are.</p>

      {/* Stated, not switched. A toggle that cannot really stop the sharing — a seller
          shipping a parcel must have the address — would be worse than the sentence. */}
      <div className="av-list av-list--spaced av-list--tight">
        {SHARING.map(s => (
          <div key={s.what} className="av-item__row">
            <div className="av-item__main">
              <div className="av-item__title av-item__title--plain">{s.what}</div>
              <div className="av-item__sub av-item__sub--tertiary">{s.detail}</div>
            </div>
            <StatusBadge tone={s.shared ? 'info' : 'success'}>
              {s.shared ? 'Shared' : 'Never'}
            </StatusBadge>
          </div>
        ))}
      </div>

      <div className="av-section av-section--spaced">
        <h3 className="av-section__title">A copy of your data</h3>
        {requests.length > 0 ? (
          <div className="av-list av-list--tight av-list--spaced">
            {requests.map(r => (
              <div key={r.id} className="av-item__row av-item__row--center">
                <div>
                  <div className="av-item__title">{requestLabel(r.kind)}</div>
                  <div className="av-item__sub av-item__sub--tertiary">
                    Raised {formatDateOnly(r.raised)} · {r.id}
                  </div>
                </div>
                {r.status === 'open' || r.status === 'approved'
                  ? <StatusBadge tone="warning">Due {formatDateOnly(r.due)}</StatusBadge>
                  : <StatusBadge tone={r.status === 'refused' ? 'danger' : 'success'}>{r.status === 'refused' ? 'Refused' : 'Done'}</StatusBadge>}
              </div>
            ))}
          </div>
        ) : (
          <p className="av-hint av-hint--spaced">
            You can ask for a copy of everything held about you. We have {CLOSURE_NOTICE_DAYS} days to answer,
            and it arrives as a download link to your registered email.
          </p>
        )}

        {asking ? (
          <div className="av-form">
            <select value={kind} onChange={e => setKind(e.target.value as RequestKind)} className="c-input" aria-label="Kind of request">
              {REQUEST_KINDS.map(k => <option key={k} value={k}>{k}</option>)}
            </select>
            <ul className="av-bullets">
              {REQUEST_IMPACT.map(i => <li key={i}>{i}</li>)}
            </ul>
            <div className="av-form__actions">
              <Btn size="sm" onClick={raiseRequest}>Request my data</Btn>
              <Btn variant="secondary" size="sm" onClick={() => setAsking(false)}>Cancel</Btn>
            </div>
          </div>
        ) : (
          <Btn variant="secondary" size="sm" onClick={() => setAsking(true)}>
            <Download size={14} aria-hidden="true" /> Request my data
          </Btn>
        )}
      </div>

      <div className="av-section av-section--spaced">
        <h3 className="av-section__title">Erasing your personal data</h3>
        {erasureInHand ? (
          <p className="av-hint">
            You asked on {formatDateOnly(erasureInHand.raised)} ({erasureInHand.id}). We answer by {formatDateOnly(erasureInHand.due)}.
          </p>
        ) : askingErase ? (
          <div className="av-form">
            <ul className="av-bullets">
              {ERASURE_IMPACT.map(i => <li key={i}>{i}</li>)}
            </ul>
            <div className="av-form__actions">
              <Btn variant="danger" size="sm" onClick={raiseErasure}>Ask us to erase my data</Btn>
              <Btn variant="secondary" size="sm" onClick={() => setAskingErase(false)}>Cancel</Btn>
            </div>
          </div>
        ) : (
          <Btn variant="secondary" size="sm" className="av-danger-btn" onClick={() => setAskingErase(true)}>
            Ask us to erase my personal data
          </Btn>
        )}
      </div>

      <div className="av-section">
        <h3 className="av-section__title">Closing your account</h3>

        {closure ? (
          <div className="av-callout">
            <div className="av-callout__title">
              <TriangleAlert size={15} aria-hidden="true" /> Closure scheduled for {formatDateOnly(closure)}
            </div>
            <p>
              Everything keeps working until then. You can stop this at any point.
            </p>
            <Btn variant="secondary" size="sm" className="av-self-start" onClick={cancelClosure}>
              Keep my account
            </Btn>
          </div>
        ) : closing ? (
          <div className="av-form">
            <select value={reason} onChange={e => setReason(e.target.value)} className="c-input" aria-label="Reason for closing">
              {CLOSURE_REASONS.map(r => <option key={r} value={r}>{r}</option>)}
            </select>
            <ul className="av-bullets">
              {impact.map(i => <li key={i}>{i}</li>)}
            </ul>
            <TextInput
              value={typed}
              onChange={e => setTyped(e.target.value)}
              placeholder={`Type ${CLOSURE_CONFIRM_WORD} to confirm`}
              aria-label={`Type ${CLOSURE_CONFIRM_WORD} to confirm`}
            />
            <div className="av-form__actions">
              <Btn variant="danger" size="sm" onClick={scheduleClosure} disabled={!canScheduleClosure(typed)}>
                Schedule closure
              </Btn>
              <Btn variant="secondary" size="sm" onClick={() => setClosing(false)}>Cancel</Btn>
            </div>
          </div>
        ) : (
          <Btn variant="secondary" size="sm" className="av-danger-btn" onClick={openClosure}>
            Close my account
          </Btn>
        )}
      </div>
    </div>
  )
}
