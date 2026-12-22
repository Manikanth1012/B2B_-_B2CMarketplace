import { Callout } from '../OnboardingJourney'

/* Pieces the Team screen and its Business units card share. */

export function Refusal({ check }: { check: { ok: true; note?: string } | { ok: false; reason: string } }) {
  if (!check.ok) return <Callout tone="danger" title="That is not allowed">{check.reason}</Callout>
  if (check.note) return <Callout tone="info" title="What this does">{check.note}</Callout>
  return null
}

export function Fact({ label, value }: { label: string; value: string }) {
  return (
    <div>
      <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>{label}</div>
      <div style={{ fontSize: 'var(--text-sm)', fontWeight: 600 }}>{value}</div>
    </div>
  )
}
