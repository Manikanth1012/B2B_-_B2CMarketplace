/**
 * Account › Plans (spec 36): the buyer's device plans, as their financier
 * reports them. A mirror, not our ledger: every figure says whose it is.
 * Changes to a plan are the financier's to make, so this page links to them.
 */
import { useEffect, useState } from 'react'
import { SectionCard, EmptyState, Table, Td, TableRow, Btn, fmtDate, fmtDateTime, toast } from '../operator/shared'
import { StatusBadge } from '../ui/StatusBadge'
import { KpiCard, KpiRow } from '../ui/KpiCard'
import { Drawer } from '../ui/Drawer'
import { Tabs } from '../ui/Tabs'
import { Callout } from '../OnboardingJourney'
import { Fact } from '../enterprise/teamPieces'
import { PageLoading } from '../ui/PageLoading'
import { planStatus, applicationStatus, arrearsText, reportedLine, referralText, financierLink } from '../../lib/financing'
import { loadMyPlans, requestPayoff, acceptOffer, cancelApplication } from '../../lib/financingRepo'
import type { PlanBook, FinancingPlan, FinancingApplication } from '../../lib/financingRepo'

const money = (n: number | null | undefined, cur: string) =>
  n == null ? '—' : `${cur} ${Number(n).toLocaleString(undefined, { minimumFractionDigits: 2, maximumFractionDigits: 2 })}`

