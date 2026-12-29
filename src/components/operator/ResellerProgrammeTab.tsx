/* Operator › Partners › Reseller programme (spec 35): the resellers, their
   application steps, every assignment (Assign and End, each with a note) and
   the attribution dispute queue with its decision drawer. Before the
   migration it says it couldn't load. */
import { useCallback, useEffect, useState } from 'react'
import {
  SectionCard, Table, Td, EmptyState, RowActions, Btn, FormField, TextInput, TextArea, Select, fmtUsd, fmtDate, toast,
} from './shared'
import { Tabs } from '../ui/Tabs'
import { PageLoading } from '../ui/PageLoading'
import { StatusBadge } from '../ui/StatusBadge'
import { Drawer } from '../ui/Drawer'
import { ConfirmDialog } from '../ui/ConfirmDialog'
import { Callout } from '../OnboardingJourney'
import {
  activateRole, assignCustomer, decideDispute, decideStep, endCustomer, endRole, loadOperatorCustomers,
  loadOperatorDisputes, loadPayoutPlans, loadProgramme, loadRoleSteps, proposeResellerPlan, suspendRole,
} from '../../lib/resellerRepo'
import type { OperatorCustomer, OperatorDispute, OperatorStep, PayoutPlan, ProgrammeRow } from '../../lib/resellerRepo'

type Sub = 'resellers' | 'applications' | 'customers' | 'disputes'
const TONE: Record<string, 'success' | 'warning' | 'danger' | 'info' | 'neutral'> = {
  active: 'success', applied: 'info', suspended: 'warning', ended: 'neutral', lapsed: 'neutral',
  open: 'warning', upheld: 'success', rejected: 'danger', pending: 'neutral', submitted: 'info', cleared: 'success', waived: 'success',
}

type NoteAsk = { title: string; label: string; confirm: string; danger?: boolean; run: (note: string) => Promise<{ ok: boolean; reason?: string }> }

