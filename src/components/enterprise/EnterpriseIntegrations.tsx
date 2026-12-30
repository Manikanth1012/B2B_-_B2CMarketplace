import { useCallback, useEffect, useState } from 'react'
import { Plus, Send } from 'lucide-react'
import {
  SectionCard, Table, Td, StatusPill, EmptyState, Btn, FormField, TextInput, TextArea, FieldRow,
  PageHeader, RowActions, fmtDate, toast, Id,
} from '../operator/shared'
import { Drawer } from '../ui/Drawer'
import { Toggle } from '../ui/Toggle'
import { PageLoading } from '../ui/PageLoading'
import { Callout } from '../OnboardingJourney'
import { loadAccount } from '../../lib/enterpriseRepo'
import type { AccountBook } from '../../lib/enterpriseRepo'
import { may } from '../../lib/enterpriseAdmin'
import { subscribeApplication, rotateCredential, revokeCredential } from '../../lib/devPortalRepo'
import {
  loadAccountIntegrations, registerAccountApplication, setIntegrationCanRaise, tokenEndpointAnswers,
} from '../../lib/tmfRepo'
import type { AccountIntegrations, AccountApplication } from '../../lib/tmfRepo'
import type { Credential } from '../../lib/devPortal'

type ShownOnce = { client_id: string; client_secret: string; note: string }
import { ACCOUNT_VERSIONS, ACCOUNT_SCOPES, TMF_API_LABEL } from '../../lib/tmf'
import { OwnListeners } from '../tmf/OwnListeners'

/* Business console › Integrations (spec 34): the account's applications for
   the TM Forum catalogue (TMF620) and quote (TMF648) APIs. The procurement
   lead registers (sandbox keys at once, the secret shown once), subscribes,
   asks for production, and decides whether each integration may raise
   quotes; everybody else reads. Degrades before the migration ("Not set up
   yet") and before the functions are deployed ("Not deployed yet"). */

const empty = { name: '', description: '', contact: '', email: '', canRaise: true }

