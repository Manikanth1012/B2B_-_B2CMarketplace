/**
 * Operator › Channels, once delivery is set up (spec 37, phase 1).
 *
 * The mode (sandbox or live, with "Switch to live" through a ConfirmDialog
 * that lists what would block it), the day's figures, and one row per
 * gateway: its kind, provider and adapter, mode, key status (a hint and a
 * date; the key itself is never here and there is no field to paste it
 * into), webhook URL, health, rates and status, with Edit, Test connection,
 * Test send and Enable or Disable. Shared components only.
 */
import { useEffect, useState } from 'react'
import { SectionCard, Table, Td, Btn, FormField, TextInput, Select, toast, PageHeader, RowActions, ConfirmDialog, Modal, fmtInt, EmptyState } from './shared'
import { StatusBadge } from '../ui/StatusBadge'
import { KpiCard, KpiRow } from '../ui/KpiCard'
import { Drawer } from '../ui/Drawer'
import { Callout } from '../OnboardingJourney'
import { money } from '../../lib/notifications'
import { keyStatus, liveBlockers, webhookUrl } from '../../lib/notify'
import { saveMode, testConnection, saveIntegration, testSend, loadTestRecipients, setGatewayEnabled } from '../../lib/notifyRepo'
import { PageLoading } from '../ui/PageLoading'
import type { DeliveryBook, DeliveryGateway, DeliveryIntegration } from '../../lib/notifyRepo'

const ACTOR = 'Marketplace comms desk'
const STATUS_TONE: Record<string, 'success' | 'warning' | 'danger' | 'neutral'> = {
  verified: 'success', configured: 'warning', not_configured: 'neutral', failing: 'danger',
}
const STATUS_TEXT: Record<string, string> = {
  verified: 'Verified', configured: 'Not verified yet', not_configured: 'Not configured', failing: 'Failing',
}

