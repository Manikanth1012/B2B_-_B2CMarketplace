import { useState, useEffect, useCallback, useMemo } from 'react'
import {
  Check, Clock, TriangleAlert as AlertTriangle, Inbox,
} from 'lucide-react'
import { Pager, usePaging } from '../Pager'
import { SectionCard, Table, Td, StatusPill, Btn, EmptyState, fmtInt, PageHeader, FilterBar, RowActions } from './shared'
import { Tabs } from '../ui/Tabs'
import { MaskedValue } from './MaskedValue'
import { KpiCard, KpiRow } from '../ui/KpiCard'
import { Callout } from '../OnboardingJourney'
import { StatusBadge } from '../ui/StatusBadge'
import { accountBands } from '../../lib/riskRepo'
import { ACCOUNT_RISK_LABEL, bandTone } from '../../lib/risk'
import { useMarket } from '../../lib/MarketContext'
import { loadAccountBook } from '../../lib/accountsRepo'
import { unitsAvailable } from '../../lib/businessUnitsRepo'
import { OperatorUnitsDrawer } from './OperatorUnitsDrawer'
import type { AccountBook } from '../../lib/accountsRepo'
import {
  stepsOf, progressOf, isLate, whereTheyAre, rollup, matches, deskOrder, shopperLine, inBand, bandCounts, waitingFor,
} from '../../lib/accounts'
import type { Account, Step, Band } from '../../lib/accounts'
import type { OperatorView } from '../../types/view'

/* Who the marketplace's customers are, and where each of them has got to.
 *
 * The console had Sellers and no Accounts. Companies turned up sideways — in
 * Credit & Exposure, in Agreements, in Wallets — each screen showing the slice
 * it needed, none of them answering "who are our customers". Retail shoppers
 * appeared nowhere at all.
 *
 * The sharper half was onboarding. Six steps decide whether a company can open
 * an account, one of them the credit assessment the marketplace staffs itself,
 * and they were readable only from the customer's own console. The desk that
 * owns the gate could not see the gate. Sellers have had a journey rail since
 * the beginning; companies had nothing after the accept button.
 *
 * The applications queue is not rebuilt here. Deciding a company and deciding a
 * seller is one desk's work and it already has a screen — this one counts what
 * is waiting and sends you there, rather than growing a second queue that would
 * drift from the first.
 */

/* Chips, in the order the summary cards read. Their counts come from `rollup`
   and their filter from `inBand` — the same predicates — so a chip can never
   promise more or fewer rows than the card above it. */
const BANDS: { id: Band; label: string }[] = [
  { id: 'all', label: 'All' },
  { id: 'onboarded', label: 'Onboarded' },
  { id: 'inFlight', label: 'Part-way through' },
  { id: 'overdue', label: 'Overdue' },
  { id: 'waiting', label: 'Waiting' },
]

const TODAY = new Date().toISOString().slice(0, 10)