export function ResellerProgrammeTab() {
  const [sub, setSub] = useState<Sub>('resellers')
  const [rows, setRows] = useState<ProgrammeRow[] | null | undefined>(undefined)
  const [steps, setSteps] = useState<OperatorStep[] | null>(null)
  const [customers, setCustomers] = useState<OperatorCustomer[] | null>(null)
  const [disputes, setDisputes] = useState<OperatorDispute[] | null>(null)
  const [ask, setAsk] = useState<NoteAsk | null>(null)
  const [assigning, setAssigning] = useState(false)
  const [deciding, setDeciding] = useState<OperatorDispute | null>(null)
  const [activating, setActivating] = useState<ProgrammeRow | null>(null)
  /* Review I2: the operator proposes the payout plan (spec 35 section 4); the reseller accepts it. */
  const [proposing, setProposing] = useState<ProgrammeRow | null>(null)

  const reload = useCallback(async () => {
    const [p, s, c, d] = await Promise.all([loadProgramme(), loadRoleSteps(), loadOperatorCustomers(), loadOperatorDisputes()])
    setRows(p); setSteps(s); setCustomers(c); setDisputes(d)
  }, [])
  useEffect(() => { void reload() }, [reload])

  if (rows === undefined) return <PageLoading />
  if (rows === null) {
    return <Callout tone="warning" title="Couldn't load the reseller programme">The programme is not on this database yet, or the request was refused.</Callout>
  }
  const name = (roleId: string) => rows.find(r => r.role_id === roleId)?.partner ?? roleId
  const done = async (r: { ok: boolean; reason?: string }, msg: string) => {
    if (r.ok) { toast(msg); await reload() } else toast(r.reason ?? 'Refused', 'error')
  }

  return (
    <div className="c-stack">
      <Tabs ariaLabel="Reseller programme" value={sub} onChange={v => setSub(v as Sub)} tabs={[
        { id: 'resellers', label: 'Resellers', count: rows.length },
        { id: 'applications', label: 'Applications', count: steps?.filter(s => s.status === 'pending' || s.status === 'submitted').length },
        { id: 'customers', label: 'Customers', count: customers?.filter(c => c.state === 'active').length },
        { id: 'disputes', label: 'Disputes', count: disputes?.filter(d => d.state === 'open').length },
      ]} />

      {sub === 'resellers' && (
        <SectionCard title="Resellers" subtitle="The marketplace pays each reseller out of its own commission; the seller's figures never change">
          {rows.length === 0 ? <EmptyState message="No partner holds the reseller role yet" /> : (
            <Table headers={['Reseller', 'State', 'Plan', { label: 'Customers', align: 'right' }, { label: '12-month sales', align: 'right' }, { label: 'Payable', align: 'right' }, 'Actions']}>
              {rows.map(r => (
                <tr key={r.role_id}>
                  <Td kind="text">{r.partner}<div className="c-sub">{r.partner_id}</div></Td>
                  <Td kind="status"><StatusBadge tone={TONE[r.state] ?? 'neutral'}>{r.state}</StatusBadge></Td>
                  <Td kind="id">{r.plan_id ?? '—'}</Td>
                  <Td kind="num">{r.customers}</Td>
                  <Td kind="num">{fmtUsd(r.value_12m)}</Td>
                  <Td kind="num">{fmtUsd(r.payable)}</Td>
                  <Td><RowActions label={r.partner} actions={[
                    ...(r.state !== 'ended' ? [{ id: 'propose', label: 'Propose plan', variant: 'secondary' as const, onClick: () => setProposing(r) }] : []),
                    ...(r.state === 'applied' || r.state === 'suspended'
                      ? [{ id: 'activate', label: r.state === 'suspended' ? 'Reinstate' : 'Activate', variant: 'primary' as const, onClick: () => setActivating(r) }] : []),
                    ...(r.state === 'active' ? [{ id: 'suspend', label: 'Suspend', variant: 'secondary' as const, onClick: () => setAsk({
                      title: `Suspend ${r.partner}?`, label: 'Reason', confirm: 'Suspend', danger: true,
                      run: n => suspendRole(r.role_id, n) }) }] : []),
                    ...(r.state !== 'ended' ? [{ id: 'end', label: 'End', variant: 'secondary' as const, onClick: () => setAsk({
                      title: `End ${r.partner}'s reseller role?`, label: 'Reason', confirm: 'End role', danger: true,
                      run: n => endRole(r.role_id, n) }) }] : []),
                  ]} /></Td>
                </tr>
              ))}
            </Table>
          )}
        </SectionCard>
      )}

      {sub === 'applications' && (
        <SectionCard title="Applications" subtitle="Each step is decided as a gate is: cleared, waived with a reason, or returned">
          {steps === null ? <Callout tone="warning" title="Couldn't load the steps">Try again later.</Callout>
            : steps.length === 0 ? <EmptyState message="No reseller steps" /> : (
              <Table headers={['Reseller', 'Step', 'Who acts', 'State', 'Actions']}>
                {steps.map(s => (
                  <tr key={s.id}>
                    <Td kind="text">{name(s.role_id)}</Td>
                    <Td kind="text">{s.name}{s.note && <div className="c-sub">{s.note}</div>}{s.first_by && <div className="c-sub">First approval: {s.first_by}</div>}</Td>
                    <Td kind="text">{s.owner === 'applicant' ? 'The reseller' : 'The marketplace'}</Td>
                    <Td kind="status"><StatusBadge tone={TONE[s.status] ?? 'neutral'}>{s.status}</StatusBadge></Td>
                    <Td>{s.status === 'cleared' || s.status === 'waived' ? null : (
                      <RowActions label={`${name(s.role_id)} ${s.name}`} actions={[
                        { id: 'clear', label: 'Clear', variant: 'primary', onClick: async () => done(await decideStep(s.id, 'clear', ''), 'Step cleared') },
                        { id: 'return', label: 'Return', variant: 'secondary', onClick: () => setAsk({
                          title: `Return ${s.name}`, label: 'What is missing', confirm: 'Return', run: n => decideStep(s.id, 'return', n) }) },
                        ...(s.waivable ? [{ id: 'waive', label: 'Waive', variant: 'secondary' as const, onClick: () => setAsk({
                          title: `Waive ${s.name}`, label: 'Why it is waived', confirm: 'Waive', run: n => decideStep(s.id, 'waive', n) }) }] : []),
                      ]} />
                    )}</Td>
                  </tr>
                ))}
              </Table>
            )}
        </SectionCard>
      )}

      {sub === 'customers' && (
        <SectionCard title="Customers" subtitle="One active assignment per customer. Assign a business a reseller brought offline."
          action={<Btn variant="primary" size="sm" onClick={() => setAssigning(true)}>Assign a business</Btn>}>
          {customers === null ? <Callout tone="warning" title="Couldn't load the assignments">Try again later.</Callout>
            : customers.length === 0 ? <EmptyState message="No customer is assigned to a reseller" /> : (
              <Table headers={['Customer', 'Reseller', 'Basis', 'Since', 'Ends on', 'State', 'Actions']}>
                {customers.map(c => (
                  <tr key={c.id}>
                    <Td kind="text">{c.customer}{c.note && <div className="c-sub">{c.note}</div>}</Td>
                    <Td kind="text">{c.reseller}</Td>
                    <Td kind="text">{c.basis === 'operator' ? 'Assigned' : 'Referral link'}</Td>
                    <Td kind="date">{fmtDate(c.starts_on)}</Td>
                    <Td kind="date">{fmtDate(c.ends_on)}</Td>
                    <Td kind="status"><StatusBadge tone={TONE[c.state] ?? 'neutral'}>{c.state}</StatusBadge></Td>
                    <Td>{c.state === 'ended' ? null : <RowActions label={c.customer} actions={[{ id: 'end', label: 'End', variant: 'secondary', onClick: () => setAsk({
                      title: `End ${c.customer}'s assignment to ${c.reseller}?`, label: 'Note', confirm: 'End assignment', danger: true,
                      run: n => endCustomer(c.id, n) }) }]} />}</Td>
                  </tr>
                ))}
              </Table>
            )}
        </SectionCard>
      )}

      {sub === 'disputes' && (
        <SectionCard title="Attribution disputes" subtitle="Sellers are not parties: their figures never change">
          {disputes === null ? <Callout tone="warning" title="Couldn't load the disputes">Try again later.</Callout>
            : disputes.length === 0 ? <EmptyState message="No disputes" /> : (
              <Table headers={['Customer', 'Claimant', 'Holder', 'Orders', 'Raised', 'State', 'Actions']}>
                {disputes.map(d => (
                  <tr key={d.id}>
                    <Td kind="text">{d.customer}</Td>
                    <Td kind="text">{d.claimant}</Td>
                    <Td kind="text">{d.holder ?? '—'}</Td>
                    <Td kind="text">{d.order_refs.join(', ') || '—'}</Td>
                    <Td kind="date">{fmtDate(d.raised_at)}</Td>
                    <Td kind="status"><StatusBadge tone={TONE[d.state] ?? 'neutral'}>{d.state}</StatusBadge></Td>
                    <Td><RowActions label={d.customer} actions={[{ id: 'open', label: d.state === 'open' ? 'Decide' : 'Open', variant: 'secondary', onClick: () => setDeciding(d) }]} /></Td>
                  </tr>
                ))}
              </Table>
            )}
        </SectionCard>
      )}

      {ask && <NoteDrawer ask={ask} onClose={() => setAsk(null)} onDone={async () => { setAsk(null); await reload() }} />}
      {assigning && <AssignDrawer resellers={rows.filter(r => r.state === 'active')} onClose={() => setAssigning(false)}
        onDone={async () => { setAssigning(false); await reload() }} />}
      {proposing && <ProposeDrawer reseller={proposing} onClose={() => setProposing(null)}
        onDone={async () => { setProposing(null); await reload() }} />}
      {deciding && <DecideDrawer dispute={deciding} onClose={() => setDeciding(null)} onDone={async () => { setDeciding(null); await reload() }} />}
      <ConfirmDialog open={activating !== null} onClose={() => setActivating(null)}
        title={`Activate ${activating?.partner ?? ''}?`} confirmLabel="Activate"
        message="Refused until every step is cleared or waived and an all-categories reseller plan is accepted."
        onConfirm={async () => { if (activating) await done(await activateRole(activating.role_id), 'Reseller activated') }} />
    </div>
  )
}

