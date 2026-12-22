import { useEffect, useState } from 'react'
import { Table, Td, EmptyState } from './shared'
import { Drawer } from '../ui/Drawer'
import { Callout } from '../OnboardingJourney'
import { useMarket } from '../../lib/MarketContext'
import { loadOperatorUnits } from '../../lib/businessUnitsRepo'
import type { OperatorUnitsBook } from '../../lib/businessUnitsRepo'
import {
  effectiveRules, setByName, treeOrder, unitBudget, unitsWithoutApprover,
} from '../../lib/businessUnits'

/* Operator › Accounts › Units (spec 31): a business account's tree, read
   only. The structure is the company's own configuration, like its roles,
   so the marketplace does not edit it from here. */
export function OperatorUnitsDrawer({ account, onClose }: {
  account: { id: string; company: string; currency: string }
  onClose: () => void
}) {
  const { fmtIn } = useMarket()
  const [book, setBook] = useState<OperatorUnitsBook | null>(null)
  useEffect(() => {
    let live = true
    void loadOperatorUnits(account.id).then(b => { if (live) setBook(b) })
    return () => { live = false }
  }, [account.id])

  const money = (n: number) => fmtIn(n, account.currency)
  const units = book?.units ?? null
  const ordered = units ? treeOrder(units) : []
  const orphans = units && book ? unitsWithoutApprover(units, book.centres, book.people) : []
  const by = (s: string) => (units ? setByName(units, s) : null) ?? 'account'

  return (
    <Drawer open onClose={onClose} title={`Units at ${account.company}`} width="min(760px, 100vw)"
      description="Read only. Each unit's rules are the account's, tightened by the units above it.">
      {!book ? <p role="status" className="c-sub">Loading the units…</p>
        : !units ? <EmptyState message="Business units are not set up on this database yet." />
          : (
            <>
              {book.loadError && <Callout tone="warning" title="Some of this did not load">{book.loadError}</Callout>}
              {orphans.length > 0 && (
                <Callout tone="warning" title="Root approvers decide these">
                  {orphans.map(u => u.name).join(', ')} {orphans.length === 1 ? 'holds' : 'hold'} cost centres but no active approver of {orphans.length === 1 ? 'its' : 'their'} own.
                </Callout>
              )}
              <Table headers={['Unit', { label: 'People', align: 'right' }, { label: 'Cost centres', align: 'right' }, { label: 'Budget this quarter', align: 'right' }, 'Rules in force']}>
                {ordered.map(u => {
                  const eff = effectiveRules(u.id, units, book.rules, book.policy, book.offContract)
                  const people = book.people.filter(p => p.unit_id === u.id && p.status !== 'removed').length
                  const ccs = book.centres.filter(c => c.unit_id === u.id).length
                  return (
                    <tr key={u.id}>
                      <Td kind="text" depth={u.depth}><div style={{ fontWeight: 600 }}>{u.name}</div><div className="c-sub">{u.id}</div></Td>
                      <Td kind="num">{people}</Td>
                      <Td kind="num">{ccs}</Td>
                      <Td kind="num">{money(unitBudget(book.centres, units, u.id).cap)}</Td>
                      <Td kind="text">
                        <div>Threshold {eff.threshold === null ? 'none' : money(eff.threshold)} <span className="c-sub">· {by(eff.threshold_set_by)}</span></div>
                        <div>IT sign-off on security {eff.security_signoff ? 'on' : 'off'} <span className="c-sub">· {by(eff.security_set_by)}</span></div>
                        <div>Self-approval {eff.self_approve ? 'allowed' : 'off'} <span className="c-sub">· {by(eff.self_approve_set_by)}</span></div>
                        <div>Off the price book: {eff.off_contract} <span className="c-sub">· {by(eff.off_contract_set_by)}</span></div>
                      </Td>
                    </tr>
                  )
                })}
              </Table>
              <p className="c-sub">
                {book.people.filter(p => p.status === 'active' && (p.approves_finance || p.approves_it) && p.unit_id === ordered[0]?.id).length} active
                {' '}approvers sit at the top of the account and can decide anything on it.
              </p>
            </>
          )}
    </Drawer>
  )
}
