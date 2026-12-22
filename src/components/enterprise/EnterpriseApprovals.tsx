import { useState, useEffect, useCallback } from 'react'
import {
  SquareCheck as CheckSquare, Shield, Cpu, Monitor, Lock, TriangleAlert as AlertTriangle,
  History, Users, Wallet,
} from 'lucide-react'
import {
  SectionCard, Table, Td, StatusPill, fmtInt, Btn, toast, Modal,
  FormField, TextArea, TextInput, EmptyState, PageHeader,
} from '../operator/shared'
import { KpiCard, KpiRow } from '../ui/KpiCard'
import { StatusBadge } from '../ui/StatusBadge'
import { Callout } from '../OnboardingJourney'
import { Pager, usePaging } from '../Pager'
import { useAccountMoney } from './money'
import { loadAccount, decideRequisition, savePolicy } from '../../lib/enterpriseRepo'
import type { AccountBook } from '../../lib/enterpriseRepo'
import {
  waiting, decided, canDecide, whoCanDecide, approvalImpact, duplicatesOf,
  summariseApprovals, byRequester, centreUse, centresAtRisk, policyImpact,
  spentThisYear, excludedFromBudget, day, NEED_LABEL, policyMoneyFor, conversionNote,
} from '../../lib/enterprise'
import type { Requisition, Policy, Member, PolicyMoney, ReqLine } from '../../lib/enterprise'
import { useMarket } from '../../lib/MarketContext'
import { may, roleName } from '../../lib/enterpriseAdmin'
import { wouldBreach, HOLD_REASON_LABEL } from '../../lib/credit'
import { showsOffContract } from '../../lib/accountPrices'
import { OffContractMarker } from '../pricebooks/PriceTag'
import { linesFromRequisition } from '../../lib/reorderLists'
import { SaveAsListButton } from './ReorderListDialogs'
import {
  atRoot, decideScopeProblem, scopedCheck, tighteningUnits, unitBudget, unitById, unitPolicyFor,
} from '../../lib/businessUnits'

/* Approvals, from the seat of the person who signs them.
 *
 * A queue on its own is a list of things somebody else has to think about.
 * What makes it decidable is the three things sitting next to each request:
 * why it was asked for, what the account already holds that looks like it, and
 * what approving actually commits the company to. Approving places the order —
 * there is no separate "now order it" step, because that is how a requisition
 * sits approved and unordered for a fortnight.
 *
 * The one thing the procurement lead cannot do, despite sitting at the top of
 * the hierarchy, is approve their own request. That is not an oversight in the
 * permission model; it is the control an audit tests first.
 */

const VICON: Record<string, typeof Cpu> = { iot: Cpu, security: Shield, device: Monitor, devices: Monitor }

/* The policy for one requisition: the account's, tightened by its unit (spec 31). */
function policyFor(book: AccountBook, req: Requisition): Policy | null {
  if (!book.policy) return null
  return unitPolicyFor(book.policy, book.rules.off_contract, book.units, book.unitRules, book.centres, req.cost_centre).policy
}

/* canDecide with the unit's scope first and its self-approval (spec 31). */
function decideCheck(book: AccountBook, req: Requisition, me: Member, at: PolicyMoney | null, fmt: (n: number, c: string) => string) {
  const pol = policyFor(book, req)
  return scopedCheck(decideScopeProblem(req, me, book.units, book.centres),
    () => pol ? canDecide(req, me, pol, book.account?.currency ?? 'USD', at, fmt) : { ok: false as const, reason: 'Not signed in' })
}

