import { useCallback, useEffect, useMemo, useState } from 'react'
import { RefreshCw } from 'lucide-react'
import { SectionCard, Table, Td, StatusPill, EmptyState, RowActions, fmtDateTime, toast } from './shared'
import { PageLoading } from '../ui/PageLoading'
import { Callout } from '../OnboardingJourney'
import { loadTmfOps, retryDelivery } from '../../lib/tmfRepo'
import type { TmfOps } from '../../lib/tmfRepo'
import { lockouts } from '../../lib/tmf'
import { TmfListeners } from '../tmf/TmfListeners'

/* Operator › Developer › TM Forum (spec 34): every listener across owners,
   the outbox (pending, failed and dropped, with Retry on failed) and token
   failures and lockouts. Before the migration it says it is not set up. */
export function OperatorTmfTab({ appNames }: { appNames: Map<string, string> }) {
  const [ops, setOps] = useState<TmfOps | null>(null)
  const [retrying, setRetrying] = useState<number | null>(null)
  const reload = useCallback(async () => setOps(await loadTmfOps()), [])
  useEffect(() => { void reload() }, [reload])
  const locked = useMemo(() => (ops ? lockouts(ops.attempts) : []), [ops])

  if (!ops) return <PageLoading label="Loading TM Forum listeners…" />
  if (!ops.available) {
    return <Callout tone="info" title="Not set up yet">The TM Forum tables arrive with migration 20261222100000. Apply it, then deploy tmf-api and tmf-hub-dispatch (README).</Callout>
  }

  const retry = async (id: number) => {
    setRetrying(id)
    const r = await retryDelivery(id)
    setRetrying(null)
    if (!r.ok) { toast(r.reason, 'error'); return }
    toast('Queued again. It is sent on the next dispatch.')
    void reload()
  }

  const hubOf = new Map(ops.listeners.map(l => [l.id, l]))
  return (
    <div className="c-stack">
      {ops.loadError && <Callout tone="danger" title="Some of this did not load">{ops.loadError}</Callout>}
      {ops.leftovers.length > 0 && (
        <Callout tone="warning" title={`${ops.leftovers.length} signing secret${ops.leftovers.length === 1 ? ' is' : 's are'} still in Vault`}>
          A deleted listener's secret could not be removed from Vault. The dispatcher tries again every minute; to remove one by hand, delete it from vault.secrets in the SQL editor:{' '}
          {ops.leftovers.map(l => `${l.secret_name} (${l.attempts} tries, last: ${l.last_error ?? 'unknown'})`).join('; ')}.
        </Callout>
      )}

      <SectionCard title="Listeners" subtitle="Every TM Forum hub, whoever registered it.">
        <TmfListeners listeners={ops.listeners} outbox={ops.outbox} appNames={appNames} showOwner onChanged={() => void reload()} />
      </SectionCard>

      <SectionCard title="Outbox" subtitle="Events waiting, failed after five retries, or dropped because the listener can no longer see them.">
        {ops.outbox.length === 0 ? <EmptyState title="Nothing waiting" message="Every event has been delivered." /> : (
          <Table headers={['Event', 'Resource', 'Listener', 'State', 'Attempts', 'Next try', 'Last error', 'Actions']}>
            {ops.outbox.map(o => (
              <tr key={o.id}>
                <Td>{o.event_type}</Td>
                <Td kind="id">{o.resource_id}</Td>
                <Td clamp title={hubOf.get(o.hub_id)?.callback}>{hubOf.get(o.hub_id)?.callback ?? o.hub_id}</Td>
                <Td kind="status"><StatusPill status={o.state} /></Td>
                <Td kind="num">{o.attempts}</Td>
                <Td kind="date">{o.state === 'pending' ? fmtDateTime(o.next_attempt_at) : '—'}</Td>
                <Td clamp title={o.last_error ?? undefined}>{o.last_error ?? '—'}{o.last_http_status ? ` (${o.last_http_status})` : ''}</Td>
                <Td>
                  <RowActions label={`${o.event_type} ${o.resource_id}`} actions={[
                    o.state === 'failed' && { label: 'Retry', icon: <RefreshCw size={14} />, loading: retrying === o.id, onClick: () => void retry(o.id) },
                  ]} />
                </Td>
              </tr>
            ))}
          </Table>
        )}
      </SectionCard>

      <SectionCard title="Token failures" subtitle="The last day. Five failures for a client id inside ten minutes lock it for ten minutes.">
        {locked.length > 0 && (
          <Callout tone="warning" title={`${locked.length} client${locked.length === 1 ? ' is' : 's are'} locked out`}>
            {locked.map(l => `${l.client_id} until ${fmtDateTime(l.until)}`).join(', ')}
          </Callout>
        )}
        {ops.attempts.length === 0 ? <EmptyState title="No failures" message="No token request has failed in the last day." /> : (
          <Table headers={['When', 'Client', 'Outcome']}>
            {ops.attempts.slice(0, 100).map(a => (
              <tr key={a.id}>
                <Td kind="date">{fmtDateTime(a.attempted_at)}</Td>
                <Td kind="id">{a.client_id}</Td>
                <Td kind="status"><StatusPill status={a.outcome === 'locked' ? 'suspended' : 'failed'} label={a.outcome.replace(/_/g, ' ')} /></Td>
              </tr>
            ))}
          </Table>
        )}
      </SectionCard>
    </div>
  )
}
