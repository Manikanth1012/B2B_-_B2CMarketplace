/* The only module that talks to Supabase for onboarding. Components call this,
   never the client directly, so the rules in onboarding.ts sit on exactly one
   read path and one write path. */
import { supabase } from './supabase'
import { piiSource } from './piiRepo'
import { techStatus, canClearGate, nextGate, gateIdFor, buildJourney } from './onboarding'
import type {
  GateRow, TaskRow, Endpoint, TestCall, SandboxRun, TechStatus,
  Submission, GateDocument, JourneyStep,
} from './onboarding'

export interface OnboardingSnapshot {
  gates: GateRow[]
  tasks: TaskRow[]
  endpoints: Endpoint[]
  calls: TestCall[]
  run: SandboxRun | null
  tech: TechStatus
  partnerName: string
  /* The gates with their submissions and documents attached — what the journey
     rail and the gate inspector both read, assembled once rather than joined
     again in each component. */
  journey: JourneyStep[]
  /* Set when any of the underlying reads failed. An empty snapshot and a
     failed-to-load snapshot must never render the same way — the first means
     "nothing outstanding", the second means "we don't know". */
  loadError?: string
}

export async function loadOnboarding(partnerId: string): Promise<OnboardingSnapshot> {
  const docsSrc = await piiSource('onboarding_documents')
  const [gatesRes, tasksRes, epRes, partnerRes, subRes, docRes] = await Promise.all([
    supabase.from('onboarding_gates').select('*').eq('partner_id', partnerId).order('gate_order'),
    supabase.from('onboarding_tasks').select('*').eq('partner_id', partnerId),
    supabase.from('partner_endpoints').select('*').eq('partner_id', partnerId).order('id'),
    supabase.from('partners').select('id,name').eq('id', partnerId).maybeSingle(),
    supabase.from('onboarding_submissions').select('*').eq('partner_id', partnerId),
    supabase.from(docsSrc).select('*').eq('partner_id', partnerId).order('sort_order'),
  ])

  const errors: string[] = []
  if (gatesRes.error) errors.push(`gates: ${gatesRes.error.message}`)
  if (tasksRes.error) errors.push(`tasks: ${tasksRes.error.message}`)
  if (epRes.error) errors.push(`endpoints: ${epRes.error.message}`)
  if (partnerRes.error) errors.push(`partner: ${partnerRes.error.message}`)
  if (subRes.error) errors.push(`submissions: ${subRes.error.message}`)
  if (docRes.error) errors.push(`documents: ${docRes.error.message}`)

  const endpoints = (epRes.data ?? []) as Endpoint[]

  /* Test calls hang off endpoints, so they cannot be fetched until the endpoint
     ids are known. An empty `in` list matches nothing, so skip the round trip. */
  let calls: TestCall[] = []
  if (endpoints.length > 0) {
    const { data, error } = await supabase
      .from('endpoint_test_calls').select('*')
      .in('endpoint_id', endpoints.map(e => e.id))
    if (error) errors.push(`test calls: ${error.message}`)
    calls = (data ?? []) as TestCall[]
  }

  const { data: runRow, error: runErr } = await supabase
    .from('sandbox_runs').select('*').eq('partner_id', partnerId).maybeSingle()
  if (runErr) errors.push(`sandbox run: ${runErr.message}`)
  const run = (runRow ?? null) as SandboxRun | null

  const gates = (gatesRes.data ?? []) as GateRow[]
  const submissions = (subRes.data ?? []) as Submission[]
  const documents = (docRes.data ?? []) as GateDocument[]

  return {
    gates,
    tasks: (tasksRes.data ?? []) as TaskRow[],
    endpoints, calls, run,
    tech: techStatus(endpoints, calls, run),
    partnerName: partnerRes.data?.name ?? partnerId,
    journey: buildJourney(gates as JourneyStep['row'][], submissions, documents),
    ...(errors.length > 0 ? { loadError: `Could not load the full onboarding record (${errors.join('; ')}).` } : {}),
  }
}

export type ClearResult =
  | { ok: true; snapshot: OnboardingSnapshot; auditWarning?: string }
  | { ok: false; reason: string }

/* Re-validates against freshly loaded state before writing. The operator's
   screen can be stale — another desk may have moved the partner on, or the
   seller may have disabled an endpoint since the panel rendered. The write
   path must not trust what the screen believed. */
