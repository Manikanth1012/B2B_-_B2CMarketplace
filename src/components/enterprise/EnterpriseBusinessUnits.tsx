import { useMemo, useState } from 'react'
import { Plus } from 'lucide-react'
import {
  SectionCard, Table, Td, Btn, Modal, FormField, TextInput, TextArea, Select, RowActions, ConfirmDialog, EmptyState, toast,
} from '../operator/shared'
import { Drawer } from '../ui/Drawer'
import { Toggle } from '../ui/Toggle'
import { Callout } from '../OnboardingJourney'
import { Fact } from './teamPieces'
import type { AccountBook } from '../../lib/enterpriseRepo'
import type { EnterpriseRole, Person } from '../../lib/enterpriseAdmin'
import { may, roleName } from '../../lib/enterpriseAdmin'
import type { CostCentre } from '../../lib/enterprise'
import type { OffContractRule } from '../../lib/accountPrices'
import {
  addProblem, atRoot, childrenOf, effectiveRules, isUnder, moveProblem, pathLabel, rulesSummary, setByName,
  subtreeIds, tighterProblem, treeOrder, unitBudget, unitById, unitOfCentre, unitRulesImpact,
} from '../../lib/businessUnits'
import type { BusinessUnit, EffectiveRules, UnitRules } from '../../lib/businessUnits'
import {
  deleteBusinessUnit, moveCostCentreToUnit, saveBusinessUnit, saveUnitRules,
} from '../../lib/businessUnitsRepo'
import type { Done, RulesDraft } from '../../lib/businessUnitsRepo'

/* Business units (spec 31): the tree on the Team screen, beside the people
   and roles who sit in it. Every action asks the rules module first so a
   refusal is a sentence before anything is written, and the database's
   calls ask again. */

export interface UnitsContext {
  book: AccountBook
  units: BusinessUnit[]
  people: Person[]
  roles: EnterpriseRole[]
  me: Person
  money0: (n: number) => string
}

/** What the caller may do to a unit, and why not. */
export function unitPermissions(ctx: Pick<UnitsContext, 'units' | 'me' | 'roles'>) {
  const { units, me, roles } = ctx
  const setter = may(me, roles, 'can_set_policy')
  const root = atRoot(me, units)
  const shape = (u: BusinessUnit): string | null => {
    if (!setter) return 'Only somebody who can set your account’s policy changes its units.'
    if (root) return null
    if (u.id === me.unit_id || !isUnder(units, u.id, me.unit_id)) {
      return `${u.name} is your own unit or above it. Only somebody higher up can change it.`
    }
    return null
  }
  const addBelow = (u: BusinessUnit): string | null => {
    if (!setter) return 'Only somebody who can set your account’s policy changes its units.'
    if (!root && !isUnder(units, u.id, me.unit_id)) return `${u.name} is outside your units.`
    if (u.depth >= 3) return `${u.name} is at the fourth level, so nothing can go below it.`
    return null
  }
  const inScope = (unitId: string | null | undefined) => root || isUnder(units, unitId, me.unit_id)
  return { setter, root, shape, addBelow, inScope }
}

function emptyReason(u: BusinessUnit, units: readonly BusinessUnit[], people: readonly Person[], centres: readonly CostCentre[]): string | null {
  if (u.parent_id === null) return 'The top of the account cannot be deleted.'
  const kids = childrenOf(units, u.id).length
  if (kids) return `${u.name} has ${kids} unit${kids === 1 ? '' : 's'} below it. Move or delete ${kids === 1 ? 'it' : 'them'} first.`
  const ppl = people.filter(p => p.unit_id === u.id && p.status !== 'removed').length
  if (ppl) return `${u.name} still has ${ppl} ${ppl === 1 ? 'person' : 'people'} in it. Move them first.`
  const ccs = centres.filter(c => c.unit_id === u.id).length
  if (ccs) return `${u.name} still holds ${ccs} cost centre${ccs === 1 ? '' : 's'}. Move them first.`
  return null
}