export function EnterpriseApprovals({ onOpenUnits }: { onOpenUnits?: () => void } = {}) {
  const [book, setBook] = useState<AccountBook | null>(null)
  const [deciding, setDeciding] = useState<{ req: Requisition; approve: boolean } | null>(null)
  const [editPolicy, setEditPolicy] = useState(false)

  const reload = useCallback(async () => setBook(await loadAccount()), [])
  const { money, money0 } = useAccountMoney(book?.account?.currency)
  /* For rows that carry their own currency, which a requisition now does. */
  const { fmtIn } = useMarket()
  useEffect(() => { void reload() }, [reload])

  /* Above the loading guard: `usePaging` is a hook, and a hook after an early
     return runs on some renders and not others. */
  const historyPage = usePaging(decided(book?.requisitions ?? []))

  if (!book) return <div style={{ textAlign: 'center', padding: '40px' }}><div className="spinner" style={{ margin: '0 auto' }} /></div>

  const { account, me, policy } = book
  if (!account || !policy) {
    return <Callout tone="danger" title="This console is not attached to an account">{book.loadError ?? 'No enterprise account is linked to the signed-in user.'}</Callout>
  }

  const queue = waiting(book.requisitions)
  const history = decided(book.requisitions)
  /* Every figure compared against a limit on this screen — the threshold, each
     approver's ceiling, the cost-centre caps — is set in the account's own
     money. A requisition raised in one of the market's other currencies is
     converted to it here, once, at the fix in force on the day it was raised.
     Everything that merely *reports* what a requisition is worth stays in the
     requisition's own currency, because that is what will be paid. */
  const at = policyMoneyFor(account, book.rates)
  const judge = (r: Requisition) => at(r)?.amount ?? null
  const summary = me ? summariseApprovals(book.requisitions, me, policy, judge) : null
  const atRisk = centresAtRisk(book.centres)
  /* Spec 31: below the root, the budget that means something is the unit's
     quarter, the caps of the cost centres in scope. */
  const units = book.units ?? null
  const home = units && me && !atRoot(me, units) ? unitById(units, me.unit_id) : null
  const unitQuarter = home && units ? unitBudget(book.centres, units, home.id) : null
  const tightening = units ? tighteningUnits(book.unitRules ?? [], policy, book.rules.off_contract).approval : 0

  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: '20px' }}>
      <PageHeader title="Approvals"
        description={<>
          {queue.length} waiting · purchases at or above {money0(policy.threshold)} need finance approval
          {policy.security_signoff ? ', and security purchases need IT sign-off whatever they cost' : ''}
          {tightening > 0 && (
            <> · {onOpenUnits
              ? <Btn variant="tertiary" size="sm" onClick={onOpenUnits}>{unitsLine(tightening)}</Btn>
              : unitsLine(tightening)}</>
          )}
        </>}
        /* The account's policy is the root's to change (spec 31, decision 3). */
        actions={may(me, book.roles, 'can_set_policy') && atRoot(me, book.units ?? null) ? (
          <Btn variant="secondary" onClick={() => setEditPolicy(true)}><Shield size={14} aria-hidden="true" /> Policy</Btn>
        ) : undefined} />

      {book.loadError && <Callout tone="danger" title="Some of this did not load">{book.loadError}</Callout>}

      {me && (
        <Callout tone="info" title={`You are signed in as ${roleName(me.role, book.roles).toLowerCase()}`}>
          {me.approves_finance && me.approves_it
            ? 'You hold both finance approval and IT sign-off, so anything on this account can be decided by you — except your own requests.'
            : me.approves_finance
              ? `You hold finance approval${me.approve_limit !== null ? ` up to ${money(me.approve_limit)}` : ' with no ceiling'}. Security purchases still need IT sign-off.`
              : me.approves_it
                ? 'You hold IT sign-off. Anything at or above the threshold still needs finance as well.'
                : 'You can raise requisitions but not decide them.'}
          {' '}Approvers see the requester’s reason, the cost and what the account already holds, so a duplicate request is obvious before it is approved.
        </Callout>
      )}

      {summary && (
        <KpiRow label="Approvals summary">
          <KpiCard variant="ops" label="Waiting on you" value={fmtInt(summary.mine)}
                   context={summary.blocked ? `${summary.blocked} more need somebody else` : 'Nothing needs another approver'}
                   tone={summary.mine ? 'warning' : 'success'} />
          {/* A total, so it says what it was totalled into. `unpriced` is the
              honest remainder: a queue value quietly computed over four of five
              requisitions is worse than one that names what it left out. */}
          <KpiCard variant="money" label={`Value in the queue (${account.currency})`} value={money(summary.value)}
                   context={summary.unpriced
                     ? `${summary.waiting} requisitions · ${summary.unpriced} not converted, so not in this`
                     : `${summary.waiting} requisitions, oldest first`} />
          <KpiCard variant="ops" label="Decided" value={fmtInt(summary.approved + summary.declined)}
                   context={`${summary.approved} approved · ${summary.declined} declined`} />
          {home && unitQuarter ? (
            <KpiCard variant="money" label={`Budget this quarter for ${home.name}`}
                     value={money(unitQuarter.spent)}
                     context={`committed of ${money0(unitQuarter.cap)} across ${unitQuarter.count} cost centre${unitQuarter.count === 1 ? '' : 's'}`} />
          ) : (
          <KpiCard variant="money" label="Budget used"
                   value={money(spentThisYear(book.invoices, account))}
                   context={`of ${money0(account.budget_year)} for the year from ${day(account.fy_starts)}${
                     /* Budget spend is in the account's currency only; what it leaves out is named (rule 9). */
                     excludedText(excludedFromBudget(book.invoices, account), fmtIn)}`} />
          )}
        </KpiRow>
      )}

      {atRisk.length > 0 && (
        <Callout tone="warning" title={`${atRisk.length} cost centre${atRisk.length === 1 ? ' is' : 's are'} close to the cap`}>
          {atRisk.map(c => `${c.name} is at ${centreUse(c).pct}% of ${money(c.cap_quarter)} for ${c.quarter}, with ${money(centreUse(c).left)} left`).join('; ')}.
          Approving anything against {atRisk.length === 1 ? 'it' : 'them'} needs a decision about the cap first.
        </Callout>
      )}

      {queue.length === 0 ? (
        <SectionCard title="Nothing waiting" subtitle="Requisitions above your policy thresholds land here">
          <EmptyState message="Everything raised on this account has been decided." />
        </SectionCard>
      ) : queue.map(req => (
        <RequisitionCard key={req.id} req={req} book={book} at={at(req)}
                         onDecide={approve => setDeciding({ req, approve })} />
      ))}

      <SectionCard title="Who is asking" subtitle={`Approved value by requester in ${account.currency}, so one person driving all the spend is visible`}>
        <Table headers={['Person', 'Role', 'Cost centre', 'Raised', 'Waiting', 'Approved value']}>
          {byRequester(book.requisitions, book.members, judge).map(r => (
            <tr key={r.member.id}>
              <Td kind="text"><div style={{ fontWeight: 600 }}>{r.member.name}</div>
                  <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>{r.member.title}</div></Td>
              <Td kind="text">{roleName(r.member.role, book.roles)}</Td>
              <Td kind="text" clamp>
                {centreLabel(book, r.member.cost_centre)}
              </Td>
              <Td kind="num">{r.raised}</Td>
              <Td kind="num">{r.pending || '—'}</Td>
              <Td kind="num">{money(r.value)}
                {r.unpriced > 0 && (
                  <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>
                    +{r.unpriced} not converted
                  </div>
                )}
              </Td>
            </tr>
          ))}
        </Table>
      </SectionCard>

      <SectionCard title="Cost centres" subtitle={`Committed against each cap for ${book.centres[0]?.quarter ?? 'the quarter'}`}>
        <Table headers={['Cost centre', 'Owner', 'Cap', 'Committed', 'Left', 'Used']}>
          {book.centres.map(c => {
            const u = centreUse(c)
            return (
              <tr key={c.id}>
                <Td kind="text"><div style={{ fontWeight: 600 }}>{c.name}</div>
                    <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>{c.id}</div></Td>
                <Td kind="text" clamp>{c.owner}</Td>
                <Td kind="num">{money(c.cap_quarter)}</Td>
                <Td kind="num">{money(c.spent_quarter)}</Td>
                <Td kind="num" style={{ color: u.over ? 'var(--danger)' : undefined }}>{money(u.left)}</Td>
                <Td kind="num">
                  <div style={{ minWidth: '110px' }}>
                    <div style={{ fontWeight: 700, color: u.pct >= 90 ? 'var(--danger)' : u.pct >= 75 ? 'var(--warning)' : 'var(--text-secondary)' }}>
                      {u.pct}%
                    </div>
                    <div aria-hidden="true" style={{ height: '6px', borderRadius: 'var(--radius-sm)', background: 'var(--bg-alt)', overflow: 'hidden', marginTop: '3px' }}>
                      <div style={{
                        height: '100%', width: `${Math.min(100, u.pct)}%`, borderRadius: 'var(--radius-sm)',
                        background: u.pct >= 90 ? 'var(--danger)' : u.pct >= 75 ? 'var(--warning)' : 'var(--brand-accent-dark)',
                      }} />
                    </div>
                  </div>
                </Td>
              </tr>
            )
          })}
        </Table>
      </SectionCard>

      <SectionCard title="Decision history" subtitle={`${history.length} decided — approvals and declines are both kept`}>
        {history.length === 0 ? <EmptyState message="Nothing has been decided yet" /> : (
          <><Table headers={['Request', 'Item', 'Requester', 'Value', 'Needed', 'Decided by', 'Outcome']}>
            {historyPage.rows.map(r => (
              <tr key={r.id}>
                <Td kind="id"><div style={{ fontWeight: 600, fontVariantNumeric: 'tabular-nums' }}>{r.id}</div>
                    <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>{day(r.raised_on)}</div></Td>
                <Td kind="text">
                  <div>{r.title}</div>
                  {r.decision_note && (
                    <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', maxWidth: '380px', lineHeight: 1.4 }}>
                      {r.decision_note}
                    </div>
                  )}
                </Td>
                <Td kind="text" clamp>{nameOf(book.members, r.raised_by)}</Td>
                {/* What was ordered, in what the seller was paid — not the
                    account's primary currency, which is only the money the
                    limits are set in. */}
                <Td kind="num">{fmtIn(r.amount, r.currency)}{r.model === 'monthly' ? '/mo' : ''}</Td>
                <Td kind="text">{NEED_LABEL[r.need]}</Td>
                <Td kind="text">
                  {nameOf(book.members, r.decided_by)}
                  <div style={{ color: 'var(--text-tertiary)', fontSize: 'var(--text-xs)' }}>{day(r.decided_on)}</div>
                </Td>
                <Td kind="status">
                  <StatusPill status={r.state === 'approved' ? 'approved' : r.state === 'declined' ? 'rejected' : 'draft'} />
                  {r.order_ref && <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', marginTop: '2px' }}>{r.order_ref}</div>}
                  {/* Approved with no order against it is the state a buyer will
                      otherwise read as "ordered" and wait on. Say so here, where
                      they look, rather than only on the marketplace's screen. */}
                  {r.state === 'approved' && r.credit_hold && (
                    <div style={{ fontSize: 'var(--text-xs)', color: 'var(--warning)', marginTop: '2px' }}>
                      Held on credit{r.credit_hold_reason ? ` (${HOLD_REASON_LABEL[r.credit_hold_reason]})` : ''} — not yet with the seller
                    </div>
                  )}
                </Td>
              </tr>
            ))}
          </Table>
          <div style={{ padding: '0 18px 12px' }}><Pager page={historyPage} noun="decisions" /></div></>
        )}
      </SectionCard>

      {deciding && me && (
        <DecideModal book={book} me={me} policy={policy} req={deciding.req} approve={deciding.approve}
                     onClose={() => setDeciding(null)}
                     onDone={async () => { setDeciding(null); await reload() }} />
      )}
      {editPolicy && me && (
        <PolicyModal book={book} me={me} policy={policy}
                     onClose={() => setEditPolicy(false)}
                     onDone={async () => { setEditPolicy(false); await reload() }} />
      )}
    </div>
  )
}