function NoteDrawer({ ask, onClose, onDone }: { ask: NoteAsk; onClose: () => void; onDone: () => void }) {
  const [note, setNote] = useState('')
  const [err, setErr] = useState<string | null>(null)
  return (
    <Drawer open onClose={onClose} title={ask.title}
      footer={<Btn variant={ask.danger ? 'danger' : 'primary'} disabled={note.trim() === ''} onClick={async () => {
        const r = await ask.run(note.trim())
        if (r.ok) { toast('Done'); onDone() } else setErr(r.reason ?? 'Refused')
      }}>{ask.confirm}</Btn>}>
      <div className="c-stack">
        {err && <Callout tone="danger" title="Not done">{err}</Callout>}
        <FormField label={ask.label} required><TextArea aria-label={ask.label} value={note} onChange={e => setNote(e.target.value)} /></FormField>
      </div>
    </Drawer>
  )
}

function ProposeDrawer({ reseller, onClose, onDone }: { reseller: ProgrammeRow; onClose: () => void; onDone: () => void }) {
  const [plans, setPlans] = useState<PayoutPlan[] | null | undefined>(undefined)
  const [plan, setPlan] = useState('')
  const [note, setNote] = useState('')
  const [err, setErr] = useState<string | null>(null)
  useEffect(() => {
    let live = true
    void loadPayoutPlans().then(p => {
      if (!live) return
      setPlans(p)
      setPlan(p?.find(x => x.category_id === null)?.id ?? p?.[0]?.id ?? '')
    })
    return () => { live = false }
  }, [])
  const chosen = plans?.find(p => p.id === plan)
  return (
    <Drawer open onClose={onClose} title={`Propose a plan to ${reseller.partner}`}
      description="The reseller accepts it on its Reseller programme screen. An all-categories plan is needed before the role can be activated."
      footer={<Btn variant="primary" disabled={!chosen} onClick={async () => {
        if (!chosen) return
        const r = await proposeResellerPlan(reseller.partner_id, chosen.category_id, chosen.id, note.trim())
        if (r.ok) { toast('Plan proposed'); onDone() } else setErr(r.reason)
      }}>Propose</Btn>}>
      <div className="c-stack">
        {err && <Callout tone="danger" title="Not proposed">{err}</Callout>}
        {plans === undefined ? <PageLoading /> : plans === null || plans.length === 0
          ? <Callout tone="warning" title="No payout plan to offer">Add one on Commission plans (kind Payout) first.</Callout>
          : (
            <>
              <FormField label="Payout plan" required hint={chosen ? `For ${chosen.category_id ?? 'all categories'} · ${chosen.recurring_months ?? 12} recurring months` : undefined}>
                <Select aria-label="Payout plan" value={plan} onChange={e => setPlan(e.target.value)}>
                  {plans.map(p => <option key={p.id} value={p.id}>{p.name} ({p.category_id ?? 'all categories'})</option>)}
                </Select>
              </FormField>
              <FormField label="Note (optional)">
                <TextArea aria-label="Note (optional)" value={note} onChange={e => setNote(e.target.value)} />
              </FormField>
            </>
          )}
      </div>
    </Drawer>
  )
}

