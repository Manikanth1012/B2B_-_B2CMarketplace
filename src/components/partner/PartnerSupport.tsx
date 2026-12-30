import { useState, useEffect, useCallback, useRef } from 'react'
import { Plus, MessageSquare, Clock, CircleCheck as CheckCircle, Paperclip, Trash2 } from 'lucide-react'
import {
  SectionCard, StatusPill, Btn, Modal, FormField, TextInput, TextArea, Select,
  EmptyState, toast, fmtMoney, fmtDate, PageHeader,
} from '../operator/shared'
import { KpiCard, KpiRow } from '../ui/KpiCard'
import { Tabs } from '../ui/Tabs'
import { StatusBadge } from '../ui/StatusBadge'
import { loadEvidence, attachEvidence, openLink, withdrawEvidence } from '../../lib/attachmentRepo'
import { ACCEPT_ATTRIBUTE, acceptedLabel, sizeOf, scanNote, canOpen, validateFile } from '../../lib/attachments'
import type { Attachment } from '../../lib/attachments'
import { Callout } from '../OnboardingJourney'
import {
  loadPartnerSupport, contactMarketplace, disputeSummary, TOPICS, OUTCOME_LABEL,
} from '../../lib/disputeRepo'
import type { SupportSnapshot, Dispute, PartnerMessage } from '../../lib/disputeRepo'
import { safeStorageUrl } from '../../lib/url'

/* Disputes hold the seller's money until they close, so who owns the next move
   and by when is the substance of the screen. The thread with the desk sits
   alongside rather than inside: a question is not a claim, and merging them
   would make every question look like one.

   Both used to be fiction — one hard-coded dispute shown to every seller, and
   a "Contact the marketplace" button wired to nothing. */

const STATUS_LABEL: Record<Dispute['status'], string> = {
  open: 'Open',
  awaiting_seller: 'Waiting on you',
  awaiting_marketplace: 'With the marketplace',
  resolved: 'Resolved',
  rejected: 'Closed',
}

