import { useState, useEffect, useCallback } from 'react'
import { LifeBuoy, Plus, TriangleAlert as AlertTriangle, Pause, Send } from 'lucide-react'
import {
  StatCard, SectionCard, Table, Td, StatusPill, fmtInt, Btn, toast, Modal,
  FormField, TextArea, TextInput, Select, EmptyState,
} from '../operator/shared'
import { Callout } from '../OnboardingJourney'
import { Pager, usePaging } from '../Pager'
import { loadAccount } from '../../lib/enterpriseRepo'
import type { AccountBook } from '../../lib/enterpriseRepo'
import { loadSupport, raiseTicket, replyToTicket, confirmResolved, reopenTicket } from '../../lib/supportRepo'
import type { SupportBook } from '../../lib/supportRepo'
import { attachFile } from '../../lib/attachmentRepo'
import { loadRequesterSla } from '../../lib/ticketSlaRepo'
import type { RequesterSla } from '../../lib/ticketSlaRepo'
import { TicketDueLines } from '../TicketDueLines'
import { AttachmentPicker } from '../AttachmentPicker'
import {
  queue, summarise, byCategory, standing, pastTarget, isOpen, duration,
  categoriesFor, priorityFor, respondTarget, waitingOn, STATE_LABEL,
  awaitingConfirmation, confirmWindow, closedBecause,
} from '../../lib/support'
import type { Ticket } from '../../lib/support'

/* Support, as a shared inbox rather than a private one.
 *
 * A ticket belongs to the account, not to whoever happened to raise it — the
 * colleague picking it up next week is rarely the person who opened it, and a
 * queue only they can see is a queue that stalls when they are away.
 *
 * The number that makes the SLA honest is worked time: anything spent waiting
 * on the account does not count against the marketplace's target. It cuts both
 * ways and is worth saying out loud, because a queue measured on elapsed time
 * teaches a desk to close tickets rather than answer them.
 */

const NOW = new Date()