function AssignDrawer({ resellers, onClose, onDone }: { resellers: ProgrammeRow[]; onClose: () => void; onDone: () => void }) {
  const [reseller, setReseller] = useState(resellers[0]?.partner_id ?? '')
  const [account, setAccount] = useState('')
  const [note, setNote] = useState('')
  const [err, setErr] = useState<string | null>(null)
  return (
    <Drawer open onClose={onClose} title="Assign a business to a reseller" description="For a customer the reseller brought offline. The note is audited."
      footer={<Btn variant="primary" disabled={!reseller || !account.trim() || !note.trim()} onClick={async () => {
        const r = await assignCustomer(reseller, account.trim(), note.trim())
        if (r.ok) { toast('Assigned'); onDone() } else setErr(r.reason)
      }}>Assign</Btn>}>
      <div className="c-stack">
        {err && <Callout tone="danger" title="Not assigned">{err}</Callout>}
        <FormField label="Reseller" required>
          <Select aria-label="Reseller" value={reseller} onChange={e => setReseller(e.target.value)}>
            {resellers.map(r => <option key={r.partner_id} value={r.partner_id}>{r.partner}</option>)}
          </Select>
        </FormField>
        <FormField label="Business account" required hint="The account id, for example ENT-1001">
          <TextInput aria-label="Business account" value={account} onChange={e => setAccount(e.target.value)} />
        </FormField>
        <FormField label="Note" required><TextArea aria-label="Note" value={note} onChange={e => setNote(e.target.value)} /></FormField>
      </div>
    </Drawer>
  )
}