export function PartnerSupport({ partnerId }: { partnerId: string }) {
  const [snap, setSnap] = useState<SupportSnapshot | null>(null)
  const [contacting, setContacting] = useState<{ ref?: string; subject?: string } | null>(null)
  const [tab, setTab] = useState<'disputes' | 'messages'>('disputes')

  const reload = useCallback(async () => setSnap(await loadPartnerSupport(partnerId)), [partnerId])
  useEffect(() => { void reload() }, [reload])

  if (!snap) return <div style={{ textAlign: 'center', padding: '40px' }}><div className="spinner" style={{ margin: '0 auto' }} /></div>

  const stats = disputeSummary(snap.disputes)
  const live = snap.disputes.filter(d => !['resolved', 'rejected'].includes(d.status))
  const closed = snap.disputes.filter(d => ['resolved', 'rejected'].includes(d.status))
  const openThreads = snap.messages.filter(m => m.status === 'open')

  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: '20px' }}>
      <PageHeader title="Disputes and support"
        description={`${stats.open} open · $${fmtMoney(stats.held)} held from settlement until they close`}
        actions={<Btn variant="primary" onClick={() => setContacting({})}>
          <Plus size={14} aria-hidden="true" /> Contact the marketplace
        </Btn>} />

      {snap.loadError && <Callout tone="danger" title="Some of this page did not load">{snap.loadError}</Callout>}

      <KpiRow label="Disputes summary">
        <KpiCard variant="ops" label="Open disputes" value={String(stats.open)}
                 status={live.filter(d => d.owner === 'seller').length > 0
                   ? `${live.filter(d => d.owner === 'seller').length} waiting on you`
                   : 'None waiting on you'}
                 tone={live.some(d => d.owner === 'seller') ? 'warning' : undefined} />
        <KpiCard variant="money" label="Held from settlement" value={`$${fmtMoney(stats.held)}`}
                 context="Released as each one closes" tone={stats.held > 0 ? 'danger' : undefined} />
        <KpiCard variant="ops" label="Decided your way"
                 value={stats.wonPct === null ? '—' : `${stats.wonPct}%`}
                 status={`of ${stats.totalClosed} closed`} tone="success" />
        <KpiCard variant="ops" label="Open questions" value={String(openThreads.length)}
                 status={openThreads.length === 0 ? 'Nothing awaiting a reply' : 'Awaiting the desk'} />
      </KpiRow>

      <Tabs ariaLabel="Disputes and messages" panelIdPrefix="partner-support-panel-" value={tab}
            onChange={id => setTab(id as 'disputes' | 'messages')}
            tabs={[
              { id: 'disputes', label: 'Disputes', count: snap.disputes.length },
              { id: 'messages', label: 'Messages', count: snap.messages.length },
            ]} />

      {tab === 'disputes' && (
        <div role="tabpanel" id="partner-support-panel-disputes" aria-labelledby="partner-support-panel-disputes-tab"
             style={{ display: 'flex', flexDirection: 'column', gap: '20px' }}>
          {live.length === 0 ? (
            <Callout tone="success" title="Nothing open">
              No money is being held against you. Anything raised in future appears here with a date on it.
            </Callout>
          ) : live.map(d => (
            <DisputeCard key={d.id} d={d} onRespond={() => setContacting({
              ref: d.id, subject: `Re ${d.id} — ${d.reason}`,
            })} />
          ))}

          {closed.length > 0 && (
            <SectionCard title={`Previously (${closed.length})`}
                         subtitle="How each one ended, and whether it cost you">
              <div style={{ padding: '14px 20px', display: 'flex', flexDirection: 'column', gap: '9px' }}>
                {closed.map(d => (
                  <div key={d.id} style={{ border: '1px solid var(--border)', borderRadius: 'var(--radius-md)', padding: '11px 13px' }}>
                    <div style={{ display: 'flex', gap: '9px', alignItems: 'baseline', flexWrap: 'wrap' }}>
                      <CheckCircle size={13} aria-hidden="true" style={{ color: 'var(--success)', flexShrink: 0 }} />
                      <strong>{d.reason}</strong>
                      <span className="c-sub">
                        {d.id} · order {d.order_ref} · {d.buyer} · raised {fmtDate(d.raised)}
                      </span>
                      <span style={{ marginLeft: 'auto' }}>
                        <StatusBadge tone={['upheld_seller', 'withdrawn'].includes(d.outcome ?? '') ? 'success' : 'neutral'}>
                          {OUTCOME_LABEL[d.outcome ?? ''] ?? d.outcome}
                        </StatusBadge>
                      </span>
                      <span className="c-sub">
                        ${fmtMoney(Number(d.amount))} · closed {d.resolved_on ? fmtDate(d.resolved_on) : ''}
                      </span>
                    </div>
                    {d.resolution && (
                      <p className="c-sub" style={{ margin: '5px 0 0', lineHeight: 1.5 }}>
                        {d.resolution}
                      </p>
                    )}
                  </div>
                ))}
              </div>
            </SectionCard>
          )}
        </div>
      )}

      {tab === 'messages' && (
        <div role="tabpanel" id="partner-support-panel-messages" aria-labelledby="partner-support-panel-messages-tab">
        <SectionCard title="Your messages to the marketplace"
                     subtitle="Replies arrive here rather than by email, so the thread stays in one place">
          {snap.messages.length === 0 ? (
            <EmptyState message="Nothing raised yet" />
          ) : (
            <div style={{ padding: '14px 20px', display: 'flex', flexDirection: 'column', gap: '10px' }}>
              {snap.messages.map(m => <MessageCard key={m.id} m={m} />)}
            </div>
          )}
        </SectionCard>
        </div>
      )}

      {contacting && (
        <ContactDialog
          partnerId={partnerId}
          prefill={contacting}
          onClose={() => setContacting(null)}
          onSent={async () => { setContacting(null); setTab('messages'); await reload() }}
        />
      )}
    </div>
  )
}