/* Whether a stored line was charged at the account's own price, bought off
   it, or neither said (a quoted or bundled line, or a database without price
   books). The off marker follows decision 20 like the drawer did, except that
   a line carrying a reason is always shown: the buyer was asked for it. */
function lineStanding(l: ReqLine, shows: boolean): 'on' | 'off' | null {
  if (l.off_contract === true) return shows || !!l.off_contract_reason ? 'off' : null
  if (l.account_price_id) return 'on'
  return null
}

/* A cost centre's name; one the reader's units do not hold is said so
   rather than shown as a bare id (spec 31). */
function centreLabel(book: AccountBook, id: string | null): string {
  if (!id) return '—'
  return book.centres.find(c => c.id === id)?.name ?? (book.units ? 'a cost centre outside your units' : id)
}

function nameOf(members: Member[], id: string | null): string {
  if (!id) return '—'
  return members.find(m => m.id === id)?.name ?? id
}

/* ------------------------------------------------------------ one request -- */

function RequisitionCard({ book, req, at, onDecide }: {
  book: AccountBook; req: Requisition
  /* The requisition in the account's own money, or null where no rate covers
     the day it was raised. Computed once on the screen above rather than here,
     so the card, the queue total and the decision all judge on one figure. */
  at: PolicyMoney | null
  onDecide: (approve: boolean) => void
}) {
  const { fmtIn } = useMarket()
  /* The requisition's own money — what the seller is paid. */
  const money = (n: number) => fmtIn(n, req.currency)
  const { me, policy } = book
  const lines = book.lines.filter(l => l.requisition_id === req.id)
  const reqPolicy = policyFor(book, req)
  const allowed = me && policy
    /* `fmtIn` last: the refusal names the limit and the value, and without the
       currency table those come out as "INR 401,258.00" under a heading that
       says "₹4,01,258.00". The unit's scope is asked first (spec 31). */
    ? decideCheck(book, req, me, at, fmtIn)
    : { ok: false as const, reason: 'Not signed in' }
  const others = reqPolicy
    ? whoCanDecide(req, book.members, reqPolicy, at).filter(m => !decideScopeProblem(req, m, book.units, book.centres))
    : []
  const dupes = policy?.duplicate_flag ? duplicatesOf(lines, book.subscriptions) : []
  const centre = book.centres.find(c => c.id === req.cost_centre)
  const asList = linesFromRequisition(lines as { product_id: string | null; quantity: number; bundle_selection_id?: string | null }[], req.cost_centre)
  const Icon = VICON[req.vertical] ?? Cpu
  /* What the buyer saw on each line: their account's price, or off it with
     their reason. Read from what the database stored on the line, so a rule
     changed since does not rewrite it. Before price books exist the lines
     carry neither, and nothing is said. */
  const shows = showsOffContract(book.rules, book.prices, new Date().toISOString().slice(0, 10))
  const offCount = lines.filter(l => lineStanding(l, shows) === 'off').length

  return (
    <SectionCard title={req.title} subtitle={`${req.id} · ${nameOf(book.members, req.raised_by)} · raised ${req.raised_at}`}>
      <div style={{ padding: '20px' }}>
        <div style={{ display: 'flex', gap: '14px', alignItems: 'flex-start', flexWrap: 'wrap' }}>
          <div style={{ width: '40px', height: '40px', borderRadius: 'var(--radius)', background: 'var(--bg-alt)', display: 'flex', alignItems: 'center', justifyContent: 'center', flexShrink: 0 }}>
            <Icon size={20} aria-hidden="true" style={{ color: 'var(--text-tertiary)' }} />
          </div>
          <div style={{ flex: 1, minWidth: '240px' }}>
            <div style={{ display: 'flex', gap: '6px', alignItems: 'center', flexWrap: 'wrap' }}>
              <StatusPill status="pending" />
              <StatusBadge tone="neutral" icon={null}>{NEED_LABEL[req.need]}</StatusBadge>
              {req.cost_centre && <StatusBadge tone="neutral" icon={null}>{centre?.name ?? centreLabel(book, req.cost_centre)}</StatusBadge>}
              {req.po_ref && (
                <span style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>{req.po_ref}</span>
              )}
              {offCount > 0 && (
                <span className="pb-off__label">
                  {offCount} {offCount === 1 ? 'line' : 'lines'} off your price book
                </span>
              )}
            </div>
            <div style={{ fontSize: 'var(--text-sm)', fontStyle: 'italic', color: 'var(--text-secondary)', marginTop: '10px', lineHeight: 1.5 }}>
              “{req.reason}”
            </div>
            <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', marginTop: '6px' }}>{req.policy_note}</div>
          </div>
          <div style={{ textAlign: 'right', flexShrink: 0 }}>
            <div style={{ fontWeight: 800, fontSize: 'var(--text-lg)' }}>{money(req.amount)}</div>
            <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>
              {req.model === 'monthly' ? 'per month' : 'one-off'}
            </div>
            {/* Only where something was converted. Printing "at 1.0" on every
                same-currency requisition would be noise on nine rows in ten and
                would train an approver to stop reading it. */}
            {at && !at.native && (
              <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', marginTop: '2px' }}>
                {fmtIn(at.amount, at.currency)} against the account’s limits
                <div>at {at.rate} {at.currency}/{req.currency} on {day(at.as_of)}</div>
              </div>
            )}
            {at === null && (
              <div style={{ fontSize: 'var(--text-xs)', color: 'var(--danger)', marginTop: '2px' }}>
                No {req.currency}→{book.account?.currency} rate for {day(req.raised_on)}
              </div>
            )}
          </div>
        </div>

        {lines.length > 0 && (
          <div style={{ marginTop: '14px', border: '1px solid var(--border)', borderRadius: 'var(--radius-md)', overflow: 'hidden' }}>
            <Table headers={['Line', 'Seller', 'Qty', 'Unit', 'Total']}>
              {lines.map(l => {
                const standing = lineStanding(l, shows)
                return (
                <tr key={l.id}>
                  <Td kind="text">
                    <div>{l.name}</div>
                    {standing === 'on' && (
                      <span className="pb-badge pb-badge--contract" style={{ marginTop: '4px' }}>Your price</span>
                    )}
                    {standing === 'off' && (
                      <div style={{ marginTop: '4px' }}><OffContractMarker reason={l.off_contract_reason ?? undefined} /></div>
                    )}
                  </Td>
                  <Td kind="text" clamp>{l.seller}</Td>
                  <Td kind="num">{fmtInt(l.quantity)}</Td>
                  <Td kind="num">{money(l.unit_price)}</Td>
                  <Td kind="num" style={{ fontWeight: 600 }}>{money(l.line_total)}</Td>
                </tr>
                )
              })}
            </Table>
          </div>
        )}

        {dupes.length > 0 && (
          <div style={{ marginTop: '12px' }}>
            <Callout tone="warning" title="The account already holds this">
              {dupes.map(d => (
                <div key={d.sub.id}>
                  {d.sub.name} — {fmtInt(d.sub.quantity)} {d.sub.unit.replace('/mo', '')} from {d.sub.seller},
                  {' '}{fmtInt(d.sub.quantity - d.sub.seats_used)} of them unassigned
                  {d.sub.status === 'suspended' ? ' (suspended, running to contract end)' : ''}.
                </div>
              ))}
            </Callout>
          </div>
        )}

        <div style={{ marginTop: '16px', paddingTop: '16px', borderTop: '1px solid var(--border-light)', display: 'flex', justifyContent: 'space-between', alignItems: 'center', gap: '12px', flexWrap: 'wrap' }}>
          <span style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', flex: 1, minWidth: '200px' }}>
            {allowed.ok
              ? req.need === 'none'
                ? 'Nobody has to approve this — it is within policy. Confirming places the order.'
                : `Yours to decide.${others.length > 1 ? ` ${others.length - 1} other${others.length === 2 ? '' : 's'} could also.` : ''}`
              : others.length
                ? `${allowed.reason} ${others.map(m => m.name).join(' or ')} can.`
                : `${allowed.reason} Nobody else on the account holds the right sign-off — the policy needs looking at.`}
          </span>
          <div style={{ display: 'flex', gap: '8px' }}>
            <SaveAsListButton canWrite={may(me, book.roles, 'can_raise')} suggested={`Reorder of ${req.title}`}
              lines={asList.lines} leftOut={asList.leftOut} />
            <Btn variant="danger" size="sm" disabled={!allowed.ok} onClick={() => onDecide(false)}>Decline</Btn>
            <Btn variant="success" size="sm" disabled={!allowed.ok} onClick={() => onDecide(true)}>
              {req.need === 'none' ? 'Confirm and order' : 'Approve and order'}
            </Btn>
          </div>
        </div>
      </div>
    </SectionCard>
  )
}