export function EnterpriseSupport() {
  const [book, setBook] = useState<SupportBook | null>(null)
  const [account, setAccount] = useState<AccountBook | null>(null)
  const [raising, setRaising] = useState(false)
  const [open, setOpen] = useState<string | null>(null)
  /* Due times from the SLA the desk works to (spec 24); empty before the
     migration, and the thread then reads as it always did. */
  const [due, setDue] = useState<Record<string, RequesterSla>>({})

  const reload = useCallback(async () => {
    const [s, a, d] = await Promise.all([loadSupport(), loadAccount(), loadRequesterSla().catch(() => ({}))])
    setBook(s); setAccount(a); setDue(d)
  }, [])
  useEffect(() => { void reload() }, [reload])

  /* Derived above the loading guard, because `usePaging` is a hook: below an
     early return it runs on some renders and not others, and React blanks the
     screen the moment `book` arrives. */
  const rows = queue(book?.tickets ?? [], NOW)
  const page = usePaging(rows)

  if (!book || !account) return <div style={{ textAlign: 'center', padding: '40px' }}><div className="spinner" style={{ margin: '0 auto' }} /></div>

  const s = summarise(book.tickets, NOW)
  const late = book.tickets.filter(t => pastTarget(t, NOW))
  const waiting = book.tickets.filter(t => t.waiting_on_customer && isOpen(t))

  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: '20px' }}>
      <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'flex-start', gap: '16px', flexWrap: 'wrap' }}>
        <div>
          <h1 style={{ fontSize: 'var(--text-2xl)', fontWeight: 800, color: 'var(--text)' }}>Support</h1>
          <p style={{ fontSize: 'var(--text-sm)', color: 'var(--text-tertiary)', marginTop: '4px' }}>
            {s.open} open · {s.past} past target · {s.resolved} resolved.
            Everyone on the account sees every ticket, whoever raised it.
          </p>
        </div>
        <Btn onClick={() => setRaising(true)}><Plus size={14} /> Raise a ticket</Btn>
      </div>

      {book.loadError && <Callout tone="danger" title="Some of this did not load">{book.loadError}</Callout>}

      {waiting.length > 0 ? (
        <Callout tone="warning" title={`${waiting.length} ticket${waiting.length === 1 ? ' is' : 's are'} waiting on you`}>
          The marketplace has asked a question and the clock is paused until somebody answers — so this is not
          counting against their target, and it is not moving either. {waiting.map(t => t.id).join(', ')}.
        </Callout>
      ) : late.length > 0 ? (
        <Callout tone="danger" title={`${late.length} ticket${late.length === 1 ? ' is' : 's are'} past the resolution target`}>
          {late[0].subject} has been escalated automatically — nobody had to remember to do it, which is the
          point of an SLA rather than a promise.
        </Callout>
      ) : (
        <Callout tone="success" title="Nothing is past target">
          Time spent waiting on you is not counted against the marketplace, and time spent waiting on them is.
        </Callout>
      )}

      <div className="stat-row">
        <StatCard label="Open" value={fmtInt(s.open)}
                  sublabel={s.unassigned ? `${s.unassigned} not picked up yet` : 'All assigned'}
                  color={s.open ? 'var(--brand-accent-dark)' : 'var(--success)'} />
        <StatCard label="Past target" value={fmtInt(s.past)}
                  sublabel={s.past ? 'Escalated automatically' : 'Everything inside its target'}
                  color={s.past ? 'var(--danger)' : 'var(--success)'} />
        <StatCard label="Waiting on you" value={fmtInt(s.waiting)}
                  sublabel="The clock is paused — not counted against them"
                  color={s.waiting ? 'var(--warning)' : undefined} />
        <StatCard label="Resolved" value={fmtInt(s.resolved)}
                  sublabel={s.medianWorked !== null ? `Median ${duration(s.medianWorked)} of worked time` : 'None yet'}
                  color="var(--success)" />
      </div>

      <SectionCard title="Your tickets"
                   subtitle="Worked first, then closest to target. Click a row to read the thread.">
        {rows.length === 0 ? <EmptyState message="Nothing raised on this account yet" /> : (
          <><Table headers={['Ticket', 'Subject', 'Raised by', 'Priority', 'With', 'Against target', 'State']}>
            {page.rows.map(t => {
              const st = standing(t, NOW)
              return (
                <>
                  <tr key={t.id} onClick={() => setOpen(open === t.id ? null : t.id)} style={{ cursor: 'pointer' }}>
                    <Td>
                      <div style={{ fontWeight: 600 }}>{t.id}</div>
                      <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>
                        {book.categories.find(c => c.id === t.category)?.label ?? t.category}
                      </div>
                    </Td>
                    <Td>
                      <div>{t.subject}</div>
                      {t.ref && <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>{t.ref}</div>}
                    </Td>
                    <Td right style={{ fontSize: 'var(--text-xs)' }}>{t.opened_by}</Td>
                    <Td right>
                      <span style={{
                        fontSize: 'var(--text-xs)', fontWeight: 700,
                        color: t.priority === 'P1' ? 'var(--danger)' : t.priority === 'P2' ? 'var(--warning)' : 'var(--text-secondary)',
                      }}>{t.priority}</span>
                    </Td>
                    <Td right style={{ fontSize: 'var(--text-xs)' }}>{waitingOn(t)}</Td>
                    <Td right style={{
                      fontSize: 'var(--text-xs)', maxWidth: '230px', textAlign: 'right',
                      /* A sentence in a right-aligned cell, which does not wrap by default. */
                      whiteSpace: 'normal',
                      color: st.state === 'over' ? 'var(--danger)' : st.state === 'paused' ? 'var(--warning)' : 'var(--text-tertiary)',
                    }}>{st.text}</Td>
                    <Td right>
                      <StatusPill status={
                        t.status === 'escalated' ? 'escalated'
                          : t.status === 'waiting' ? 'pending'
                            : t.status === 'resolved' || t.status === 'closed' ? 'resolved'
                              : t.status === 'new' ? 'open' : 'active'} />
                    </Td>
                  </tr>
                  {open === t.id && (
                    <tr key={`${t.id}-thread`}>
                      <td colSpan={7} style={{ padding: '14px 18px', background: 'var(--bg-alt)', borderBottom: '1px solid var(--border)' }}>
                        {isOpen(t) && <TicketDueLines sla={due[t.id]} />}
                        <Thread ticket={t} book={book} account={account} onDone={reload} />
                      </td>
                    </tr>
                  )}
                </>
              )
            })}
          </Table>
          <div style={{ padding: '0 18px 12px' }}><Pager page={page} noun="tickets" /></div></>
        )}
      </SectionCard>

      <div style={{ display: 'grid', gridTemplateColumns: 'repeat(auto-fit, minmax(320px, 1fr))', gap: '16px' }}>
        <SectionCard title="What you keep raising"
                     subtitle="A pattern here is worth a conversation with the account team rather than another ticket">
          <Table headers={['Category', 'Raised', 'Still open', 'Past target']}>
            {byCategory(book.tickets, book.categories, NOW).map(c => (
              <tr key={c.id}>
                <Td>{c.label}</Td>
                <Td right>{c.total}</Td>
                <Td right>{c.open || '—'}</Td>
                <Td right style={{ color: c.past ? 'var(--danger)' : undefined }}>{c.past || '—'}</Td>
              </tr>
            ))}
          </Table>
        </SectionCard>

        <SectionCard title="What the targets are"
                     subtitle="The same numbers the queue is measured against — not a separate promise">
          <Table headers={['Priority', 'What it means', 'First reply', 'Resolution']}>
            {book.sla.map(s2 => (
              <tr key={s2.priority}>
                <Td><strong>{s2.priority}</strong> {s2.label}</Td>
                <Td style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', maxWidth: '280px', lineHeight: 1.4 }}>{s2.meaning}</Td>
                <Td right>{duration(s2.respond_mins)}</Td>
                <Td right>{duration(s2.resolve_mins)}</Td>
              </tr>
            ))}
          </Table>
          <div style={{ padding: '12px 20px', fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', lineHeight: 1.6 }}>
            Time spent waiting on you is excluded from the resolution target. Without that the number would
            measure how quickly you reply to the marketplace rather than how quickly they fix things.
          </div>
        </SectionCard>
      </div>

      {raising && (
        <RaiseModal book={book} account={account}
                    onClose={() => setRaising(false)}
                    onDone={async () => { setRaising(false); await reload() }} />
      )}
    </div>
  )
}