export function DeliveryChannels({ book, reload, baseUrl = import.meta.env.VITE_SUPABASE_URL ?? 'https://<project>.supabase.co' }: {
  book: DeliveryBook; reload: () => Promise<void>; baseUrl?: string
}) {
  const [confirmLive, setConfirmLive] = useState(false)
  const [confirmSandbox, setConfirmSandbox] = useState(false)
  const [toggling, setToggling] = useState<DeliveryGateway | null>(null)
  const [busy, setBusy] = useState<string | null>(null)
  const [editing, setEditing] = useState<DeliveryGateway | null>(null)
  const [sending, setSending] = useState<DeliveryGateway | null>(null)

  const ci = (id: string) => book.integrations.find(i => i.channel_id === id) ?? null
  const health = (id: string) => book.health.find(h => h.channel_id === id) ?? null
  const blockers = liveBlockers(book.rules, book.gateways.map(g => ({ kind: g.kind, mode: g.mode, enabled: g.enabled, status: ci(g.id)?.status ?? null })))

  const run = async (key: string, f: () => Promise<{ ok: true; note?: string } | { ok: false; reason: string }>) => {
    setBusy(key)
    const r = await f()
    setBusy(null)
    toast(r.ok ? r.note ?? 'Done' : r.reason, r.ok ? 'success' : 'error')
    if (r.ok) await reload()
  }

  /* The day's figures; money per currency, never added across currencies. */
  const sent = book.today.filter(t => ['sent', 'delivered', 'read'].includes(t.state)).length
  const failed = book.today.filter(t => t.state === 'failed').length
  const held = book.today.filter(t => t.state === 'queued' && t.not_before && new Date(t.not_before) > new Date()).length
  const att = book.health.reduce((n, h) => n + h.sent_24h + h.failed_24h, 0)
  const del = book.health.reduce((n, h) => n + h.delivered_24h, 0)
  const spend = new Map<string, number>()
  for (const c of book.costs) if (c.estimate_currency) spend.set(c.estimate_currency, (spend.get(c.estimate_currency) ?? 0) + Number(c.estimate || 0))
  const spendRows = [...spend].sort((a, b) => b[1] - a[1])
  const sandboxSpend = book.costs.some(c => c.sandbox_messages > 0)

  return (
    <div className="c-stack">
      <PageHeader title="Channels"
        description="The gateways that carry email, SMS, push and WhatsApp, their keys, receipts, health and cost."
        actions={
          <div className="c-flex c-gap-2 c-items-center">
            <StatusBadge tone={book.mode === 'live' ? 'success' : 'warning'}>{book.mode === 'live' ? 'Live' : 'Sandbox'}</StatusBadge>
            {book.mode === 'sandbox'
              ? <Btn variant="secondary" onClick={() => setConfirmLive(true)}>Switch to live</Btn>
              : <Btn variant="secondary" loading={busy === 'mode'} onClick={() => setConfirmSandbox(true)}>Back to sandbox</Btn>}
          </div>
        } />

      {book.error && <Callout tone="danger" title="Some of this did not load">{book.error}</Callout>}
      {book.mode === 'sandbox' && (
        <Callout tone="info" title="Sandbox: simulated, nothing leaves the platform">
          Every message goes to a sandbox gateway that answers inside the database once a minute, so delivery, retries
          and receipts can be seen with no keys. A number ending 13 fails; one ending 77 fails twice and then goes.
        </Callout>
      )}

      <KpiRow label="Delivery today">
        <KpiCard variant="ops" label="Sent today" value={fmtInt(sent)} context={book.mode === 'sandbox' ? 'Sandbox: simulated' : 'Through live gateways'} />
        <KpiCard variant="ops" label="Delivery rate (24 h)" value={att ? `${Math.round((del / att) * 1000) / 10}%` : '—'}
          tone={att && del / att < 0.95 ? 'warning' : undefined} context={`${fmtInt(del)} of ${fmtInt(att)} attempted`} />
        <KpiCard variant="ops" label="Failed today" value={fmtInt(failed)} tone={failed ? 'danger' : undefined} />
        <KpiCard variant="ops" label="Held for quiet hours" value={fmtInt(held)} />
        <KpiCard variant="money" label="Cost this month" unit={spendRows[0]?.[0]}
          value={spendRows[0] ? money(spendRows[0][1], spendRows[0][0]) : '—'}
          breakdown={spendRows.slice(1).map(([c, n]) => ({ label: c, value: money(n, c) }))}
          context={sandboxSpend ? 'Rate-card estimate, per currency; includes sandbox estimates' : 'The rate-card estimate, per currency'} />
      </KpiRow>

      <SectionCard title="Gateways" subtitle="Keys are kept in Vault: the hint and the date are all that is shown, and there is no reveal.">
        {book.gateways.length === 0 ? <EmptyState message="No gateways." /> : (
          <Table headers={['Gateway', 'Kind', 'Provider', 'Mode', 'Key', 'Webhook', 'Health', 'Rates', 'Status', 'Actions']}>
            {book.gateways.map(g => {
              const i = ci(g.id)
              const h = health(g.id)
              const sbx = g.mode === 'sandbox'
              const rates = book.rates.filter(r => r.channel_id === g.id)
              return (
                <tr key={g.id}>
                  <Td kind="text">{g.name}{sbx && <div><StatusBadge tone="warning">Sandbox: simulated</StatusBadge></div>}</Td>
                  <Td kind="text">{g.kind ?? '—'}</Td>
                  <Td kind="text">{g.transport}<div className="c-sub">{g.adapter ?? 'no adapter'}</div></Td>
                  <Td kind="status"><StatusBadge tone={sbx ? 'warning' : 'info'}>{sbx ? 'Sandbox' : 'Live'}</StatusBadge></Td>
                  <Td kind="text">{i?.auth_mode === 'none' && !sbx ? 'None needed'
                    : keyStatus(i?.secret_hint, i?.secret_set_on, sbx, book.keys.find(k => k.channel_id === g.id)?.api ?? null)}</Td>
                  <Td kind="text" clamp={2}>{sbx ? 'In the database' : webhookUrl(baseUrl, g.id)}
                    {!sbx && <div className="c-sub">{h?.last_receipt_at ? 'A receipt has arrived' : 'No receipt yet'}</div>}</Td>
                  <Td kind="text">
                    {h ? `${h.delivery_rate_24h === null ? '—' : `${h.delivery_rate_24h}%`}${h.median_latency_s_24h != null ? ` · ${Math.round(h.median_latency_s_24h)} s` : ''}` : '—'}
                    {h && <div><StatusBadge tone={h.circuit === 'open' ? 'danger' : 'success'}>{h.circuit === 'open' ? 'Circuit open' : 'Circuit closed'}</StatusBadge></div>}
                  </Td>
                  <Td kind="text">{rates.length === 0 ? 'Not priced' : rates.map(r => `${r.destination === 'default' ? 'else' : r.destination} ${money(r.unit_rate, r.currency)}`).join(' · ')}</Td>
                  <Td kind="status">
                    <StatusBadge tone={g.enabled ? STATUS_TONE[i?.status ?? 'not_configured'] ?? 'neutral' : 'neutral'}>
                      {g.enabled ? STATUS_TEXT[i?.status ?? 'not_configured'] ?? i?.status : 'Disabled'}
                    </StatusBadge>
                    {i?.last_test_note && <div className="c-sub">{i.last_test_note}</div>}
                  </Td>
                  <Td>
                    <RowActions label={g.name} actions={[
                      { id: 'edit', label: 'Edit', variant: 'secondary', srOnly: g.name, onClick: () => setEditing(g) },
                      { id: 'test', label: busy === `t-${g.id}` ? 'Testing…' : 'Test connection', variant: 'secondary', srOnly: g.name,
                        disabled: busy === `t-${g.id}`, onClick: () => void run(`t-${g.id}`, () => testConnection(g.id, ACTOR)) },
                      { id: 'send', label: 'Test send', variant: 'secondary', srOnly: g.name, disabled: !g.enabled || !g.kind, onClick: () => setSending(g) },
                      { id: 'toggle', label: g.enabled ? 'Disable' : 'Enable', variant: 'secondary', srOnly: g.name,
                        onClick: () => setToggling(g) },
                    ]} />
                  </Td>
                </tr>
              )
            })}
          </Table>
        )}
      </SectionCard>

      <ConfirmDialog open={confirmLive} onClose={() => setConfirmLive(false)}
        onConfirm={() => { setConfirmLive(false); void run('mode', () => saveMode('live')) }}
        title="Switch to live?"
        message={blockers.length
          ? `Live mode will be refused: ${blockers.join(', ')} ${blockers.length === 1 ? 'is' : 'are'} used by an enabled rule and has no verified live gateway. Test those gateways first.`
          : 'Messages will go to the providers and cost money. Every kind in use has a verified live gateway.'}
        confirmLabel="Switch to live" danger />

      <ConfirmDialog open={confirmSandbox} onClose={() => setConfirmSandbox(false)}
        onConfirm={() => { setConfirmSandbox(false); void run('mode', () => saveMode('sandbox')) }}
        title="Back to sandbox?"
        message="New messages will go to the sandbox gateways and nothing will leave the platform. Messages already queued on a live gateway are still sent."
        confirmLabel="Back to sandbox" />

      <ConfirmDialog open={!!toggling} onClose={() => setToggling(null)}
        onConfirm={() => { const g = toggling; setToggling(null); if (g) void run(`e-${g.id}`, () => setGatewayEnabled(g.id, !g.enabled)) }}
        title={toggling?.enabled ? `Disable ${toggling?.name}?` : `Enable ${toggling?.name ?? ''}?`}
        message={toggling?.enabled
          ? 'Its queued messages move to its failover gateway, or wait until it is enabled again. The change is audited.'
          : 'It will carry messages again once it is verified. The change is audited.'}
        confirmLabel={toggling?.enabled ? 'Disable' : 'Enable'} danger={!!toggling?.enabled} />

      {editing && <EditDrawer gateway={editing} integration={ci(editing.id)} gateways={book.gateways}
        onClose={() => setEditing(null)} onSaved={async () => { setEditing(null); await reload() }} />}
      {sending && <TestSendModal gateway={sending} onClose={() => setSending(null)} onSent={reload} />}
    </div>
  )
}