export function OperatorAccounts({ onNavigate }: { onNavigate?: (v: OperatorView) => void }) {
  const { fmtIn } = useMarket()
  const [book, setBook] = useState<AccountBook | null>(null)
  const [tab, setTab] = useState<'business' | 'retail'>('business')
  const [q, setQ] = useState('')
  const [band, setBand] = useState<Band>('all')
  const [openId, setOpenId] = useState<string | null>(null)
  /* Business units (spec 31): the Units action appears once the migration is there. */
  const [hasUnits, setHasUnits] = useState(false)
  const [unitsOf, setUnitsOf] = useState<Account | null>(null)
  useEffect(() => { void unitsAvailable().then(setHasUnits) }, [])

  const reload = useCallback(async () => setBook(await loadAccountBook()), [])
  /* Risk bands by business account id, and by shopper user id; empty until
     the risk migration is applied. */
  const [risk, setRisk] = useState<Awaited<ReturnType<typeof accountBands>>>(new Map())
  const [shopperRisk, setShopperRisk] = useState<Awaited<ReturnType<typeof accountBands>>>(new Map())
  useEffect(() => {
    void accountBands('business').then(setRisk)
    void accountBands('shopper').then(setShopperRisk)
  }, [])
  useEffect(() => { void reload() }, [reload])

  const accounts = book?.accounts ?? []
  const steps = book?.steps ?? []

  const ordered = useMemo(
    () => deskOrder(accounts.filter(a => matches(a, q) && inBand(a, steps, TODAY, band)), steps, TODAY),
    [accounts, steps, q, band])
  const shoppers = useMemo(
    () => (book?.shoppers ?? []).filter(s =>
      !q.trim() || [s.name, s.email ?? '', s.market ?? ''].some(v => v.toLowerCase().includes(q.trim().toLowerCase()))),
    [book?.shoppers, q])

  /* Above the loading guard — a hook after an early return runs on some renders
     and not others. */
  const bizPage = usePaging(ordered, { resetKey: q + tab + band })
  const retailPage = usePaging(shoppers, { resetKey: q + tab })

  if (!book) {
    return <div style={{ textAlign: 'center', padding: '40px' }}><div className="spinner" style={{ margin: '0 auto' }} /></div>
  }

  const totals = rollup({ accounts, steps, waiting: book.waiting, today: TODAY })
  /* The chips count the list the search leaves, not the whole book, so "Overdue
     3" never sits above a list of one. The summary cards above stay on the
     whole book — they describe the book, not the search. */
  const waitingShown = waitingFor(book.waitingApps, q)
  const bandCount = bandCounts(
    accounts.filter(a => matches(a, q)), steps, TODAY, waitingShown.length)
  /* Arrow keys move between the chips, as a radio group does; only the
     selected chip is in the tab order. */
  const onChipKey = (e: React.KeyboardEvent<HTMLDivElement>) => {
    const dir = e.key === 'ArrowRight' || e.key === 'ArrowDown' ? 1
      : e.key === 'ArrowLeft' || e.key === 'ArrowUp' ? -1 : 0
    if (!dir) return
    e.preventDefault()
    const i = BANDS.findIndex(b => b.id === band)
    const next = BANDS[(i + dir + BANDS.length) % BANDS.length].id
    setBand(next)
    e.currentTarget.querySelector<HTMLButtonElement>(`[data-band="${next}"]`)?.focus()
  }
  const open = openId ? accounts.find(a => a.id === openId) ?? null : null

  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: '20px' }}>
      <PageHeader
        title="Accounts"
        description="Who buys from this marketplace — companies and their onboarding, and the people who shop here.">
        <Tabs ariaLabel="Account type" panelIdPrefix="acct-panel-" value={tab} onChange={id => setTab(id as 'business' | 'retail')}
          tabs={[
            { id: 'business', label: 'Businesses', count: accounts.length },
            { id: 'retail', label: 'Retail customers', count: book.shoppers.length },
          ]} />
      </PageHeader>

      {book.loadError && (
        <Callout tone="danger" title="Some of this screen did not load">{book.loadError}</Callout>
      )}

      <KpiRow label="Account summary">
        <KpiCard variant="ops" label="Business accounts" value={fmtInt(totals.accounts)}
          status={`${totals.onboarded} through every gate`} />
        <KpiCard variant="ops" label="Part-way through" value={fmtInt(totals.inFlight)}
          status="still have a gate outstanding" />
        <KpiCard variant={totals.overdue ? 'risk' : 'ops'} label="Overdue" value={fmtInt(totals.overdue)}
          status={totals.overdue ? 'a gate or a review past its date' : 'nothing past its date'} />
        <KpiCard variant="ops" label="Waiting to be decided" value={fmtInt(totals.waiting)} tone={totals.waiting ? 'warning' : undefined}
          status="companies who have applied" />
        <KpiCard variant="ops" label="Retail customers" value={fmtInt(book.shoppers.length)}
          status="people with an account here" />
      </KpiRow>

      {totals.waiting > 0 && (
        <Callout tone="warning" title={`${totals.waiting} ${totals.waiting === 1 ? 'company is' : 'companies are'} waiting on the desk`}>
          They are applications, not accounts — nobody has decided them yet, so there is nothing to onboard.
          They are decided on Onboarding, in the same queue as the sellers, because it is the same desk doing it.
          {onNavigate && (
            <div style={{ marginTop: '10px' }}>
              <Btn variant="secondary" onClick={() => onNavigate('op-onboarding')}>
                <Inbox size={14} /> Open the queue
              </Btn>
            </div>
          )}
        </Callout>
      )}

      <FilterBar ariaLabel="Search accounts"
        search={{ value: q, onChange: setQ, ariaLabel: tab === 'business' ? 'Search business accounts' : 'Search retail customers',
          placeholder: tab === 'business' ? 'Company, market, industry, applicant…' : 'Name, email, market…' }} />

      {tab === 'business' && (
        <div className="acct-chips" role="radiogroup" aria-label="Filter by status" onKeyDown={onChipKey}>
          {BANDS.map(b => (
            <button key={b.id} type="button" role="radio" data-band={b.id}
              aria-checked={band === b.id} tabIndex={band === b.id ? 0 : -1}
              className="acct-chip" onClick={() => setBand(b.id)}>
              {b.label} <span className="acct-chip__n">{fmtInt(bandCount[b.id])}</span>
            </button>
          ))}
        </div>
      )}

      <div role="tabpanel" id={`acct-panel-${tab}`} aria-labelledby={`acct-panel-${tab}-tab`}>
      {tab === 'business' ? (
        <SectionCard title="Business accounts"
          subtitle="Whoever needs something doing about them, first.">
          {band === 'waiting' ? (
            <>
              {waitingShown.length === 0 ? (
                <EmptyState message={totals.waiting && q.trim()
                  ? 'No waiting application matches that.'
                  : 'Nobody is waiting to be decided.'} />
              ) : (
                <Table headers={['Company', 'Contact', 'Email', 'Country']}>
                  {waitingShown.map(w => (
                    <tr key={w.id}>
                      <Td clamp><div style={{ fontWeight: 600 }}>{w.company || '—'}</div></Td>
                      <Td clamp>{w.contact_name || '—'}</Td>
                      <Td clamp>{w.email || '—'}</Td>
                      <Td>{w.country || '—'}</Td>
                    </tr>
                  ))}
                </Table>
              )}
              {onNavigate && totals.waiting > 0 && (
                <div style={{ padding: '16px 20px', textAlign: 'center' }}>
                  <Btn variant="secondary" onClick={() => onNavigate('op-onboarding')}>
                    <Inbox size={14} /> Open the queue
                  </Btn>
                </div>
              )}
            </>
          ) : ordered.length === 0 ? (
            <EmptyState message={q || band !== 'all' ? 'No company matches that.' : 'No business accounts yet.'} />
          ) : (
            <>
              <Table headers={['Company', 'Market', 'Terms', 'Credit', 'Onboarding', 'Where they are', 'Actions']}>
                {bizPage.rows.map(a => {
                  const mine = stepsOf(steps, a.id)
                  const p = progressOf(mine)
                  const c = book.credit.find(x => x.account_id === a.id)
                  /* The review counts as work even on an account that has
                     passed every gate — it is why the row can be both
                     onboarded and red. */
                  const late = [p.next, p.review].some(
                    x => !!x && (x.state === 'overdue' || isLate(x, TODAY)))
                  return (
                    <tr key={a.id}>
                      <Td>
                        <div style={{ fontWeight: 600 }}><span className="c-td__clamp" style={{ WebkitLineClamp: 2 }} title={a.company}>{a.company}</span></div>
                        <div style={{ color: 'var(--slate-600)' }}>
                          {a.id} · {a.segment}{a.industry ? ` · ${a.industry}` : ''}
                        </div>
                      </Td>
                      <Td nowrap>
                        {a.market}
                        {risk.has(a.id) && (
                          <div style={{ marginTop: '3px' }}>
                            <StatusBadge tone={bandTone(risk.get(a.id)!.band)}>
                              {ACCOUNT_RISK_LABEL[risk.get(a.id)!.band]}
                            </StatusBadge>
                          </div>
                        )}
                      </Td>
                      <Td nowrap>{a.terms}</Td>
                      <Td kind="status">
                        {c ? (
                          <>
                            <StatusPill status={c.band} />
                            {c.limit_granted != null && (
                              <div style={{ color: 'var(--slate-600)', marginTop: '2px' }}>
                                {fmtIn(c.limit_granted, c.currency)}
                              </div>
                            )}
                          </>
                        ) : (
                          <span style={{ color: 'var(--danger)', fontWeight: 600 }}>
                            No assessment
                          </span>
                        )}
                      </Td>
                      <Td nowrap>
                        <Bar done={p.done} of={p.of}
                             late={!!p.next && (p.next.state === 'overdue' || isLate(p.next, TODAY))} />
                      </Td>
                      <Td clamp>
                        <span style={{ color: late ? 'var(--danger)' : undefined, fontWeight: late ? 600 : 400 }}>
                          {whereTheyAre(p, TODAY)}
                        </span>
                      </Td>
                      <Td>
                        <RowActions label={a.company} actions={[
                          { id: 'journey', label: openId === a.id ? 'Hide' : 'Journey', onClick: () => setOpenId(openId === a.id ? null : a.id) },
                          hasUnits && { id: 'units', label: 'Units', variant: 'secondary', srOnly: a.company, onClick: () => setUnitsOf(a) },
                        ]} />
                      </Td>
                    </tr>
                  )
                })}
              </Table>
              <Pager page={bizPage} noun="accounts" />
            </>
          )}
        </SectionCard>
      ) : (
        <SectionCard title="Retail customers" subtitle="People who shop here, and what they are worth to us.">
          {shoppers.length === 0 ? (
            <EmptyState message={q ? 'Nobody matches that.' : 'No retail customers yet.'} />
          ) : (
            <>
              <Table headers={['Customer', 'Where', 'Risk', 'Tier', 'Points', 'With us since']}>
                {retailPage.rows.map(s => (
                  <tr key={s.id}>
                    <Td>
                      <div style={{ fontWeight: 600 }}><span className="c-td__clamp" style={{ WebkitLineClamp: 2 }} title={s.name}>{s.name}</span></div>
                      {s.email && (
                        <div style={{ color: 'var(--slate-600)' }}>
                          <MaskedValue value={s.email} cls="pi"
                            subject={{ kind: 'shopper', id: s.user_id, label: s.name }}
                            field={{ table: 'consumer_profile', column: 'email', label: 'the email' }} />
                        </div>
                      )}
                    </Td>
                    <Td clamp>{shopperLine(s)}</Td>
                    <Td kind="status">
                      {s.user_id && shopperRisk.has(s.user_id) ? (
                        <StatusBadge tone={bandTone(shopperRisk.get(s.user_id)!.band)}>
                          {ACCOUNT_RISK_LABEL[shopperRisk.get(s.user_id)!.band]}
                        </StatusBadge>
                      ) : <span className="c-sub">Not scored</span>}
                    </Td>
                    <Td kind="status">{s.tier ?? '—'}</Td>
                    <Td kind="num">{s.points ? fmtInt(s.points) : '—'}</Td>
                    <Td kind="date">{s.joined ?? '—'}</Td>
                  </tr>
                ))}
              </Table>
              <Pager page={retailPage} noun="customers" />
            </>
          )}
        </SectionCard>
      )}
      </div>

      {open && (
        <Journey account={open} steps={stepsOf(steps, open.id)} />
      )}
      {unitsOf && <OperatorUnitsDrawer account={unitsOf} onClose={() => setUnitsOf(null)} />}
    </div>
  )
}