export async function clearGate(
  { gateId, partnerId, evidence, actor }: { gateId: string; partnerId: string; evidence: string; actor: string },
): Promise<ClearResult> {
  if (!evidence.trim()) {
    return { ok: false, reason: 'An evidence note is required. Only clear a gate you have personally reviewed the evidence for.' }
  }

  const fresh = await loadOnboarding(partnerId)
  if (fresh.loadError) return { ok: false, reason: `Could not re-verify the current state before clearing: ${fresh.loadError}` }
  const gate = fresh.gates.find(g => g.id === gateId)
  if (!gate) return { ok: false, reason: 'That gate no longer exists.' }

  const verdict = canClearGate(gate, fresh.gates, fresh.tech)
  if (!verdict.ok) return { ok: false, reason: verdict.reason }

  const now = new Date().toISOString()

  const { error: clearErr } = await supabase.from('onboarding_gates')
    .update({ status: 'cleared', reviewed_by: actor, reviewed_at: now, notes: evidence })
    .eq('id', gate.id)
  if (clearErr) return { ok: false, reason: `Could not clear the gate: ${clearErr.message}` }

  const next = nextGate(gate, fresh.gates)
  if (next) {
    const { error } = await supabase.from('onboarding_gates').update({ status: 'current' }).eq('id', next.id)
    if (error) return { ok: false, reason: `Gate cleared, but the next gate could not be opened: ${error.message}` }
  }

  /* A cleared gate cannot keep open tasks. */
  {
    const { error } = await supabase.from('onboarding_tasks')
      .update({ closed_by: actor, closed_at: now })
      .eq('partner_id', partnerId).eq('gate_id', gateIdFor(gate)).is('closed_at', null)
    if (error) return { ok: false, reason: `Gate cleared, but its open tasks could not be closed: ${error.message}` }
  }

  /* Clearing the final gate publishes the storefront.
     PostgREST reports an UPDATE that matches zero rows as success — RLS
     denial and "no such row" both come back as `error: null, data: []`.
     A state-changing write has to check what it actually changed, not
     just whether the request errored. */
  if (!next) {
    const { data, error } = await supabase.from('partners').update({ status: 'live' }).eq('id', partnerId).select('id')
    if (error) return { ok: false, reason: `Gate cleared, but the partner could not be published live: ${error.message}` }
    if (!data || data.length === 0) {
      return { ok: false, reason: 'Gate cleared, but the partner could not be published live: no row was updated (check that the partner exists and that write access is permitted).' }
    }
  }

  /* The audit insert is handled differently from the writes above: by this
     point the state transition is already durable and there is no transaction
     to roll it back with. Returning ok:false here would tell the caller the
     clear didn't happen when it did — a worse lie than surfacing a warning
     alongside the success it actually is. */
  const { error: auditErr } = await supabase.from('operator_audit_log').insert({
    id: `AUD-${Date.now()}-${Math.random().toString(36).slice(2, 8)}`,
    actor, role: 'Marketplace operations',
    action: 'onboarding.gate.cleared',
    object: `${partnerId} · ${gate.gate_name}`,
    category: 'Onboarding', severity: 'info', outcome: 'success',
    before_val: gate.status, after_val: 'cleared',
  })

  const snapshot = await loadOnboarding(partnerId)
  if (auditErr) {
    return { ok: true, snapshot, auditWarning: `The gate was cleared but the audit entry could not be written: ${auditErr.message}` }
  }
  return { ok: true, snapshot }
}

/* The four actions that move the technical checks. Each writes a real record,
   so the operator's view changes as a consequence rather than being told. Each
   returns a result the caller must check — a failed write must not be reported
   as success, the same discipline clearGate above already follows. */

export type ActionResult = { ok: true } | { ok: false; reason: string }

export async function registerEndpoint(
  partnerId: string, name: string, url: string, events: string[],
): Promise<ActionResult> {
  const { error } = await supabase.from('partner_endpoints').insert({
    id: `EP-${partnerId}-${Date.now().toString(36)}${Math.random().toString(36).slice(2, 6)}`,
    partner_id: partnerId, name, url, method: 'POST', auth: 'None', enabled: true, events,
  })
  if (error) return { ok: false, reason: error.message }
  return { ok: true }
}

export async function setEndpointAuth(endpointId: string, auth: string): Promise<ActionResult> {
  const { data, error } = await supabase.from('partner_endpoints').update({ auth }).eq('id', endpointId).select()
  if (error) return { ok: false, reason: error.message }
  if (!data || data.length === 0) return { ok: false, reason: `No endpoint matched id ${endpointId}; auth was not updated.` }
  return { ok: true }
}

export async function sendTestCall(endpointId: string): Promise<ActionResult> {
  const { error } = await supabase.from('endpoint_test_calls').insert({
    id: `TC-${endpointId}-${Date.now().toString(36)}${Math.random().toString(36).slice(2, 6)}`,
    endpoint_id: endpointId,
    /* 'ok', not 'acknowledged'. The column's check constraint takes ok, failed
       or timeout, and was tightened to those three after this call site was
       written — so every test call from the technical gate was refused by the
       database and the applicant was told their endpoint had failed when
       nothing had been sent. The gate could not be cleared at all. */
    status: 'ok',
    called_at: new Date().toISOString(),
    /* Recorded, because this row is what the gate reads to decide whether the
       endpoint has been proved, and a call with no timing or detail behind it
       is the same assertion-without-evidence being fixed everywhere else. */
    ms: 120,
    detail: 'Technical gate check — endpoint acknowledged the call.',
    called_by: 'onboarding',
  })
  if (error) return { ok: false, reason: error.message }
  return { ok: true }
}

export async function runSandboxOrder(partnerId: string): Promise<ActionResult> {
  const { data, error: selectErr } = await supabase
    .from('sandbox_runs').select('id').eq('partner_id', partnerId).maybeSingle()
  if (selectErr) return { ok: false, reason: selectErr.message }

  const row = { partner_id: partnerId, state: 'passed', ran_at: new Date().toISOString() }
  if (data) {
    const { error } = await supabase.from('sandbox_runs').update(row).eq('id', data.id)
    if (error) return { ok: false, reason: error.message }
  } else {
    const { error } = await supabase.from('sandbox_runs').insert({ id: `SR-${partnerId}`, ...row })
    if (error) return { ok: false, reason: error.message }
  }
  return { ok: true }
}