function EditDrawer({ gateway, integration, gateways, onClose, onSaved }: {
  gateway: DeliveryGateway; integration: DeliveryIntegration | null; gateways: DeliveryGateway[]
  onClose: () => void; onSaved: () => Promise<void>
}) {
  const [f, setF] = useState({
    endpoint: integration?.endpoint ?? '', port: integration?.port?.toString() ?? '', auth_mode: integration?.auth_mode ?? 'api_key',
    auth_user: integration?.auth_user ?? '', secret_hint: integration?.secret_hint ?? '', webhook_token_hint: gateway.webhook_token_hint ?? '',
    sender_registry: integration?.sender_registry ?? '', sender_ref: integration?.sender_ref ?? '', sender_ok: integration?.sender_ok ?? false,
    dlr_url: integration?.dlr_url ?? '', timeout_ms: String(integration?.timeout_ms ?? 5000), retry_attempts: String(integration?.retry_attempts ?? 2),
    failover_id: integration?.failover_id ?? '', note: integration?.note ?? '',
  })
  const [busy, setBusy] = useState(false)
  const sbx = gateway.mode === 'sandbox'
  const set = (k: keyof typeof f, v: string | boolean) => setF({ ...f, [k]: v })
  const save = async () => {
    setBusy(true)
    const r = await saveIntegration({
      channel_id: gateway.id, ...f, port: f.port ? Number(f.port) : null, timeout_ms: Number(f.timeout_ms), retry_attempts: Number(f.retry_attempts),
      retry_backoff: integration?.retry_backoff ?? 'exponential', retry_after_ms: integration?.retry_after_ms ?? 2000,
    })
    setBusy(false)
    toast(r.ok ? r.note ?? 'Saved' : r.reason, r.ok ? 'success' : 'error')
    if (r.ok) await onSaved()
  }
  return (
    <Drawer open onClose={onClose} title={gateway.name} description={`${gateway.transport} · ${gateway.adapter ?? 'no adapter'}`}
      footer={sbx ? undefined : <Btn loading={busy} onClick={() => void save()}>Save</Btn>}>
      {sbx ? (
        <Callout tone="info" title="Sandbox: simulated, nothing leaves the platform">The sandbox gateway runs inside the database, so there is nothing to configure.</Callout>
      ) : (
        <div className="c-stack">
          <Callout tone="info" title="Keys are kept in Vault">
            {`Put the key in Vault as notify_${gateway.id}_api (and notify_${gateway.id}_webhook where the provider signs callbacks), then give only its last four characters below.`}
          </Callout>
          <FormField label="Endpoint" required><TextInput value={f.endpoint} onChange={e => set('endpoint', e.target.value)} /></FormField>
          <FormField label="Port"><TextInput inputMode="numeric" value={f.port} onChange={e => set('port', e.target.value)} /></FormField>
          <FormField label="Authentication">
            <Select value={f.auth_mode} onChange={e => set('auth_mode', e.target.value)}>
              {['none', 'basic', 'api_key', 'oauth2', 'smpp_bind', 'mtls'].map(m => <option key={m} value={m}>{m}</option>)}
            </Select>
          </FormField>
          <FormField label="Account or user" hint="Twilio's Account SID, Meta's phone number id, Route Mobile's username."><TextInput value={f.auth_user} onChange={e => set('auth_user', e.target.value)} /></FormField>
          <FormField label="Key hint" hint="The last four characters of the key in Vault. Never the key."><TextInput maxLength={8} value={f.secret_hint} onChange={e => set('secret_hint', e.target.value)} /></FormField>
          <FormField label="Webhook token hint" hint="The last four characters of the webhook secret or token."><TextInput maxLength={8} value={f.webhook_token_hint} onChange={e => set('webhook_token_hint', e.target.value)} /></FormField>
          <FormField label="Sender registry" hint="DLT in India, a sender ID in Kenya"><TextInput value={f.sender_registry} onChange={e => set('sender_registry', e.target.value)} /></FormField>
          <FormField label="Sender reference"><TextInput value={f.sender_ref} onChange={e => set('sender_ref', e.target.value)} /></FormField>
          <FormField label="Receipt URL"><TextInput value={f.dlr_url} onChange={e => set('dlr_url', e.target.value)} /></FormField>
          <FormField label="Timeout (ms)"><TextInput inputMode="numeric" value={f.timeout_ms} onChange={e => set('timeout_ms', e.target.value)} /></FormField>
          <FormField label="Attempts before failover"><TextInput inputMode="numeric" value={f.retry_attempts} onChange={e => set('retry_attempts', e.target.value)} /></FormField>
          <FormField label="Fails over to">
            <Select value={f.failover_id} onChange={e => set('failover_id', e.target.value)}>
              <option value="">None</option>
              {gateways.filter(x => x.id !== gateway.id && x.kind === gateway.kind && x.enabled && x.mode === 'live').map(x => <option key={x.id} value={x.id}>{x.name}</option>)}
            </Select>
          </FormField>
          <FormField label="Note"><TextInput value={f.note} onChange={e => set('note', e.target.value)} /></FormField>
        </div>
      )}
    </Drawer>
  )
}