function DisputeCard({ d, onRespond }: { d: Dispute; onRespond: () => void }) {
  const mine = d.owner === 'seller'
  const overdue = d.due_on ? d.due_on < new Date().toISOString().slice(0, 10) : false
  /* "Upload evidence" was `toast('Evidence upload opened')`. On a screen whose
     whole subject is a disagreement about what was delivered, that is the one
     control that decides the outcome. */
  const [evidence, setEvidence] = useState<Attachment[]>([])
  const [showing, setShowing] = useState(false)
  const [busy, setBusy] = useState(false)
  const picker = useRef<HTMLInputElement>(null)

  const settled = d.status === 'resolved' || d.status === 'rejected'

  const reload = useCallback(async () => setEvidence(await loadEvidence(d.id)), [d.id])
  useEffect(() => { void reload() }, [reload])

  const upload = async (f: File) => {
    const check = validateFile(f, evidence)
    if (!check.ok) { toast(check.reason, 'error'); return }
    setBusy(true)
    const r = await attachEvidence({ disputeId: d.id, file: f })
    setBusy(false)
    toast(r.ok ? r.note ?? 'Attached' : r.reason, r.ok ? 'success' : 'error')
    if (r.ok) await reload()
  }

  const open = async (a: Attachment) => {
    const url = await openLink(a)
    if (!url) { toast('That file cannot be opened.', 'error'); return }
    const safe = safeStorageUrl(url)
    if (!safe) { toast('That file cannot be opened.', 'error'); return }
    window.open(safe, '_blank', 'noopener,noreferrer')
  }

  const withdraw = async (a: Attachment) => {
    const r = await withdrawEvidence({ attachment: a, open: !settled })
    toast(r.ok ? r.note ?? 'Removed' : r.reason, r.ok ? 'success' : 'error')
    if (r.ok) await reload()
  }

  return (
    <SectionCard title={d.reason}
                 subtitle={`${d.id} · order ${d.order_ref} · raised by ${d.buyer} ${fmtDate(d.raised)}`}>
      <div style={{ padding: '16px 20px' }}>
        <div style={{ display: 'flex', gap: '12px', alignItems: 'flex-start', flexWrap: 'wrap' }}>
          <div style={{ display: 'flex', gap: '6px', alignItems: 'center' }}>
            <StatusPill status={mine ? 'pending' : 'open'} />
            <span className="c-sub" style={{ fontWeight: 700, color: mine ? 'var(--warning)' : undefined }}>
              {STATUS_LABEL[d.status]}
            </span>
          </div>
          <div style={{ flex: 1 }} />
          <div style={{ textAlign: 'right' }}>
            <div style={{ fontWeight: 700, fontSize: 'var(--text-lg)' }}>${fmtMoney(Number(d.amount))}</div>
            <div className="c-sub">held from settlement</div>
          </div>
        </div>

        {d.detail && (
          <p className="c-sub" style={{ margin: '12px 0 0', lineHeight: 1.55 }}>
            {d.detail}
          </p>
        )}

        {/* Whose move, and by when. A dispute where nobody knows whose turn it
            is ages quietly for a month. */}
        <div style={{
          marginTop: '14px', paddingTop: '13px', borderTop: '1px solid var(--border-light)',
          display: 'flex', justifyContent: 'space-between', alignItems: 'center', gap: '10px', flexWrap: 'wrap',
        }}>
          <span className="c-sub" style={{ color: overdue ? 'var(--danger)' : undefined }}>
            <Clock size={12} aria-hidden="true" style={{ display: 'inline', verticalAlign: '-1px', marginRight: '4px' }} />
            {mine
              ? `Your move${d.due_on ? ` — reply by ${fmtDate(d.due_on)}${overdue ? ', which has passed' : ''}` : ''}`
              : `With the marketplace${d.due_on ? ` — expect an answer by ${fmtDate(d.due_on)}` : ''}`}
          </span>
          <div style={{ display: 'flex', gap: '8px' }}>
            <input ref={picker} type="file" accept={ACCEPT_ATTRIBUTE} style={{ display: 'none' }}
                   onChange={e => { const f = e.target.files?.[0]; if (f) void upload(f); e.target.value = '' }} />
            <Btn variant="secondary" size="sm" onClick={() => setShowing(true)}>
              <Paperclip size={13} aria-hidden="true" /> Evidence{evidence.length ? ` (${evidence.length})` : ''}
            </Btn>
            <Btn variant="primary" size="sm" onClick={onRespond}>Respond</Btn>
          </div>
        </div>
      </div>

      <Modal
        open={showing}
        onClose={() => setShowing(false)}
        title={`Evidence on ${d.id}`}
        footer={
          <div style={{ display: 'flex', gap: '8px', justifyContent: 'space-between', width: '100%' }}>
            <Btn variant="secondary" disabled={busy || settled} onClick={() => picker.current?.click()}>
              <Paperclip size={14} aria-hidden="true" /> {busy ? 'Uploading…' : 'Attach a file'}
            </Btn>
            <Btn variant="secondary" onClick={() => setShowing(false)}>Close</Btn>
          </div>
        }>
        <div style={{ display: 'flex', flexDirection: 'column', gap: '14px' }}>
          <Callout tone={settled ? 'info' : 'warning'}
                   title={settled ? 'This dispute is closed' : 'What actually settles this'}>
            {settled
              ? 'Nothing more can be attached. What is here was what the decision was made on, and it stays.'
              : `A photograph of the sealed carton, the courier's proof of delivery, the serial numbers you shipped — whatever shows what left you. ${acceptedLabel()}, up to ${sizeOf(10 * 1024 * 1024)} each. The marketplace and anybody at your company can see these; the buyer cannot.`}
          </Callout>

          {evidence.length === 0 ? (
            <EmptyState message="Nothing attached yet. A dispute decided on two accounts and no evidence goes to whoever wrote the better paragraph." />
          ) : (
            <div style={{ display: 'flex', flexDirection: 'column', gap: '8px' }}>
              {evidence.map(a => {
                const scan = scanNote(a.scan)
                return (
                  <div key={a.id} style={{
                    display: 'flex', gap: '10px', alignItems: 'center',
                    border: '1px solid var(--border)', borderRadius: 'var(--radius-md)', padding: '10px 12px',
                  }}>
                    <Paperclip size={15} aria-hidden="true" style={{ color: 'var(--text-tertiary)', flexShrink: 0 }} />
                    <div style={{ flex: 1, minWidth: 0 }}>
                      <div style={{ fontSize: 'var(--text-sm)', fontWeight: 600, overflow: 'hidden', textOverflow: 'ellipsis', whiteSpace: 'nowrap' }}>
                        {a.filename}
                      </div>
                      <div className="c-sub">
                        {sizeOf(a.bytes)} · {a.uploaded_by} · {fmtDate(a.uploaded_at)}
                      </div>
                      <div style={{
                        fontSize: 'var(--text-xs)',
                        color: scan.tone === 'bad' ? 'var(--danger)' : scan.tone === 'warn' ? 'var(--warning)' : 'var(--success)',
                      }}>{scan.text}</div>
                    </div>
                    {canOpen(a) && (
                      <Btn variant="secondary" size="sm" onClick={() => void open(a)}>Open</Btn>
                    )}
                    {!settled && (
                      <Btn variant="secondary" size="sm" aria-label={`Withdraw ${a.filename}`} onClick={() => void withdraw(a)}>
                        <Trash2 size={13} aria-hidden="true" />
                      </Btn>
                    )}
                  </div>
                )
              })}
            </div>
          )}
        </div>
      </Modal>
    </SectionCard>
  )
}