export function EnterpriseIntegrations() {
  const [book, setBook] = useState<AccountBook | null>(null)
  const [data, setData] = useState<AccountIntegrations | null>(null)
  const [deployed, setDeployed] = useState<{ base: string | null; answers: boolean; blocked?: boolean } | null>(null)
  const [registering, setRegistering] = useState(false)
  const [draft, setDraft] = useState(empty)
  const [saving, setSaving] = useState(false)
  const [issued, setIssued] = useState<ShownOnce | null>(null)
  const [revoking, setRevoking] = useState<Credential | null>(null)
  const [why, setWhy] = useState('')
  const [asking, setAsking] = useState<{ app: AccountApplication; version: string } | null>(null)
  const [useCase, setUseCase] = useState('')

  const reload = useCallback(async () => {
    const b = await loadAccount()
    setBook(b)
    if (b.account?.id) setData(await loadAccountIntegrations(b.account.id))
    else setData({ available: false, applications: [], credentials: [], subscriptions: [], versions: [], listeners: { available: false, listeners: [], outbox: [] } })
  }, [])
  useEffect(() => { void reload(); void tokenEndpointAnswers().then(setDeployed) }, [reload])

  if (!book || !data) return <PageLoading label="Loading integrations…" />
  const lead = may(book.me, book.roles, 'can_manage_users') && may(book.me, book.roles, 'can_set_policy')

  const register = async () => {
    setSaving(true)
    const r = await registerAccountApplication(draft.name, draft.description, draft.contact, draft.email, draft.canRaise)
    setSaving(false)
    if (!r.ok) { toast(r.reason, 'error'); return }
    setRegistering(false); setDraft(empty); setIssued(r.data)
    await reload()
  }

  const subscribe = async (app: AccountApplication, version: string, environment: 'sandbox' | 'production', why?: string) => {
    const r = await subscribeApplication(app.id, version, environment, ACCOUNT_SCOPES[version], why)
    if (!r.ok) { toast(r.reason, 'error'); return }
    toast(r.data.note)
    setAsking(null); setUseCase('')
    await reload()
  }

  const switchRaise = async (app: AccountApplication, next: boolean) => {
    const r = await setIntegrationCanRaise(app.id, next)
    if (!r.ok) { toast(r.reason, 'error'); return }
    toast(next ? 'The integration can raise quotes.' : 'The integration can read quotes only.')
    await reload()
  }

  /* Rotate is also how the lead gets a production secret of its own once the
     desk has approved production (the desk's approval issues the first key). */
  const rotate = async (c: Credential) => {
    const r = await rotateCredential(c.id, 7)
    if (!r.ok) { toast(r.reason, 'error'); return }
    setIssued({ client_id: r.data.client_id, client_secret: r.data.client_secret, note: r.data.note })
    await reload()
  }

  const revoke = async () => {
    if (!revoking) return
    const r = await revokeCredential(revoking.id, why)
    if (!r.ok) { toast(r.reason, 'error'); return }
    toast(r.data.note)
    setRevoking(null); setWhy('')
    await reload()
  }

  const held = (app: AccountApplication, version: string, env: string) =>
    data.subscriptions.find(s => s.application_id === app.id && s.version_id === version && s.environment === env)

  return (
    <div className="c-stack">
      <PageHeader title="Integrations"
        description="Connect your procurement system to the catalogue and to quotes, over TM Forum APIs."
        actions={lead && data.available ? <Btn onClick={() => setRegistering(true)}><Plus size={14} /> Register an application</Btn> : undefined} />

      {!data.available ? (
        <Callout tone="info" title="Not set up yet">Integrations open once the marketplace has switched the TM Forum APIs on.</Callout>
      ) : (
        <>
          {deployed && !deployed.answers && !deployed.blocked && (
            <Callout tone="warning" title="Not deployed yet">
              The marketplace has not deployed the API yet, so keys can be issued but no call will be answered.
            </Callout>
          )}
          {deployed?.answers && deployed.base && (
            <Callout tone="info" title="Where to call">Token: {deployed.base}/oauth2/token · Catalogue: {deployed.base}/productCatalogManagement/v5 · Quotes: {deployed.base}/quoteManagement/v4</Callout>
          )}
          {data.loadError && <Callout tone="danger" title="Some of this did not load">{data.loadError}</Callout>}

          {issued && (
            <Callout tone="success" title="Copy the secret now">
              <div className="c-stack">
                <span>Client id <Id>{issued.client_id}</Id></span>
                <span>Client secret <Id>{issued.client_secret}</Id></span>
                <span>{issued.note}</span>
                <span><Btn variant="secondary" onClick={() => setIssued(null)}>I have copied it</Btn></span>
              </div>
            </Callout>
          )}

          <SectionCard title="Applications" subtitle="Each application acts as its own user, listed on Users as Integration: name.">
            {data.applications.length === 0 ? (
              <EmptyState title="No applications yet"
                message={lead ? 'Register one to get sandbox keys at once.' : 'Your procurement lead registers applications.'} />
            ) : (
              <Table headers={['Application', 'Keys', ...ACCOUNT_VERSIONS.map(v => TMF_API_LABEL[v.split('@')[0]]), 'Can raise quotes', 'Status', 'Actions']}>
                {data.applications.map(app => (
                  <tr key={app.id}>
                    <Td>{app.name}<div className="c-text-muted">{app.description}</div></Td>
                    <Td>
                      {data.credentials.filter(c => c.application_id === app.id).map(c => (
                        <div key={c.id}><Id>{c.client_id}</Id> <StatusPill status={c.state} /></div>
                      ))}
                    </Td>
                    {ACCOUNT_VERSIONS.map(v => {
                      const sb = held(app, v, 'sandbox')
                      const pr = held(app, v, 'production')
                      return (
                        <Td key={v}>
                          {sb ? <div>Sandbox <StatusPill status={sb.state} /></div> : null}
                          {pr ? <div>Production <StatusPill status={pr.state} /></div> : null}
                          {!sb && !pr ? 'Not subscribed' : null}
                        </Td>
                      )
                    })}
                    <Td>
                      <Toggle checked={app.integration_can_raise} label="Can raise quotes" srOnly={`for ${app.name}`}
                              disabled={!lead || app.status !== 'active'} onChange={next => void switchRaise(app, next)} />
                    </Td>
                    <Td kind="status"><StatusPill status={app.status} /></Td>
                    <Td>
                      <RowActions label={app.name} max={1} actions={lead && app.status === 'active' ? [...data.credentials
                        .filter(c => c.application_id === app.id && (c.state === 'active' || c.state === 'retiring'))
                        .flatMap(c => [
                          /* A retiring key is already being replaced: rotating it again would only shorten the grace. */
                          c.state === 'active' && { label: `Rotate ${c.environment} key ${c.client_id}`, onClick: (): void => { void rotate(c) } },
                          { label: `Revoke ${c.environment} key ${c.client_id}`, variant: 'danger' as const, onClick: (): void => setRevoking(c) },
                        ]), ...ACCOUNT_VERSIONS.flatMap(v => [
                        !held(app, v, 'sandbox') && { label: `Subscribe in sandbox: ${TMF_API_LABEL[v.split('@')[0]]}`, onClick: (): void => { void subscribe(app, v, 'sandbox') } },
                        held(app, v, 'sandbox') && !held(app, v, 'production') && {
                          label: `Request production: ${TMF_API_LABEL[v.split('@')[0]]}`, icon: <Send size={14} />,
                          onClick: (): void => setAsking({ app, version: v }),
                        },
                      ])] : []} />
                    </Td>
                  </tr>
                ))}
              </Table>
            )}
            {data.applications.length > 0 && <p className="c-text-muted">Registered {data.applications.map(a => `${a.name} on ${fmtDate(a.created_at)}`).join(' · ')}.</p>}
          </SectionCard>

          <OwnListeners canDelete={lead} appNames={new Map(data.applications.map(a => [a.id, a.name]))} />
        </>
      )}

      <Drawer open={registering} onClose={() => setRegistering(false)} title="Register an application"
        description="Sandbox keys are issued at once. The secret is shown only once."
        footer={<Btn onClick={() => void register()} loading={saving}
                     disabled={!draft.name.trim() || !draft.description.trim() || !draft.email.trim()}>Register and issue sandbox keys</Btn>}>
        <div className="c-stack">
          <FieldRow>
            <FormField label="Name" required><TextInput value={draft.name} onChange={e => setDraft({ ...draft, name: e.target.value })} /></FormField>
          </FieldRow>
          <FormField label="What it does" required>
            <TextArea value={draft.description} onChange={e => setDraft({ ...draft, description: e.target.value })} />
          </FormField>
          <FieldRow>
            <FormField label="Contact name"><TextInput value={draft.contact} onChange={e => setDraft({ ...draft, contact: e.target.value })} /></FormField>
            <FormField label="Contact email" required hint="For expiry and failure notices.">
              <TextInput type="email" value={draft.email} onChange={e => setDraft({ ...draft, email: e.target.value })} />
            </FormField>
          </FieldRow>
          <Toggle checked={draft.canRaise} label="Can raise quotes" onChange={next => setDraft({ ...draft, canRaise: next })} />
        </div>
      </Drawer>

      <Drawer open={revoking !== null} onClose={() => setRevoking(null)} title="Revoke this key"
        description={revoking ? `${revoking.client_id} (${revoking.environment}) stops working at once.` : undefined}
        footer={<Btn variant="danger" disabled={!why.trim()} onClick={() => void revoke()}>Revoke the key</Btn>}>
        <FormField label="Why" required>
          <TextArea value={why} onChange={e => setWhy(e.target.value)} />
        </FormField>
      </Drawer>

      <Drawer open={asking !== null} onClose={() => setAsking(null)} title="Request production access"
        description={asking ? `${asking.app.name} on ${TMF_API_LABEL[asking.version.split('@')[0]]}. The marketplace decides on this sentence.` : undefined}
        footer={<Btn disabled={!useCase.trim()} onClick={() => asking && void subscribe(asking.app, asking.version, 'production', useCase)}>Send the request</Btn>}>
        <FormField label="What it will be used for in production" required>
          <TextArea value={useCase} onChange={e => setUseCase(e.target.value)} />
        </FormField>
      </Drawer>
    </div>
  )
}