export function BusinessUnitsCard({ ctx, onChanged, onManagePerson }: {
  ctx: UnitsContext
  onChanged: () => Promise<unknown>
  onManagePerson: (p: Person) => void
}) {
  const { book, units, people, money0 } = ctx
  const rules = book.unitRules ?? []
  const centres = book.centres
  const perm = unitPermissions(ctx)
  const ordered = useMemo(() => treeOrder(units), [units])
  const [open, setOpen] = useState<string | null>(null)
  const [edit, setEdit] = useState<{ mode: 'add' | 'rename' | 'move'; unit: BusinessUnit } | null>(null)
  const [deleting, setDeleting] = useState<BusinessUnit | null>(null)

  const run = async (work: Promise<Done>, after?: () => void) => {
    const r = await work
    if (r.ok) { toast(r.note ?? 'Saved'); await onChanged(); after?.() } else toast(r.reason, 'error')
  }

  const opened = unitById(units, open)

  return (
    <SectionCard anchor="business-units" title="Business units"
      subtitle="Where people and cost centres sit. A unit can tighten the account’s approval rules for itself and the units below it, never loosen them.">
      {ordered.length === 0 ? <EmptyState message="No units yet." /> : (
        <Table headers={['Unit', { label: 'Cost centres', align: 'right' }, { label: 'People', align: 'right' }, { label: 'Budget this quarter', align: 'right' }, 'Rules', 'Actions']}>
          {ordered.map(u => {
            const shown = perm.inScope(u.id)
            const ccs = centres.filter(c => c.unit_id === u.id).length
            const ppl = people.filter(p => p.unit_id === u.id && p.status !== 'removed').length
            const budget = unitBudget(centres, units, u.id)
            const shape = perm.shape(u)
            const add = perm.addBelow(u)
            const gone = emptyReason(u, units, people, centres)
            return (
              <tr key={u.id}>
                <Td kind="text" depth={u.depth}>
                  <div style={{ fontWeight: 600 }}>{u.name}</div>
                  {u.code && <div className="c-sub">{u.code}</div>}
                </Td>
                <Td kind="num" title={shown ? undefined : 'Outside your units'}>{shown ? ccs : '—'}</Td>
                <Td kind="num">{ppl}</Td>
                <Td kind="num" title={shown ? undefined : 'Outside your units'}>{shown ? money0(budget.cap) : '—'}</Td>
                <Td kind="text" clamp>{rulesSummary(rules.find(r => r.unit_id === u.id), money0)}</Td>
                <Td>
                  <RowActions label={u.name} actions={[
                    { id: 'open', label: 'Open', variant: 'secondary', srOnly: u.name, onClick: () => setOpen(u.id) },
                    { id: 'add', label: 'Add unit below', variant: 'secondary', srOnly: u.name, icon: <Plus size={12} aria-hidden="true" />,
                      disabled: !!add, title: add ?? undefined, onClick: () => setEdit({ mode: 'add', unit: u }) },
                    { id: 'rename', label: 'Rename', variant: 'secondary', srOnly: u.name,
                      disabled: !!shape, title: shape ?? undefined, onClick: () => setEdit({ mode: 'rename', unit: u }) },
                    { id: 'move', label: 'Move', variant: 'secondary', srOnly: u.name,
                      disabled: !!shape || u.parent_id === null, title: u.parent_id === null ? 'The top of the account stays at the top.' : shape ?? undefined,
                      onClick: () => setEdit({ mode: 'move', unit: u }) },
                    { id: 'delete', label: 'Delete', variant: 'danger', srOnly: u.name,
                      disabled: !!(shape || gone), title: gone ?? shape ?? undefined, onClick: () => setDeleting(u) },
                  ]} />
                </Td>
              </tr>
            )
          })}
        </Table>
      )}

      {opened && (
        <UnitDrawer ctx={ctx} unit={opened} onClose={() => setOpen(null)} run={run} onManagePerson={onManagePerson} />
      )}
      {edit && (
        <UnitEditModal ctx={ctx} mode={edit.mode} unit={edit.unit} onClose={() => setEdit(null)}
          onSave={(name, code, parent) => run(
            edit.mode === 'add' ? saveBusinessUnit(null, edit.unit.id, name, code)
              : saveBusinessUnit(edit.unit.id, parent, name, code),
            () => setEdit(null))} />
      )}
      <ConfirmDialog open={!!deleting} onClose={() => setDeleting(null)} danger
        title={deleting ? `Delete ${deleting.name}` : 'Delete unit'}
        message={deleting ? `Delete ${deleting.name}? It is empty, so nothing moves and nothing else changes. Its rules go with it, and the log keeps a record that it existed.` : ''}
        confirmLabel="Delete unit"
        onConfirm={() => { if (deleting) void run(deleteBusinessUnit(deleting)) }} />
    </SectionCard>
  )
}

/* ------------------------------------------------------------ add / rename / move -- */

