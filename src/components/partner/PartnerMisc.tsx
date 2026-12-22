import { useState, useEffect, useCallback } from 'react'
import { Pager, usePaging } from '../Pager'
import {
  SectionCard, Table, Td, StatusPill, Btn, toast, fmtDate,
  Modal, FormField, TextInput, Select, ConfirmDialog, PageHeader, RowActions,
} from '../operator/shared'
import { Callout } from '../OnboardingJourney'
import { Spinner } from '../ui/Spinner'
import { KnowledgeBase } from '../KnowledgeBase'
import { loadPartnerDetail } from '../../lib/partnerRepo'
import { orderedHistory, type LifecycleEvent } from '../../lib/partnerLifecycle'
import { loadMyDetails, inviteColleague, removeColleague, restoreColleague } from '../../lib/partnerDetailsRepo'
import {
  ROLE_LABEL, ROLE_SCOPE, securityGaps, validateInvite, canRemove, blankInvite,
} from '../../lib/partnerDetails'
import type { PartnerUser, InviteDraft } from '../../lib/partnerDetails'

/* The roster is the same rows My details reads. It used to be three names in a
   TypeScript array, which meant this page and that one could disagree about who
   works here — and once they do, neither is worth reading. */
export function PartnerTeam({ partnerId }: { partnerId: string }) {
  const [team, setTeam] = useState<PartnerUser[] | null>(null)
  const [me, setMe] = useState<PartnerUser | null>(null)
  /* "Invite a colleague" raised an informational toast saying invitations are
     sent by the marketplace desk. The desk does not send them; nothing did. */
  const [inviting, setInviting] = useState<InviteDraft | null>(null)
  const [viewing, setViewing] = useState<PartnerUser | null>(null)
  const [removing, setRemoving] = useState<PartnerUser | null>(null)
  const [busy, setBusy] = useState(false)
  const company = useCompanyName(partnerId)

  const reload = useCallback(async () => {
    const d = await loadMyDetails(partnerId)
    setMe(d.me)
    setTeam(d.me ? [d.me, ...d.colleagues] : d.colleagues)
  }, [partnerId])
  useEffect(() => { void reload() }, [reload])

  const send = async () => {
    if (!inviting || !team) return
    const check = validateInvite(inviting, team)
    if (!check.ok) { toast(check.reason, 'error'); return }
    setBusy(true)
    const r = await inviteColleague(partnerId, inviting)
    setBusy(false)
    toast(r.ok ? r.note ?? 'Invited' : r.reason, r.ok ? 'success' : 'error')
    if (r.ok) { setInviting(null); await reload() }
  }

  const drop = async () => {
    if (!removing) return
    setBusy(true)
    const r = await removeColleague(removing)
    setBusy(false)
    toast(r.ok ? r.note ?? 'Removed' : r.reason, r.ok ? 'success' : 'error')
    setRemoving(null); setViewing(null)
    if (r.ok) await reload()
  }

  const restore = async (who: PartnerUser) => {
    setBusy(true)
    const r = await restoreColleague(who)
    setBusy(false)
    toast(r.ok ? r.note ?? 'Restored' : r.reason, r.ok ? 'success' : 'error')
    setViewing(null)
    if (r.ok) await reload()
  }

  /* Above the loading guard: `usePaging` is a hook, and a hook after an
     early return runs on some renders and not others. */
  const teamPage = usePaging(team ?? [])

  if (!team) return <div className="dash__loading"><Spinner size={24} label="Loading your team" /></div>

  const gaps = securityGaps(team)

  return (
    <div className="dash">
      <PageHeader title="Your Team"
        description={`People at ${company ?? 'your company'}. Only the seller admin can publish listings and act on onboarding.`}
        actions={<Btn variant="primary" onClick={() => setInviting(blankInvite())}>
          Invite a colleague
        </Btn>} />

      <Callout tone="info">
        These are people at <strong>{company ?? 'your company'}</strong>, not marketplace staff. The marketplace never sees your team list; it only sees which of you acted on an order.
      </Callout>

      {gaps.length > 0 && (
        <Callout tone="warning" title={`${gaps.length} thing${gaps.length === 1 ? '' : 's'} worth fixing on these sign-ins`}>
          {gaps.map((g, i) => (
            <div key={i}><strong>{g.who} — {g.what}.</strong> {g.why}</div>
          ))}
        </Callout>
      )}

      <SectionCard title="Your Team" subtitle={`${team.length} ${team.length === 1 ? 'person' : 'people'}`}>
        <><Table headers={['Name', 'Email', 'Role', 'MFA', 'Last active', 'Status', 'Actions']}>
          {teamPage.rows.map(m => (
            <tr key={m.email}>
              <Td>
                <div className="cpe-person">
                  <div aria-hidden="true" className="cpe-person__avatar">
                    {m.name.split(' ').map(w => w[0]).join('')}
                  </div>
                  <div>
                    <strong>{m.name}</strong>{m.id === me?.id && <span className="c-sub"> · you</span>}
                    <div className="c-sub">{m.job_title}</div>
                  </div>
                </div>
              </Td>
              <Td clamp>{m.email}</Td>
              <Td>
                <div>{ROLE_LABEL[m.role]}</div>
                <div className="c-sub">{ROLE_SCOPE[m.role]}</div>
              </Td>
              <Td kind="status">{m.mfa ? <StatusPill status="active" /> : <StatusPill status="draft" />}</Td>
              <Td kind="date"><span className="c-sub">{m.last_active ?? '—'}</span></Td>
              <Td kind="status"><StatusPill status={m.status} /></Td>
              <Td>
                <RowActions label={m.name} actions={[
                  { id: 'detail', label: m.id === me?.id ? 'That is you' : 'Detail', variant: 'secondary', srOnly: m.id === me?.id ? undefined : m.name, onClick: () => setViewing(m) },
                ]} />
              </Td>
            </tr>
          ))}
        </Table>
        <div className="dash__foot"><Pager page={teamPage} noun="people" /></div></>
      </SectionCard>

      {/* ---------------------------------------------------------- invite */}
      <Modal
        open={!!inviting}
        onClose={() => setInviting(null)}
        title="Invite a colleague"
        footer={
          <div className="c-row">
            <Btn variant="secondary" onClick={() => setInviting(null)}>Cancel</Btn>
            <Btn variant="primary" disabled={busy} onClick={() => void send()}>
              {busy ? 'Sending…' : 'Send the invitation'}
            </Btn>
          </div>
        }>
        {inviting && (
          <div className="c-vstack">
            <Callout tone="info">
              They join as <strong>invited</strong> and can do nothing until they set a password and sign in.
              The marketplace never sees your team list — only which of you acted on an order.
            </Callout>

            <FormField label="Name" required hint="What colleagues see against their actions on the audit log.">
              <TextInput value={inviting.name} onChange={e => setInviting({ ...inviting, name: e.target.value })}
                         placeholder="Devika Rao" />
            </FormField>
            <FormField label="Work email" required>
              <TextInput value={inviting.email} onChange={e => setInviting({ ...inviting, email: e.target.value })}
                         placeholder={`someone@${me?.email.split('@')[1] ?? 'yourcompany.com'}`} />
            </FormField>
            <FormField label="Job title" required hint="The marketplace desk uses it to work out who to ask.">
              <TextInput value={inviting.jobTitle} onChange={e => setInviting({ ...inviting, jobTitle: e.target.value })}
                         placeholder="Warehouse lead" />
            </FormField>
            <FormField label="Role" hint={ROLE_SCOPE[inviting.role]}>
              <Select value={inviting.role}
                      onChange={e => setInviting({ ...inviting, role: e.target.value as PartnerUser['role'] })}>
                {(Object.keys(ROLE_LABEL) as PartnerUser['role'][]).map(r => (
                  <option key={r} value={r}>{ROLE_LABEL[r]}</option>
                ))}
              </Select>
            </FormField>

            {/* Said before they send it rather than after — a warning that
                arrives as a refusal is a warning nobody thanks you for. */}
            {team && inviting.email.trim() && (() => {
              const check = validateInvite(inviting, team)
              if (!check.ok) return <Callout tone="danger" title="This cannot be sent">{check.reason}</Callout>
              if (check.note) return <Callout tone="warning" title="Worth a look first">{check.note}</Callout>
              return null
            })()}
          </div>
        )}
      </Modal>

      {/* ---------------------------------------------------------- detail */}
      <Modal
        open={!!viewing}
        onClose={() => setViewing(null)}
        title={viewing ? viewing.name : ''}
        footer={
          <div className="c-row c-justify-between c-w-full">
            <div>
              {viewing && viewing.id !== me?.id && team && (
                viewing.status === 'removed'
                  ? <Btn variant="secondary" size="sm" disabled={busy} onClick={() => void restore(viewing)}>Re-invite them</Btn>
                  : <Btn variant="secondary" size="sm" onClick={() => setRemoving(viewing)}>Remove from account</Btn>
              )}
            </div>
            <Btn variant="secondary" onClick={() => setViewing(null)}>Close</Btn>
          </div>
        }>
        {viewing && (
          <div className="c-vstack">
            <div className="cpe-facts">
              <Fact label="Email" value={viewing.email} />
              <Fact label="Job title" value={viewing.job_title} />
              <Fact label="Role" value={ROLE_LABEL[viewing.role]} />
              <Fact label="State" value={viewing.status} />
              <Fact label="Joined" value={fmtDate(viewing.joined)} />
              <Fact label="Last active" value={viewing.last_active ?? 'Never signed in'} />
              <Fact label="Second factor" value={viewing.mfa ? 'On' : 'Off'} />
              <Fact label="Password last changed" value={viewing.pwd_changed ? fmtDate(viewing.pwd_changed) : 'Never'} />
              <Fact label="Open sessions" value={String(viewing.sessions)} />
              <Fact label="Time zone" value={viewing.timezone} />
            </div>

            <div className="c-text-sm c-text-subtle c-lh-body">
              {ROLE_SCOPE[viewing.role]}
            </div>

            {!viewing.mfa && (
              <Callout tone="warning" title="No second factor">
                A stolen password alone would be enough to sign in as {viewing.name.split(' ')[0]}. They can turn
                it on themselves under My details — nobody else can do it for them.
              </Callout>
            )}
            {viewing.must_reset && (
              <Callout tone="info" title="Password reset outstanding">
                {viewing.name.split(' ')[0]} cannot sign in until they set a new password.
              </Callout>
            )}
            {viewing.id === me?.id && (
              <Callout tone="info">Your own settings are under My details.</Callout>
            )}
            {viewing.id !== me?.id && team && !canRemove(viewing, team).ok && viewing.status !== 'removed' && (
              <Callout tone="warning" title="This one cannot be removed">
                {(canRemove(viewing, team) as { reason: string }).reason}
              </Callout>
            )}
          </div>
        )}
      </Modal>

      <ConfirmDialog
        open={!!removing}
        onClose={() => setRemoving(null)}
        onConfirm={() => void drop()}
        title={removing ? `Remove ${removing.name}?` : ''}
        message={removing && team
          ? (canRemove(removing, team).ok
              ? `They lose access immediately and any open session ends. What they did stays on the audit log against their name, which is why this is a removal and not a deletion.`
              : (canRemove(removing, team) as { reason: string }).reason)
          : ''}
        confirmLabel="Remove them"
        danger
      />
    </div>
  )
}