/* How far along, at a glance. A fraction is exact and unreadable at a hundred
   rows; a bar is readable and imprecise. Both, so neither has to be. */
function Bar({ done, of, late }: { done: number; of: number; late: boolean }) {
  if (of === 0) return <span style={{ color: 'var(--danger)' }}>none</span>
  return (
    <div style={{ display: 'flex', alignItems: 'center', gap: '8px', minWidth: '92px' }}>
      <div style={{ flex: 1, height: '6px', borderRadius: 'var(--radius)', background: 'var(--bg-alt)', overflow: 'hidden' }}>
        <div style={{
          width: `${Math.round(done / of * 100)}%`, height: '100%',
          background: late ? 'var(--danger)' : done === of ? 'var(--success)' : 'var(--brand-accent)',
        }} />
      </div>
      <span style={{ color: 'var(--slate-600)', whiteSpace: 'nowrap', fontVariantNumeric: 'tabular-nums' }}>
        {done}/{of}
      </span>
    </div>
  )
}

/* The six steps, in order, with who did each and when — the rail sellers have
   had since the beginning and companies never got. */
function Journey({ account, steps }: { account: Account; steps: Step[] }) {
  return (
    <SectionCard title={`${account.company} — onboarding`}
      subtitle={`${account.id} · ${account.legal_name ?? account.company} · ${account.market} · ${account.terms}`}>
      {steps.length === 0 ? (
        <EmptyState message="This account has no onboarding record at all." />
      ) : (
        <div style={{ padding: '16px 20px', display: 'flex', flexDirection: 'column', gap: '2px' }}>
          {steps.map((s, i) => {
            const done = s.state === 'done' || s.state === 'waived'
            const late = s.state === 'overdue' || isLate(s, TODAY)
            const tone = done ? 'var(--success)' : late ? 'var(--danger)' : 'var(--warning)'
            return (
              <div key={s.id} style={{ display: 'flex', gap: '12px' }}>
                <div style={{ display: 'flex', flexDirection: 'column', alignItems: 'center', flexShrink: 0 }}>
                  <div style={{
                    width: '22px', height: '22px', borderRadius: '50%', background: tone,
                    color: 'white', display: 'flex', alignItems: 'center', justifyContent: 'center',
                  }}>
                    {done ? <Check size={12} /> : late ? <AlertTriangle size={12} /> : <Clock size={12} />}
                  </div>
                  {i < steps.length - 1 && (
                    <div style={{ width: '2px', flex: 1, minHeight: '26px', background: 'var(--border-light)' }} />
                  )}
                </div>
                <div style={{ paddingBottom: '16px', minWidth: 0 }}>
                  <div style={{ display: 'flex', gap: '8px', alignItems: 'baseline', flexWrap: 'wrap' }}>
                    <span style={{ fontWeight: 700, fontSize: 'var(--text-sm)' }}>{s.name}</span>
                    <span style={{ fontSize: 'var(--text-xs)', color: late ? 'var(--danger)' : 'var(--text-tertiary)' }}>
                      {done
                        ? `${s.done_on ?? ''}${s.done_by ? ` · ${s.done_by}` : ''}`
                        : late
                          ? `overdue since ${s.due_on}`
                          : s.due_on ? `due ${s.due_on}` : 'no date set'}
                    </span>
                  </div>
                  <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-secondary)', lineHeight: 1.55, marginTop: '2px' }}>
                    {s.detail}
                  </div>
                </div>
              </div>
            )
          })}
        </div>
      )}
    </SectionCard>
  )
}