function MessageCard({ m }: { m: PartnerMessage }) {
  const desk = TOPICS.find(t => t.id === m.topic)?.desk ?? 'Marketplace support'
  return (
    <div style={{
      border: `1px solid ${m.status === 'open' ? 'var(--warning)' : 'var(--border)'}`,
      borderRadius: 'var(--radius-md)', overflow: 'hidden',
    }}>
      <div style={{
        display: 'flex', gap: '9px', alignItems: 'center', padding: '9px 12px', flexWrap: 'wrap',
        background: m.status === 'open' ? 'var(--warning-bg)' : 'var(--bg-alt)',
      }}>
        <MessageSquare size={13} aria-hidden="true" style={{ color: 'var(--text-tertiary)' }} />
        <strong>{m.subject}</strong>
        {m.priority === 'urgent' && (
          <StatusBadge tone="danger" icon={null}>URGENT</StatusBadge>
        )}
        <span className="c-sub">
          {desk} · {m.raised_by} · {fmtDate(m.raised_at)}
          {m.ref ? ` · about ${m.ref}` : ''}
        </span>
        <span style={{ marginLeft: 'auto' }}>
          <StatusBadge tone={m.status === 'open' ? 'warning' : m.status === 'answered' ? 'success' : 'neutral'}>
            {m.status === 'open' ? 'Awaiting a reply' : m.status}
          </StatusBadge>
        </span>
      </div>
      <p className="c-sub" style={{ margin: 0, padding: '10px 12px', lineHeight: 1.55 }}>
        {m.body}
      </p>
      {m.answer && (
        <div style={{ padding: '10px 12px', borderTop: '1px solid var(--border-light)', background: 'var(--bg-alt)' }}>
          <div style={{ fontWeight: 700, color: 'var(--brand-navy)' }}>
            {m.answered_by}{m.answered_at ? ` · ${fmtDate(m.answered_at)}` : ''}
          </div>
          <p className="c-sub" style={{ margin: '3px 0 0', lineHeight: 1.55 }}>
            {m.answer}
          </p>
        </div>
      )}
    </div>
  )
}