function DecideModal({ book, me, policy, req, approve, onClose, onDone }: {
  book: AccountBook; me: Member; policy: Policy; req: Requisition
  approve: boolean; onClose: () => void; onDone: () => Promise<void>
}) {
  const { fmtIn } = useMarket()
  const money = (n: number) => fmtIn(n, req.currency)
  const [note, setNote] = useState('')
  const [busy, setBusy] = useState(false)
  const lines = book.lines.filter(l => l.requisition_id === req.id)
  const at = book.account ? policyMoneyFor(book.account, book.rates)(req) : null
  /* Only against the account's own money. A requisition raised in a second
     currency is judged against the limit at the converted figure, which is what
     `at` already holds — comparing the raw amount would test rupees against a
     dirham limit. */
  const breach = book.credit
    ? wouldBreach(book.credit, at?.amount ?? Number(req.amount))
    : null

  const outside = book.account ? excludedFromBudget(book.invoices, book.account) : []
  const impact = book.account
    ? [
        ...approvalImpact(req, lines, book.account, book.centres,
                          spentThisYear(book.invoices, book.account), at,
                          /* The market's formatter. Without it these bullets read
                             "INR 401,258.00" under a header saying "₹4,01,258.00". */
                          fmtIn, breach?.breach === true),
        /* The headroom above is the account-currency spend only. An approver
           is told what it leaves out, so it is not read as the whole picture. */
        ...(outside.length
          ? [`The budget headroom excludes ${outside.map(x => fmtIn(x.amount, x.currency)).join(', ')} invoiced this year in other currencies, which are not added to it.`]
          : []),
      ]
    : []

  const submit = async () => {
    setBusy(true)
    const res = await decideRequisition({
      req, me, policy, approve, note,
      currency: book.account?.currency ?? 'USD', rates: book.rates,
    })
    setBusy(false)
    /* Three outcomes, not two. A requisition held on credit was decided — the
       list has to refresh or the approver is left looking at a pending row the
       database has already approved — but it did not go to the seller, so it is
       not told in the same green as one that did. */
    toast(res.ok ? res.note ?? 'Saved' : res.reason,
      res.ok ? (res.held ? 'info' : 'success') : 'error')
    if (res.ok) await onDone()
  }

  return (
    <Modal open onClose={onClose}
      title={`${approve ? (req.need === 'none' ? 'Confirm' : 'Approve') : 'Decline'} ${req.title}`}
      footer={<>
        <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
        <Btn variant={approve ? 'success' : 'danger'} size="sm" onClick={submit} disabled={busy}>
          {busy ? 'Saving…'
            : approve ? (breach?.breach
                ? 'Approve — it will be held on credit'
                : req.need === 'none' ? 'Confirm and place the order' : 'Approve and place the order')
            : 'Decline'}
        </Btn>
      </>}>
      <div style={{ fontSize: 'var(--text-sm)', color: 'var(--text-secondary)' }}>
        {nameOf(book.members, req.raised_by)} · {money(Number(req.amount))}{req.model === 'monthly' ? ' per month' : ''} · {req.id}
        {at && !at.native && conversionNote(req, at).replace(/^ — /, ' · ')}
      </div>

      <FormField label={`Reason (shared with ${nameOf(book.members, req.raised_by)})`} required={!approve}
                 hint={approve ? 'Optional' : 'Required — they cannot revise something they were not told about'}>
        <TextArea rows={3} value={note} onChange={e => setNote(e.target.value)}
                  placeholder={approve ? 'Anything worth recording against the decision' : 'What would need to change for this to be approved'} />
      </FormField>

      {/* Said before the decision, not after it. The database makes the same
          comparison in `guard_requisition_credit` and is what actually decides;
          this exists so an approver is not surprised by it. */}
      {approve && breach?.breach && (
        <Callout tone="danger" title="This will be approved and held on credit">
          {book.account?.company ?? 'The account'} is at {money(book.credit!.exposure)} of
          {' '}{money(book.credit!.credit_limit)}, and this takes it {money(breach.over)} past
          the limit. The decision is recorded and nothing goes to the seller until the
          marketplace releases it against a payment.
        </Callout>
      )}

      {approve ? (
        <Callout tone="warning" title={breach?.breach
          ? 'What approving does, and does not do'
          : req.need === 'none' ? 'This places the order — there is no separate confirmation' : 'Approving places the order — there is no separate confirmation'}>
          <ul style={{ margin: '4px 0 0 16px' }}>{impact.map((s, i) => <li key={i}>{s}</li>)}</ul>
        </Callout>
      ) : (
        <Callout tone="info" title="Nothing is ordered and nothing is charged">
          {nameOf(book.members, req.raised_by)} is told why and can revise and resubmit. The decision stays on the record either way.
        </Callout>
      )}
    </Modal>
  )
}