function DecideDrawer({ dispute, onClose, onDone }: { dispute: OperatorDispute; onClose: () => void; onDone: () => void }) {
  const [note, setNote] = useState('')
  const [err, setErr] = useState<string | null>(null)
  const open = dispute.state === 'open'
  const decide = async (outcome: 'upheld' | 'rejected') => {
    const r = await decideDispute(dispute.id, outcome, note.trim())
    if (r.ok) { toast(outcome === 'upheld' ? 'Dispute upheld' : 'Dispute rejected'); onDone() } else setErr(r.reason)
  }
  return (
    <Drawer open onClose={onClose} title={`Dispute about ${dispute.customer}`}
      description={`${dispute.claimant} claims the customer ${dispute.holder ?? 'nobody'} holds.`}
      footer={open ? (
        <>
          <Btn variant="secondary" disabled={!note.trim()} onClick={() => { void decide('rejected') }}>Reject</Btn>
          <Btn variant="primary" disabled={!note.trim()} onClick={() => { void decide('upheld') }}>Uphold</Btn>
        </>
      ) : undefined}>
      <div className="c-stack">
        {err && <Callout tone="danger" title="Not decided">{err}</Callout>}
        <SectionCard title="The claim">
          <p>{dispute.reason}</p>
          {dispute.evidence_note && <p className="c-sub">{dispute.evidence_note}</p>}
          <p>Orders: {dispute.order_refs.join(', ') || 'none named'}</p>
        </SectionCard>
        <SectionCard title="Referrals">
          {dispute.history.referrals.length === 0 ? <EmptyState message="None" /> : (
            <Table headers={['Reseller', 'State', 'First seen', 'Expires']}>
              {dispute.history.referrals.map((r, i) => (
                <tr key={i}><Td kind="text">{r.reseller}</Td><Td kind="text">{r.state}</Td>
                  <Td kind="date">{fmtDate(r.first_seen)}</Td><Td kind="date">{fmtDate(r.expires)}</Td></tr>
              ))}
            </Table>
          )}
        </SectionCard>
        <SectionCard title="Assignments">
          {dispute.history.assignments.length === 0 ? <EmptyState message="None" /> : (
            <Table headers={['Reseller', 'Basis', 'Since', 'Ends on', 'Ended']}>
              {dispute.history.assignments.map((a, i) => (
                <tr key={i}><Td kind="text">{a.reseller}</Td><Td kind="text">{a.basis}</Td>
                  <Td kind="date">{fmtDate(a.starts_on)}</Td><Td kind="date">{fmtDate(a.ends_on)}</Td><Td kind="text">{a.ended ?? '—'}</Td></tr>
              ))}
            </Table>
          )}
        </SectionCard>
        {open ? (
          <FormField label="Decision note" required hint="Upheld: the holder's commission on the named orders is clawed back and the claimant is paid. Rejected: nothing moves.">
            <TextArea aria-label="Decision note" value={note} onChange={e => setNote(e.target.value)} />
          </FormField>
        ) : <Callout tone="info" title={`Decided: ${dispute.state}`}>{dispute.decision_note}</Callout>}
      </div>
    </Drawer>
  )
}