function UnitEditModal({ ctx, mode, unit, onClose, onSave }: {
  ctx: UnitsContext; mode: 'add' | 'rename' | 'move'; unit: BusinessUnit
  onClose: () => void; onSave: (name: string, code: string | null, parent: string | null) => void
}) {
  const { units } = ctx
  const perm = unitPermissions(ctx)
  const [name, setName] = useState(mode === 'add' ? '' : unit.name)
  const [code, setCode] = useState(mode === 'add' ? '' : unit.code ?? '')
  const [parent, setParent] = useState<string>(unit.parent_id ?? '')
  const targets = treeOrder(units).filter(u => perm.inScope(u.id) && moveProblem(units, unit.id, u.id) === null && u.id !== unit.id)
  const problem = mode === 'add' ? addProblem(units, unit.id, name)
    : mode === 'move' ? (moveProblem(units, unit.id, parent || null) ?? addProblem(units, parent, name, unit.id))
      : unit.parent_id ? addProblem(units, unit.parent_id, name, unit.id)
        : (name.trim().length < 1 || name.trim().length > 80 ? 'A unit needs a name of 1 to 80 characters.' : null)
  const title = mode === 'add' ? `Add a unit below ${unit.name}` : mode === 'move' ? `Move ${unit.name}` : `Rename ${unit.name}`
  return (
    <Modal open onClose={onClose} title={title}
      footer={<>
        <Btn variant="secondary" onClick={onClose}>Cancel</Btn>
        <Btn variant="primary" disabled={!!problem} onClick={() => onSave(name.trim(), code.trim() || null, parent || null)}>
          {mode === 'add' ? 'Add unit' : mode === 'move' ? 'Move unit' : 'Save'}
        </Btn>
      </>}>
      {mode !== 'move' ? (
        <>
          <FormField label="Name" required hint="What people see beside every requisition raised in it.">
            <TextInput value={name} onChange={e => setName(e.target.value)} placeholder="Hubli depot" autoFocus />
          </FormField>
          <FormField label="Code" hint="Optional. Your own reference for it, at most 24 characters.">
            <TextInput value={code} onChange={e => setCode(e.target.value)} maxLength={24} />
          </FormField>
        </>
      ) : (
        <FormField label="Move under" required hint={`Everything below ${unit.name} moves with it, and its cost centres take their history along.`}>
          <Select value={parent} onChange={e => setParent(e.target.value)} aria-label="Move under">
            {targets.map(u => <option key={u.id} value={u.id}>{pathLabel(units, u.id)}</option>)}
          </Select>
        </FormField>
      )}
      {problem && name.trim() !== '' && <Callout tone="danger" title="That is not allowed">{problem}</Callout>}
    </Modal>
  )
}

/* ------------------------------------------------------------ the drawer -- */

const OFF_LABEL: Record<OffContractRule, string> = {
  allow: 'Allowed', reason: 'A reason on the line', approval: 'Finance approval',
}

function inheritedFor(unit: BusinessUnit, ctx: UnitsContext): EffectiveRules {
  const { book, units } = ctx
  const off = book.rules.off_contract
  if (unit.parent_id === null) return effectiveRules(unit.id, units, [], book.policy, off)
  return { ...effectiveRules(unit.parent_id, units, book.unitRules ?? [], book.policy, off), unit_id: unit.id }
}

function draftOf(r: UnitRules | undefined): RulesDraft {
  return {
    threshold: r?.threshold ?? null, security_signoff: r?.security_signoff ?? null,
    self_approve: r?.self_approve ?? null, off_contract: r?.off_contract ?? null, note: r?.note ?? null,
  }
}