function Thread({ ticket, book, account, onDone }: {
  ticket: Ticket; book: SupportBook; account: AccountBook; onDone: () => Promise<void>
}) {
  const [reply, setReply] = useState('')
  const [saying, setSaying] = useState(false)
  const [busy, setBusy] = useState(false)
  const me = account.me?.name ?? 'The account'
  const window_ = confirmWindow(ticket, new Date())

  const send = async () => {
    setBusy(true)
    const res = await replyToTicket(ticket, reply, me)
    setBusy(false)
    toast(res.ok ? res.note ?? 'Sent' : res.reason, res.ok ? 'success' : 'error')
    if (res.ok) { setReply(''); await onDone() }
  }

  /* The account's word, which is the only thing that closes this. */
  const confirm = async () => {
    setBusy(true)
    const res = await confirmResolved(ticket, me)
    setBusy(false)
    toast(res.ok ? res.note ?? 'Closed' : res.reason, res.ok ? 'success' : 'error')
    if (res.ok) await onDone()
  }

  /* It was not fixed. Back to the desk with the reason on the thread, and the
     reopen counted — a ticket that bounces twice was cleared, not answered. */
  const reject = async () => {
    setBusy(true)
    const res = await reopenTicket(ticket, reply, me)
    setBusy(false)
    toast(res.ok ? res.note ?? 'Reopened' : res.reason, res.ok ? 'success' : 'error')
    if (res.ok) { setReply(''); setSaying(false); await onDone() }
  }

  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: '10px' }}>
      {ticket.messages.map((m, i) => (
        <div key={i} style={{
          padding: '10px 12px', borderRadius: 'var(--radius-md)',
          background: m.who === 'System' ? 'transparent' : 'var(--surface)',
          border: m.who === 'System' ? 'none' : '1px solid var(--border)',
          fontStyle: m.who === 'System' ? 'italic' : 'normal',
        }}>
          <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', fontWeight: 600 }}>
            {m.who} · {m.when}
          </div>
          <div style={{ fontSize: 'var(--text-sm)', color: 'var(--text-secondary)', lineHeight: 1.5, marginTop: '2px' }}>{m.text}</div>
        </div>
      ))}

      {ticket.resolution_note && !isOpen(ticket) && (
        <Callout tone="success" title="How it was resolved">{ticket.resolution_note}</Callout>
      )}

      {ticket.status === 'closed' && closedBecause(ticket) && (
        <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>
          {closedBecause(ticket)}
          {ticket.reopened > 0 && ` Sent back ${ticket.reopened} time${ticket.reopened === 1 ? '' : 's'} before it stuck.`}
        </div>
      )}

      {/* The rung the queue never had. The desk has answered; nothing is over
          until this account says so, or until the window runs out. */}
      {awaitingConfirmation(ticket) && (
        <div style={{ display: 'flex', flexDirection: 'column', gap: '8px' }}>
          <Callout tone={window_?.lapsed ? 'warning' : 'info'} title="Is this actually resolved?">
            {window_?.text ?? 'Tell us whether this is fixed.'}
            {ticket.reopened > 0 && ` You have sent this back ${ticket.reopened} time${ticket.reopened === 1 ? '' : 's'} already.`}
          </Callout>

          {saying ? (
            <>
              <TextArea rows={3} value={reply} onChange={e => setReply(e.target.value)}
                        placeholder="What is still wrong? This goes back to the desk with the ticket." />
              <div style={{ display: 'flex', gap: '8px', justifyContent: 'flex-end' }}>
                <Btn variant="secondary" size="sm" onClick={() => setSaying(false)}>Cancel</Btn>
                <Btn variant="danger" size="sm" onClick={reject} disabled={busy || !reply.trim()}>
                  Send it back
                </Btn>
              </div>
            </>
          ) : (
            <div style={{ display: 'flex', gap: '8px', justifyContent: 'flex-end' }}>
              <Btn variant="secondary" size="sm" onClick={() => setSaying(true)}>No, it is not fixed</Btn>
              <Btn variant="success" size="sm" onClick={confirm} disabled={busy}>
                Yes, this is resolved
              </Btn>
            </div>
          )}
        </div>
      )}

      {isOpen(ticket) && (
        <div style={{ display: 'flex', flexDirection: 'column', gap: '8px' }}>
          {ticket.waiting_on_customer && (
            <Callout tone="warning" title="This one is waiting on you">
              The clock is paused. Replying restarts it and puts the ticket back with the marketplace.
            </Callout>
          )}
          <TextArea rows={3} value={reply} onChange={e => setReply(e.target.value)}
                    placeholder="Add to the thread…" />
          <div style={{ display: 'flex', gap: '8px', justifyContent: 'flex-end' }}>
            {/* No "close it" here on purpose. An open ticket is one the desk
                has not answered yet, and a requester closing it themselves is
                a question that went unanswered and got filed as resolved. */}
            <Btn size="sm" onClick={send} disabled={busy || !reply.trim()}><Send size={12} /> Reply</Btn>
          </div>
        </div>
      )}
    </div>
  )
}