function ContactDialog({ partnerId, prefill, onClose, onSent }: {
  partnerId: string
  prefill: { ref?: string; subject?: string }
  onClose: () => void
  onSent: () => Promise<void>
}) {
  const [subject, setSubject] = useState(prefill.subject ?? '')
  const [topic, setTopic] = useState<PartnerMessage['topic']>(prefill.ref ? 'dispute' : 'settlement')
  const [body, setBody] = useState('')
  const [urgent, setUrgent] = useState(false)
  const [busy, setBusy] = useState(false)

  const desk = TOPICS.find(t => t.id === topic)?.desk ?? 'Marketplace support'
  const problem = !subject.trim()
    ? 'Give it a subject — it is what the desk sees first.'
    : body.trim().length < 20
    ? 'Say a bit more. A line the desk has to come back and ask about takes two days rather than one.'
    : null

  return (
    <Modal open onClose={onClose} title="Contact the marketplace"
      footer={<>
        <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
        <Btn size="sm" disabled={!!problem || busy} onClick={async () => {
          setBusy(true)
          try {
            const res = await contactMarketplace({
              partnerId, subject, topic, body,
              raisedBy: 'Seller operations', ref: prefill.ref ?? null, urgent,
            })
            if (!res.ok) { toast(res.reason, 'error'); return }
            toast(res.note ?? 'Sent')
            await onSent()
          } finally { setBusy(false) }
        }}>Send</Btn>
      </>}>
      <div style={{ display: 'flex', flexDirection: 'column', gap: '14px' }}>
        <Callout tone="info">
          Replies come back here rather than by email, so the whole thread stays against your account.
          Choosing the right subject matters — it decides which desk reads it, and a settlement question
          in a general inbox waits behind everything else.
        </Callout>

        {prefill.ref && (
          <Callout tone="warning">This will be attached to {prefill.ref}, so the desk sees it alongside the dispute.</Callout>
        )}

        <FormField label="What is it about" required hint={`Goes to the ${desk.toLowerCase()}.`}>
          <Select value={topic} onChange={e => setTopic(e.target.value as PartnerMessage['topic'])}>
            {TOPICS.map(t => <option key={t.id} value={t.id}>{t.label}</option>)}
          </Select>
        </FormField>

        <FormField label="Subject" required>
          <TextInput value={subject} onChange={e => setSubject(e.target.value)}
                     placeholder="e.g. Hold on the June statement with no reference" />
        </FormField>

        <FormField label="What you need" required
                   hint="Include the reference and what you have already tried — it is the difference between one reply and three.">
          <TextArea value={body} onChange={e => setBody(e.target.value)} rows={5} />
        </FormField>

        <label style={{ display: 'flex', gap: '7px', alignItems: 'center', fontSize: 'var(--text-xs)', color: 'var(--text-secondary)', cursor: 'pointer' }}>
          <input type="checkbox" checked={urgent} onChange={e => setUrgent(e.target.checked)} />
          This is holding up money or an order
        </label>

        {problem && <Callout tone="danger">{problem}</Callout>}
      </div>
    </Modal>
  )
}