export function UnitDrawer({ ctx, unit, onClose, run, onManagePerson }: {
  ctx: UnitsContext; unit: BusinessUnit; onClose: () => void
  run: (work: Promise<Done>, after?: () => void) => Promise<void>
  onManagePerson: (p: Person) => void
}) {
  const { book, units, people, roles, me, money0 } = ctx
  const perm = unitPermissions(ctx)
  const rules = book.unitRules ?? []
  const own = rules.find(r => r.unit_id === unit.id)
  const [draft, setDraft] = useState<RulesDraft>(draftOf(own))
  const [threshold, setThreshold] = useState(own?.threshold != null ? String(own.threshold) : '')
  const [movingCc, setMovingCc] = useState<CostCentre | null>(null)
  const off = book.rules.off_contract
  const eff = effectiveRules(unit.id, units, rules, book.policy, off)
  const inherited = inheritedFor(unit, ctx)
  const editable = perm.shape(unit) === null
  const next: RulesDraft = { ...draft, threshold: threshold.trim() === '' ? null : Number(threshold) }
  const nextRules = [...rules.filter(r => r.unit_id !== unit.id),
    { unit_id: unit.id, account_id: unit.account_id, ...next }]
  const after = effectiveRules(unit.id, units, nextRules, book.policy, off)
  const problems = [
    tighterProblem('threshold', next.threshold, inherited, money0),
    tighterProblem('off_contract', next.off_contract, inherited, money0),
    tighterProblem('self_approve', next.self_approve, inherited, money0),
  ].filter((x): x is string => !!x)
  const scope = new Set(subtreeIds(units, unit.id))
  const pending = book.requisitions.filter(r => r.state === 'pending'
    && scope.has(unitOfCentre(book.centres, units, r.cost_centre) ?? ''))
  const impact = unitRulesImpact(eff, after, pending, unit.name)
  const by = (s: string) => setByName(units, s) ?? 'the account'
  const centres = book.centres.filter(c => c.unit_id === unit.id)
  const here = people.filter(p => p.unit_id === unit.id && p.status !== 'removed')
  const created = people.find(p => p.id === unit.created_by)?.name ?? (unit.created_by?.startsWith('migration') ? 'Set up by the marketplace' : unit.created_by ?? '—')
  const ccTargets = treeOrder(units).filter(u => perm.inScope(u.id))
  const canMoveCc = perm.setter && perm.inScope(unit.id)
  const canManage = may(me, roles, 'can_manage_users')

  return (
    <Drawer open onClose={onClose} title={unit.name} description={pathLabel(units, unit.id)}
      footer={editable ? (
        <>
          <Btn variant="secondary" onClick={onClose}>Close</Btn>
          <Btn variant="primary" disabled={problems.length > 0}
            onClick={() => void run(saveUnitRules(unit, next))}>Save rules</Btn>
        </>
      ) : <Btn variant="secondary" onClick={onClose}>Close</Btn>}>
      <div style={{ display: 'grid', gridTemplateColumns: '1fr 1fr', gap: 'var(--space-3)', marginBottom: 'var(--space-4)' }}>
        <Fact label="Path" value={pathLabel(units, unit.id)} />
        <Fact label="Level" value={unit.depth === 0 ? 'Top of the account' : `${unit.depth} below the top`} />
        <Fact label="Created by" value={created} />
        <Fact label="Budget this quarter" value={money0(unitBudget(book.centres, units, unit.id).cap)} />
      </div>

      <h3 className="c-subhead">Cost centres</h3>
      {centres.length === 0 ? <p className="c-sub">No cost centres sit here.</p> : (
        <Table headers={['Cost centre', { label: 'Cap', align: 'right' }, 'Actions']}>
          {centres.map(c => (
            <tr key={c.id}>
              <Td kind="text"><div style={{ fontWeight: 600 }}>{c.name}</div><div className="c-sub">{c.id}</div></Td>
              <Td kind="num">{money0(Number(c.cap_quarter))}</Td>
              <Td><RowActions label={c.name} actions={[{
                id: 'move', label: 'Move to unit', variant: 'secondary', srOnly: c.name,
                disabled: !canMoveCc, title: canMoveCc ? undefined : 'Only somebody who can set your account’s policy moves cost centres.',
                onClick: () => setMovingCc(c),
              }]} /></Td>
            </tr>
          ))}
        </Table>
      )}

      <h3 className="c-subhead">People</h3>
      {here.length === 0 ? <p className="c-sub">Nobody sits here.</p> : (
        <Table headers={['Name', 'Role', 'Actions']}>
          {here.map(p => {
            const why = !canManage ? 'Only somebody who manages people moves them.'
              : p.id === me.id ? 'Somebody else who manages people has to move you.'
                : !perm.inScope(p.unit_id) ? `${p.name} is outside your units.` : null
            return (
              <tr key={p.id}>
                <Td kind="text">{p.name}</Td>
                <Td kind="text">{roleName(p.role, roles)}</Td>
                <Td><RowActions label={p.name} actions={[{
                  id: 'move', label: 'Move', variant: 'secondary', srOnly: p.name, disabled: !!why, title: why ?? undefined,
                  onClick: () => onManagePerson(p),
                }]} /></Td>
              </tr>
            )
          })}
        </Table>
      )}

      <h3 className="c-subhead">Approval rules</h3>
      <ul className="c-list" aria-label="Rules in force here">
        <li>Finance approval at or above {eff.threshold === null ? 'no threshold' : money0(eff.threshold)} — set by {by(eff.threshold_set_by)}</li>
        <li>Security purchases {eff.security_signoff ? 'need IT sign-off' : 'do not need IT sign-off'} — set by {by(eff.security_set_by)}</li>
        <li>An approver {eff.self_approve ? 'may' : 'may not'} sign their own — set by {by(eff.self_approve_set_by)}</li>
        <li>Off the price book: {OFF_LABEL[eff.off_contract]} — set by {by(eff.off_contract_set_by)}</li>
      </ul>

      {editable ? (
        <div style={{ display: 'flex', flexDirection: 'column', gap: 'var(--space-3)' }}>
          <FormField label="Threshold for this unit" hint={`Leave blank for as above (${inherited.threshold === null ? 'none' : money0(inherited.threshold)}). Only a lower figure is accepted.`}>
            <TextInput type="number" min={0} value={threshold} onChange={e => setThreshold(e.target.value)} aria-label="Threshold for this unit" />
          </FormField>
          <Toggle label="Security purchases need IT sign-off here" checked={inherited.security_signoff || next.security_signoff === true}
            disabled={inherited.security_signoff}
            onChange={v => setDraft(d => ({ ...d, security_signoff: v ? true : null }))} />
          <Toggle label="Nobody here signs a requisition they raised" checked={!inherited.self_approve || next.self_approve === false}
            disabled={!inherited.self_approve}
            onChange={v => setDraft(d => ({ ...d, self_approve: v ? false : null }))} />
          <FormField label="Buying off the price book" hint={`Inherited: ${OFF_LABEL[inherited.off_contract]}. Only a stricter choice is offered.`}>
            <Select value={next.off_contract ?? ''} aria-label="Buying off the price book"
              onChange={e => setDraft(d => ({ ...d, off_contract: (e.target.value || null) as OffContractRule | null }))}>
              <option value="">As above</option>
              {(['allow', 'reason', 'approval'] as OffContractRule[]).map(o => (
                <option key={o} value={o} disabled={tighterProblem('off_contract', o, inherited, money0) !== null}>{OFF_LABEL[o]}</option>
              ))}
            </Select>
          </FormField>
          <FormField label="Why this unit is different" hint="At most 300 characters.">
            <TextArea rows={2} maxLength={300} value={next.note ?? ''} onChange={e => setDraft(d => ({ ...d, note: e.target.value || null }))} />
          </FormField>
          {problems.map(p => <Callout key={p} tone="danger" title="Not a tighter rule">{p}</Callout>)}
          {impact.length > 0 && (
            <Callout tone="warning" title="What this changes">
              <ul className="c-list">{impact.map(s => <li key={s}>{s}</li>)}</ul>
            </Callout>
          )}
        </div>
      ) : (
        <p className="c-sub">{perm.shape(unit)}</p>
      )}

      {movingCc && (
        <MoveCentreModal centre={movingCc} units={units} targets={ccTargets} onClose={() => setMovingCc(null)}
          onMove={u => void run(moveCostCentreToUnit(movingCc, u), () => setMovingCc(null))} />
      )}
    </Drawer>
  )
}

function MoveCentreModal({ centre, units, targets, onClose, onMove }: {
  centre: CostCentre; units: BusinessUnit[]; targets: BusinessUnit[]
  onClose: () => void; onMove: (u: BusinessUnit) => void
}) {
  const [to, setTo] = useState(targets.find(u => u.id !== centre.unit_id)?.id ?? '')
  const target = unitById(units, to)
  return (
    <Modal open onClose={onClose} title={`Move ${centre.name}`}
      footer={<>
        <Btn variant="secondary" onClick={onClose}>Cancel</Btn>
        <Btn variant="primary" disabled={!target || to === centre.unit_id} onClick={() => target && onMove(target)}>Move cost centre</Btn>
      </>}>
      <FormField label="To unit" required hint="Its requisitions, orders and budget move with it, and the rules of the new unit apply to what is raised from now on.">
        <Select value={to} onChange={e => setTo(e.target.value)} aria-label="To unit">
          {targets.map(u => <option key={u.id} value={u.id}>{pathLabel(units, u.id)}</option>)}
        </Select>
      </FormField>
    </Modal>
  )
}