function TestSendModal({ gateway, onClose, onSent }: { gateway: DeliveryGateway; onClose: () => void; onSent: () => Promise<void> }) {
  const [people, setPeople] = useState<{ user_id: string; label: string }[] | null>(null)
  const [who, setWho] = useState('')
  const [busy, setBusy] = useState(false)
  useEffect(() => { void loadTestRecipients().then(p => { setPeople(p); setWho(p[0]?.user_id ?? '') }) }, [])
  const send = async () => {
    setBusy(true)
    const r = await testSend(gateway.id, who)
    setBusy(false)
    toast(r.ok ? r.note ?? 'Sent' : r.reason, r.ok ? 'success' : 'error')
    if (r.ok) { onClose(); await onSent() }
  }
  return (
    <Modal open onClose={onClose} title={`Test send through ${gateway.name}`}
      footer={<Btn loading={busy} disabled={!who} onClick={() => void send()}>Send test</Btn>}>
      {people === null ? <PageLoading label="Loading recipients…" /> : (
        <FormField label="Recipient" hint="Through this gateway only, with no fallback. Ten an hour for each operator.">
          <Select aria-label="Recipient" value={who} onChange={e => setWho(e.target.value)}>
            {people.map(p => <option key={p.user_id} value={p.user_id}>{p.label}</option>)}
          </Select>
        </FormField>
      )}
    </Modal>
  )
}