/* ---------------------------------------------------------------- policy -- */

function PolicyModal({ book, me, policy, onClose, onDone }: {
  book: AccountBook; me: Member; policy: Policy; onClose: () => void; onDone: () => Promise<void>
}) {
  const [form, setForm] = useState<Policy>(policy)
  const [busy, setBusy] = useState(false)
  /* The threshold being edited is in the account's own money, so the "how many
     would have needed approval" counts have to be too. */
  const judge = book.account
    ? (r: Requisition) => policyMoneyFor(book.account!, book.rates)(r)?.amount ?? null
    : undefined
  const impact = policyImpact(policy, form, book.requisitions, judge)

  const submit = async () => {
    setBusy(true)
    const res = await savePolicy(form, me)
    setBusy(false)
    toast(res.ok ? res.note ?? 'Saved' : res.reason, res.ok ? 'success' : 'error')
    if (res.ok) await onDone()
  }

  return (
    <Modal open onClose={onClose} title="Approval policy"
      footer={<>
        <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
        <Btn size="sm" onClick={submit} disabled={busy}>{busy ? 'Saving…' : 'Save policy'}</Btn>
      </>}>
      <FormField label="Finance approval threshold" required
                 hint={`Requisitions at or above this go to whoever holds finance approval. ${book.requisitions.filter(r => r.amount >= form.threshold).length} of the ${book.requisitions.length} on record would have needed it.`}>
        <TextInput type="number" step="100" value={form.threshold}
                   onChange={e => setForm({ ...form, threshold: parseFloat(e.target.value) || 0 })} />
      </FormField>

      <div style={{ display: 'flex', flexDirection: 'column', gap: '10px' }}>
        <Toggle checked={form.security_signoff} onChange={v => setForm({ ...form, security_signoff: v })}
                label="Security purchases always need IT sign-off"
                hint="Whatever they cost. The risk on a security tool is what it connects to, not what it is worth." />
        <Toggle checked={form.duplicate_flag} onChange={v => setForm({ ...form, duplicate_flag: v })}
                label="Flag a requisition that duplicates something already held"
                hint="Shown to the approver next to the request, with how many seats are already unassigned." />
        <Toggle checked={form.auto_approve_renewals} onChange={v => setForm({ ...form, auto_approve_renewals: v })}
                label="Auto-approve renewals of existing subscriptions"
                hint="Keeps the desk clear, at the cost of nobody seeing a price rise. Most price rises arrive as renewals." />
        <Toggle checked={form.self_approve} onChange={v => setForm({ ...form, self_approve: v })}
                label="Allow an approver to approve their own requisition"
                hint="Off by default, and worth leaving off." />
      </div>

      {form.self_approve && (
        <Callout tone="danger" title="Self-approval is on">
          One person can now raise and approve the same spend. That is the control most audits test first, and
          the reason it is off by default.
        </Callout>
      )}

      {book.units && tighteningUnits(book.unitRules ?? [], policy, book.rules.off_contract).approval > 0 && (
        <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>
          {unitsLine(tighteningUnits(book.unitRules ?? [], policy, book.rules.off_contract).approval)}. A unit can only tighten what is set here.
        </div>
      )}

      {impact.length > 0 && (
        <Callout tone="warning" title="What this changes">
          <ul style={{ margin: '4px 0 0 16px' }}>{impact.map((s, i) => <li key={i}>{s}</li>)}</ul>
        </Callout>
      )}

      <FormField label="Why the policy is set this way" hint="The next person to read it needs to know">
        <TextArea rows={3} value={form.note} onChange={e => setForm({ ...form, note: e.target.value })} />
      </FormField>

      {policy.updated_by && (
        <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>
          Last changed by {policy.updated_by} on {day(policy.updated_on)}.
        </div>
      )}
    </Modal>
  )
}

function Toggle({ checked, onChange, label, hint }: {
  checked: boolean; onChange: (v: boolean) => void; label: string; hint: string
}) {
  return (
    <label style={{ display: 'flex', gap: '10px', alignItems: 'flex-start', cursor: 'pointer' }}>
      <input type="checkbox" checked={checked} onChange={e => onChange(e.target.checked)} style={{ marginTop: '3px' }} />
      <div>
        <div style={{ fontSize: 'var(--text-sm)', fontWeight: 600 }}>{label}</div>
        <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', lineHeight: 1.4 }}>{hint}</div>
      </div>
    </label>
  )
}

export { CheckSquare, Lock, AlertTriangle, History, Users, Wallet }

/** "2 units tighten these rules" (spec 31). */
function unitsLine(n: number): string {
  return `${n} unit${n === 1 ? ' tightens' : 's tighten'} these rules`
}

/** " · excludes USD 400, EUR 50": the foreign-currency spend a budget figure leaves out, or nothing. */
function excludedText(
  excluded: readonly { currency: string; amount: number }[],
  fmtIn: (n: number, c: string) => string,
): string {
  return excluded.length ? ` · excludes ${excluded.map(x => fmtIn(x.amount, x.currency)).join(', ')}` : ''
}