function Fact({ label, value }: { label: string; value: string }) {
  return (
    <div>
      <div className="cpe-fact__label">{label}</div>
      <div className="cpe-fact__value">{value}</div>
    </div>
  )
}

/* The seller's own name, from their own record. The page used to say
   "People at Nimbus Sensors" to every seller. */
function useCompanyName(partnerId: string): string | null {
  const [name, setName] = useState<string | null>(null)
  useEffect(() => {
    let live = true
    loadPartnerDetail(partnerId)
      .then(d => { if (live) setName(d.partner?.name ?? null) })
      .catch(() => { if (live) setName(null) })
    return () => { live = false }
  }, [partnerId])
  return name
}

/* The seller's own account history: every change to their account's status,
   who made it and why, from `partner_lifecycle_events` (which the seller may
   read for their own account only). It used to be five invented July entries
   for one seller, shown to every seller. Nothing else a seller does is logged
   anywhere they can read yet, and the page says so rather than inventing it. */
export function PartnerAudit({ partnerId }: { partnerId: string }) {
  const [state, setState] = useState<{ name: string | null; events: LifecycleEvent[]; error?: string } | null>(null)
  useEffect(() => {
    let live = true
    loadPartnerDetail(partnerId)
      .then(d => { if (live) setState({ name: d.partner?.name ?? null, events: orderedHistory(d.history), error: d.loadError }) })
      .catch(e => { if (live) setState({ name: null, events: [], error: e instanceof Error ? e.message : 'Your account history did not load.' }) })
    return () => { live = false }
  }, [partnerId])
  const page = usePaging(state?.events ?? [])

  if (!state) return <div className="dash__loading"><Spinner size={24} label="Loading your account history" /></div>

  return (
    <div className="dash">
      <PageHeader title="Audit Log"
        description={<><strong>Your account only.</strong> What has happened to {state.name ?? 'your account'}: each change to its status, who made it and why. Entries cannot be edited or deleted by anyone.</>} />

      {state.error && <Callout tone="warning" title="Some of your record did not load">{state.error}</Callout>}

      <SectionCard level={2} title="Account history" subtitle={`${state.events.length} ${state.events.length === 1 ? 'entry' : 'entries'}`}>
        {state.events.length === 0
          ? <p className="c-sub dash__body">Nothing has been recorded against your account yet. Changes to its status appear here as they happen.</p>
          : <>
              <Table headers={['When', 'Who', 'Change', 'Reason']}>
                {page.rows.map(e => (
                  <tr key={e.id}>
                    <Td kind="date"><span className="c-sub">{fmtDate(e.at)}</span></Td>
                    <Td>{e.actor}</Td>
                    <Td>{e.from_status ? `${e.from_status} to ${e.to_status}` : e.to_status}</Td>
                    <Td><span className="c-sub">{e.reason}</span></Td>
                  </tr>
                ))}
              </Table>
              <div className="dash__foot"><Pager page={page} noun="entries" /></div>
            </>}
      </SectionCard>
    </div>
  )
}

/* The seller knowledge base. Feedback on an article is raised as the signed-in
   person at their own company; it used to be raised as Rajesh Kumar of Nimbus
   Sensors whoever was signed in. Until both are known, no feedback is offered
   rather than feedback under somebody else's name. */
export function PartnerKnowledgeBase({ partnerId }: { partnerId: string }) {
  const company = useCompanyName(partnerId)
  const [actor, setActor] = useState<string | null>(null)
  useEffect(() => {
    let live = true
    loadMyDetails(partnerId)
      .then(d => { if (live) setActor(d.me?.name ?? d.authEmail ?? null) })
      .catch(() => { if (live) setActor(null) })
    return () => { live = false }
  }, [partnerId])
  return (
    <KnowledgeBase persona="partner" title="Knowledge base"
      feedbackAs={actor && company ? { actor, org: company } : undefined} />
  )
}