function RaiseModal({ book, account, onClose, onDone }: {
  book: SupportBook; account: AccountBook; onClose: () => void; onDone: () => Promise<void>
}) {
  const cats = categoriesFor(book.categories, 'enterprise')
  const [category, setCategory] = useState(cats[0]?.id ?? 'other')
  const [subject, setSubject] = useState('')
  const [note, setNote] = useState('')
  const [ref, setRef] = useState('')
  const [files, setFiles] = useState<File[]>([])
  const [busy, setBusy] = useState(false)

  const priority = priorityFor(category, book.categories)
  const chosen = book.categories.find(c => c.id === category)
  const respond = respondTarget(priority, book.sla)

  const submit = async () => {
    setBusy(true)
    const res = await raiseTicket({
      draft: { subject, category, note, ref: ref.trim() || null },
      book, persona: 'enterprise',
      raisedBy: account.me?.name ?? 'The account',
      org: account.account?.company ?? 'Enterprise',
      accountId: account.account?.id ?? null,
      memberId: account.me?.id ?? null,
      channel: 'Enterprise portal',
    })
    if (!res.ok) { setBusy(false); toast(res.reason, 'error'); return }

    /* The ticket first, then what backs it up: a file needs a ticket to hang
       off. A failed upload does not throw the ticket away — it names the files
       so they can be sent again on the thread. */
    const failed: string[] = []
    for (const f of files) {
      const up = await attachFile({ ticketId: res.ticket_id, file: f })
      if (!up.ok) failed.push(f.name)
    }
    setBusy(false)
    toast(failed.length
      ? `${res.note ?? 'Raised'} ${failed.length} file${failed.length === 1 ? '' : 's'} did not upload.`
      : res.note ?? 'Raised', failed.length ? 'info' : 'success')
    await onDone()
  }

  return (
    <Modal open onClose={onClose} title="Raise a ticket"
      footer={<>
        <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
        <Btn size="sm" onClick={submit} disabled={busy}>{busy ? 'Raising…' : 'Raise it'}</Btn>
      </>}>
      <FormField label="What is it about" required hint={chosen?.hint}>
        <Select value={category} onChange={e => setCategory(e.target.value)}>
          {cats.map(c => <option key={c.id} value={c.id}>{c.label}</option>)}
        </Select>
      </FormField>

      <FormField label="Subject" required hint="A queue is triaged on this line before anybody opens it">
        <TextInput value={subject} onChange={e => setSubject(e.target.value)}
                   placeholder="e.g. Twelve occupancy sensors will not pair with the gateway" />
      </FormField>

      <FormField label="What is happening" required
                 hint="The first person to read this has only what you write here">
        <TextArea rows={4} value={note} onChange={e => setNote(e.target.value)} />
      </FormField>

      <FormField label="Reference" hint="An order, invoice, subscription or refund it is about — optional but it saves a round trip">
        <TextInput value={ref} onChange={e => setRef(e.target.value)} placeholder="e.g. INV-2026-0781" />
      </FormField>

      <div style={{ marginBottom: '16px' }}>
        <AttachmentPicker
          files={files}
          onChange={setFiles}
          disabled={busy}
          hint="A screenshot, a photo of the hardware or the log the device wrote. Everyone on the account can see it."
          onError={reason => reason && toast(reason, 'error')}
        />
      </div>

      <Callout tone="info" title={`This will be raised as ${priority}`}>
        The priority comes from what it is about rather than from who is asking — otherwise everything becomes
        a P1 within a week. First reply within {duration(respond)}, resolved or escalated inside{' '}
        {duration(book.sla.find(s => s.priority === priority)?.resolve_mins ?? 1440)} of worked time.
        Everyone on {account.account?.company ?? 'the account'} will be able to see it.
      </Callout>
    </Modal>
  )
}

export { LifeBuoy, AlertTriangle, Pause }