export function FinancingPlans({ load = loadMyPlans, accept = acceptOffer, cancel = cancelApplication }: {
  load?: () => Promise<PlanBook>
  accept?: typeof acceptOffer
  cancel?: typeof cancelApplication
}) {
  const [book, setBook] = useState<PlanBook | null>(null)
  const [open, setOpen] = useState<string | null>(null)
  const [tab, setTab] = useState('schedule')
  const [busy, setBusy] = useState(false)

  const refresh = () => load().then(setBook)
  useEffect(() => { void refresh() }, []) // eslint-disable-line react-hooks/exhaustive-deps

  if (!book) return <PageLoading label="Loading your device plans…" />
  if (!book.available) {
    return (
      <SectionCard title="Device plans">
        <EmptyState message="Device plans are not set up on this site yet." />
      </SectionCard>
    )
  }

  const providerOf = (p: { provider_id: string }) => book.providers.find(x => x.id === p.provider_id)
  const name = (p: { provider_id: string }) => providerOf(p)?.name ?? p.provider_id
  /* The plan's own page if the financier sent one, else the provider's; either
     only on the provider's own host (spec 38 part 9). */
  const manageLink = (p: FinancingPlan) =>
    financierLink(p.manage_url, providerOf(p)) ?? financierLink(providerOf(p)?.manage_url, providerOf(p))
  const openApps = book.open ?? []

  const acceptApp = async (a: FinancingApplication) => {
    setBusy(true)
    const r = await accept(a.id)
    setBusy(false)
    if (!r.ok) { toast(r.reason, 'error'); return }
    toast(`Accepted: your plan with ${name(a)} starts when the device is delivered`)
    await refresh()
  }
  const cancelApp = async (a: FinancingApplication) => {
    setBusy(true)
    const r = await cancel(a.attempt_id)
    setBusy(false)
    if (!r.ok) { toast(r.reason, 'error'); return }
    toast('Application cancelled. Nothing was charged.')
    await refresh()
  }
  const plan = book.plans.find(p => p.id === open) ?? null
  const schedule = plan ? book.instalments.filter(i => i.plan_id === plan.id) : []

  const payoff = async (p: FinancingPlan) => {
    setBusy(true)
    const r = await requestPayoff(p.id)
    setBusy(false)
    if (!r.ok) { toast(r.reason, 'error'); return }
    toast(r.amount != null ? `${name(p)} quotes ${money(r.amount, p.currency)} to pay off, valid until ${fmtDate(r.validUntil)}` : `${name(p)} will send the figure shortly`, 'info')
    await refresh()
  }

  return (
    <div className="c-stack">
      {openApps.length > 0 && (
        <SectionCard title="Applications" subtitle="Waiting on the financier, or approved with an offer to accept.">
          <div className="c-stack">
            {openApps.map(a => {
              const st = applicationStatus(a.state)
              const offer = (a.offer ?? {}) as { monthly?: number; apr?: number; total_payable?: number }
              return (
                <div key={a.id} className="c-stack">
                  <div className="c-flex c-gap-2">
                    <StatusBadge tone={st.tone}>{st.label}</StatusBadge>
                    <span className="c-text-sm">{name(a)} · {money(a.amount, a.currency)} over {a.term_months} months</span>
                  </div>
                  {a.state === 'referred' && <Callout tone="info">{referralText(name(a), fmtDateTime(a.hold_until))}</Callout>}
                  {a.state === 'approved' && (
                    <Callout tone="success" title={`${name(a)} approved your plan`}>
                      {money(Number(offer.monthly ?? 0), a.currency)} a month, APR (nominal) {Number(offer.apr ?? 0).toFixed(1)}%, total payable {money(Number(offer.total_payable ?? a.amount), a.currency)}.
                      {a.offer_expires_at ? ` The offer is valid until ${fmtDateTime(a.offer_expires_at)}.` : ''}
                    </Callout>
                  )}
                  <div className="c-flex c-gap-2">
                    {a.state === 'approved' && <Btn loading={busy} onClick={() => void acceptApp(a)}>Accept {name(a)}&rsquo;s offer</Btn>}
                    <Btn variant="secondary" disabled={busy} onClick={() => void cancelApp(a)}>Cancel the application</Btn>
                  </div>
                </div>
              )
            })}
          </div>
        </SectionCard>
      )}
      <SectionCard title="Device plans" subtitle="Plans you pay monthly to a financier. The financier is the lender; Aventa is paid by the financier.">
        {book.error && <Callout tone="warning">{book.error}</Callout>}
        {book.plans.length === 0 ? <EmptyState message="You have no device plans." /> : (
          <Table headers={['Device order', 'Financier', 'Term', { label: 'Monthly', align: 'right' }, 'Status', 'Next payment']}>
            {book.plans.map(p => {
              const s = planStatus(p.state)
              return (
                <TableRow key={p.id} onClick={() => { setOpen(p.id); setTab('schedule') }}>
                  <Td kind="id">{p.order_refs.join(', ') || p.id}</Td>
                  <Td kind="text">{name(p)}{providerOf(p)?.kind === 'sandbox' ? ' (sandbox)' : ''}</Td>
                  <Td kind="text">{p.term_months} months</Td>
                  <Td kind="num">{money(p.monthly_amount, p.currency)}</Td>
                  <Td kind="status"><StatusBadge tone={s.tone}>{s.label}</StatusBadge></Td>
                  <Td kind="date">{p.next_due_on ? `${fmtDate(p.next_due_on)} · ${money(p.next_due_amount, p.currency)}` : '—'}</Td>
                </TableRow>
              )
            })}
          </Table>
        )}
      </SectionCard>

      <Drawer open={!!plan} onClose={() => setOpen(null)} title={plan ? `Plan with ${name(plan)}` : ''}
        description={plan ? reportedLine(name(plan), plan.reported_at ? fmtDateTime(plan.reported_at) : null) : undefined}
        footer={plan && (
          <div className="c-flex c-gap-2">
            {(plan.state === 'active' || plan.state === 'in_arrears') && (
              <Btn variant="secondary" loading={busy} onClick={() => void payoff(plan)}>Pay off early</Btn>
            )}
            {manageLink(plan) && (
              <a className="c-btn c-btn--secondary" href={manageLink(plan) ?? undefined} target="_blank" rel="noopener noreferrer">Manage with {name(plan)}</a>
            )}
          </div>
        )}>
        {plan && (
          <div className="c-stack">
            {providerOf(plan)?.kind === 'sandbox' && <StatusBadge tone="warning">Sandbox: simulated financier</StatusBadge>}
            {plan.state === 'in_arrears' && plan.arrears_amount != null && (
              <Callout tone="warning" title="Missed payment">
                {arrearsText(name(plan), money(plan.arrears_amount, plan.currency), fmtDate(plan.arrears_due_on))}
              </Callout>
            )}
            {plan.payoff_amount != null && (
              <Callout tone="info" title="Pay-off quote">
                {name(plan)} quotes {money(plan.payoff_amount, plan.currency)} to pay off, valid until {fmtDate(plan.payoff_valid_until)}. Pay {name(plan)} to settle; the plan closes when they say so.
                {manageLink(plan) && <> <a href={manageLink(plan) ?? undefined} target="_blank" rel="noopener noreferrer">Pay {name(plan)}</a></>}
              </Callout>
            )}
            <KpiRow>
              <KpiCard label="Paid so far" value={money(plan.paid_to_date, plan.currency)} />
              <KpiCard label="Left to pay" value={money(plan.outstanding, plan.currency)} />
              <KpiCard label="Next payment" value={money(plan.next_due_amount, plan.currency)} context={plan.next_due_on ? fmtDate(plan.next_due_on) : 'None due'} />
            </KpiRow>
            <Tabs ariaLabel="Plan" value={tab} onChange={setTab}
              tabs={[{ id: 'schedule', label: 'Schedule', count: schedule.length }, { id: 'facts', label: 'Facts' }]} />
            {tab === 'schedule' && (schedule.length === 0
              ? <EmptyState message="The schedule starts when your device is delivered." />
              : (
                <Table headers={['#', 'Due', { label: 'Amount', align: 'right' }, 'State']}>
                  {schedule.map(i => (
                    <tr key={i.seq}>
                      <Td kind="num">{i.seq}</Td>
                      <Td kind="date">{fmtDate(i.due_on)}</Td>
                      <Td kind="num">{money(i.amount, plan.currency)}</Td>
                      <Td kind="status"><StatusBadge tone={i.state === 'paid' ? 'success' : i.state === 'missed' ? 'warning' : 'neutral'}>{i.state}</StatusBadge></Td>
                    </tr>
                  ))}
                </Table>
              ))}
            {tab === 'facts' && (
              <div className="c-stack">
                <Fact label="APR (nominal)" value={`${plan.apr_pct.toFixed(1)}%`} />
                <Fact label="Total payable" value={money(plan.total_payable, plan.currency)} />
                <Fact label="Price" value={money(plan.principal, plan.currency)} />
                <Fact label="Cooling-off ends" value={plan.cooling_off_ends ? fmtDate(plan.cooling_off_ends) : 'From delivery'} />
                <Fact label="Order" value={plan.order_refs.join(', ')} />
                <Fact label="Lender" value={name(plan)} />
              </div>
            )}
          </div>
        )}
      </Drawer>
    </div>
  )
}
