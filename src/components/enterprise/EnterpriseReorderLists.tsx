import { useState, useEffect, useCallback, useMemo } from 'react'
import { SectionCard, Table, Td, Btn, toast, fmtDate, FormField, TextInput, Select, EmptyState, PageHeader, FieldRow, RowActions } from '../operator/shared'
import { Drawer, ConfirmDialog, StatusBadge } from '../ui'
import { Callout } from '../OnboardingJourney'
import { loadAccount } from '../../lib/enterpriseRepo'
import type { AccountBook } from '../../lib/enterpriseRepo'
import { may } from '../../lib/enterpriseAdmin'
import { useRequisition } from '../../lib/RequisitionContext'
import {
  loadReorderLists, loadProductNames, loadBuyableProducts, saveReorderList, deleteReorderList, addListToRequisition, NOT_SET_UP,
} from '../../lib/reorderListsRepo'
import type { ProductName } from '../../lib/reorderListsRepo'
import { addSummary, copyName, lineProblems } from '../../lib/reorderLists'
import type { AddResult, ReorderList } from '../../lib/reorderLists'
import { ListNameDialog } from './ReorderListDialogs'

/* Reorder lists (spec 29): what the account buys again and again.
 *
 * A list belongs to the account, so colleagues share it. Users who can raise
 * requisitions create, edit and delete; everybody else reads. A list keeps no
 * prices: "Add to requisition" puts the lines in the requisition panel through
 * the same basket as the catalogue's Add button, so the price re-check, the
 * stock flag and cap, approvals and budgets are exactly as they were, and a
 * line that can no longer be bought is named, not replaced.
 *
 * Before the migration is applied the screen says it is not set up yet.
 */

interface Draft { product_id: string; qty: string; cost_centre: string; note: string }

type Naming = { kind: 'new' } | { kind: 'rename'; list: ReorderList } | { kind: 'copy'; list: ReorderList }

export function EnterpriseReorderLists() {
  const [lists, setLists] = useState<ReorderList[] | null>(null)
  const [book, setBook] = useState<AccountBook | null>(null)
  const [names, setNames] = useState<Map<string, ProductName>>(new Map())
  const [problem, setProblem] = useState<string | null>(null)
  const [missing, setMissing] = useState(false)
  const [opened, setOpened] = useState<ReorderList | null>(null)
  const [naming, setNaming] = useState<Naming | null>(null)
  const [deleting, setDeleting] = useState<ReorderList | null>(null)
  const [busy, setBusy] = useState<string | null>(null)
  const [result, setResult] = useState<{ list: string; r: AddResult } | null>(null)
  const req = useRequisition()

  const reload = useCallback(async () => {
    const r = await loadReorderLists()
    if (!r.ok) {
      setMissing(r.missing)
      setProblem(r.missing ? null : `Your reorder lists did not load (${r.error}).`)
      setLists([])
      return
    }
    setMissing(false); setProblem(null)
    setLists(r.value)
    const n = await loadProductNames(r.value.flatMap(l => l.lines.map(x => x.product_id)))
    if (n.ok) setNames(new Map(n.value.map(p => [p.id, p])))
  }, [])
  useEffect(() => { void reload(); void loadAccount().then(setBook) }, [reload])

  const canWrite = !!book && may(book.me, book.roles, 'can_raise')
  const nameOf = (id: string) => names.get(id)?.name ?? id
  const others = useMemo(() => (lists ?? []).map(l => ({ id: l.id, name: l.name })), [lists])

  if (lists === null) {
    return <div style={{ textAlign: 'center', padding: 'var(--space-10)' }}><div className="spinner" style={{ margin: '0 auto' }} /></div>
  }

  const addToRequisition = async (l: ReorderList) => {
    setBusy(l.id); setResult(null)
    /* The panel keeps its basket from this page, so a change still waiting to be
       kept would replace what the database is about to be given. Keep it first,
       and refuse when the basket is not being kept at all. */
    if (!req.keeping()) {
      setBusy(null)
      toast('Your requisition basket is not kept yet, so a list cannot be added to it. Try again in a moment.', 'error')
      return
    }
    await req.sync()
    const r = await addListToRequisition(l.id)
    if (!r.ok) {
      setBusy(null)
      toast(r.missing ? NOT_SET_UP : r.error, 'error')
      return
    }
    /* The database wrote the basket; read it back into the panel. */
    await req.sync()
    setBusy(null)
    setResult({ list: l.name, r: r.value })
    if (r.value.added.length) {
      if (r.value.cost_centre) req.suggestCostCentre(r.value.cost_centre)
      req.setOpen(true)
    }
    toast(addSummary(l.name, r.value), r.value.added.length ? 'success' : 'error')
    void reload()
  }

  const submitName = async (n: Naming, name: string): Promise<string | null> => {
    /* A rename keeps the lines the database has; a copy takes them from a fresh read. */
    let copyOf: ReorderList['lines'] = []
    if (n.kind === 'copy') {
      const fresh = await loadReorderLists()
      if (!fresh.ok) return fresh.missing ? NOT_SET_UP : fresh.error
      const now = fresh.value.find(x => x.id === n.list.id)
      if (!now) return 'That list is no longer there. It may have been deleted.'
      copyOf = now.lines
    }
    const r = n.kind === 'new' ? await saveReorderList(null, name, [])
      : n.kind === 'rename' ? await saveReorderList(n.list.id, name, null)
      : await saveReorderList(null, name, copyOf)
    if (!r.ok) { if (r.conflict) void reload(); return r.missing ? NOT_SET_UP : r.error }
    toast(n.kind === 'rename' ? `Renamed to ${name}.` : n.kind === 'copy' ? `Copied to ${name}.` : `${name} created.`)
    await reload()
    if (n.kind === 'new') {
      const made = (await loadReorderLists())
      if (made.ok) setOpened(made.value.find(l => l.id === r.value.id) ?? null)
    }
    return null
  }

  const remove = async (l: ReorderList) => {
    const r = await deleteReorderList(l.id)
    if (!r.ok) { toast(r.missing ? NOT_SET_UP : r.error, 'error'); return }
    toast(`${l.name} was deleted.`)
    await reload()
  }

  const namingProps = !naming ? null
    : naming.kind === 'new' ? { title: 'New reorder list', initial: '', selfId: null, confirmLabel: 'Create list' }
    : naming.kind === 'rename' ? { title: 'Rename list', initial: naming.list.name, selfId: naming.list.id, confirmLabel: 'Rename' }
    : { title: 'Duplicate list', initial: copyName(naming.list.name, others), selfId: null, confirmLabel: 'Duplicate' }

  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: 'var(--space-5)' }}>
      <PageHeader title="Reorder lists"
        description="What your account buys again and again. A list is shared with your colleagues and keeps no prices: you pay your account's price on the day you use it."
        actions={canWrite && !missing ? <Btn onClick={() => setNaming({ kind: 'new' })}>New list</Btn> : undefined} />

      <div role="alert">{problem && <Callout tone="danger" title="Reorder lists did not load">{problem}</Callout>}</div>
      {missing && <Callout tone="info" title="Reorder lists are not set up yet">{NOT_SET_UP}</Callout>}
      {book && !canWrite && !missing && (
        <Callout tone="info">You can view your account's lists. Only a user who can raise requisitions can change or use them.</Callout>
      )}

      {result && (
        <Callout tone={result.r.skipped.length || !result.r.added.length ? 'warning' : 'success'} title={`From ${result.list}`}>
          <div>{addSummary(result.list, result.r)}</div>
          {result.r.cost_centre && result.r.cost_centres.length === 1 && (
            <div>{result.r.cost_centres[0].name} is suggested as the requisition's cost centre, as every line you added names it. A cost centre you had already chosen is kept.</div>
          )}
          {!result.r.cost_centre && result.r.cost_centres.length > 0 && (
            <div>These lines name {result.r.cost_centres.map(c => c.name).join(', ')} as cost centres. Choose the one this requisition belongs to.</div>
          )}
        </Callout>
      )}

      {!missing && (
        <SectionCard title="Your lists">
          {lists.length === 0 ? (
            <EmptyState message={canWrite
              ? 'No lists yet. Make one with New list, from an order or requisition (Save as reorder list), or from a product in Browse (Add to list).'
              : 'Your account has no reorder lists yet.'} />
          ) : (
            <Table headers={['Name', { label: 'Lines', align: 'right' }, 'Last used', 'Last changed by', 'Actions']}>
              {lists.map(l => (
                <tr key={l.id}>
                  <Td kind="text" clamp>
                    <Btn variant="tertiary" size="sm" onClick={() => setOpened(l)}>{l.name}</Btn>
                  </Td>
                  <Td kind="num">{l.lines.length}</Td>
                  <Td kind="date">{l.last_used_at ? fmtDate(l.last_used_at) : 'Never'}</Td>
                  <Td kind="text">
                    <div>{l.updated_by_name ?? '—'}</div>
                    <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>{fmtDate(l.updated_at)}</div>
                  </Td>
                  <Td>
                    <RowActions label={l.name} actions={[
                      canWrite && { id: 'add', label: 'Add to requisition', srOnly: l.name, variant: 'secondary', loading: busy === l.id,
                        disabled: l.lines.length === 0, title: l.lines.length === 0 ? 'The list has no lines yet.' : undefined,
                        onClick: () => void addToRequisition(l) },
                      { id: 'open', label: canWrite ? 'Edit lines' : 'View lines', srOnly: l.name, onClick: () => setOpened(l) },
                      canWrite && { id: 'rename', label: 'Rename', srOnly: l.name, onClick: () => setNaming({ kind: 'rename', list: l }) },
                      canWrite && { id: 'copy', label: 'Duplicate', srOnly: l.name, onClick: () => setNaming({ kind: 'copy', list: l }) },
                      canWrite && { id: 'delete', label: 'Delete', srOnly: l.name, variant: 'danger', onClick: () => setDeleting(l) },
                    ]} />
                  </Td>
                </tr>
              ))}
            </Table>
          )}
        </SectionCard>
      )}

      {opened && (
        <ListDrawer key={opened.id} list={opened} names={names} nameOf={nameOf} canWrite={canWrite} centres={book?.centres ?? []} market={book?.account?.market ?? null}
          onClose={() => setOpened(null)}
          onSaved={async () => { setOpened(null); await reload() }}
          onConflict={async () => {
            setOpened(null); await reload()
            toast('A colleague changed this list while you had it open. It has been reloaded, so make your change again.', 'error')
          }} />
      )}

      {namingProps && naming && (
        <ListNameDialog open title={namingProps.title} initial={namingProps.initial} others={others}
          selfId={namingProps.selfId} confirmLabel={namingProps.confirmLabel}
          onClose={() => setNaming(null)} onSubmit={name => submitName(naming, name)} />
      )}

      <ConfirmDialog open={!!deleting} danger title="Delete this list?"
        message={deleting ? `Delete ${deleting.name}? Its ${deleting.lines.length} ${deleting.lines.length === 1 ? 'line goes' : 'lines go'} with it. Orders and requisitions already made are not affected.` : ''}
        confirmLabel="Delete list" onClose={() => setDeleting(null)}
        onConfirm={() => { if (deleting) void remove(deleting) }} />
    </div>
  )
}

function ListDrawer({ list, names, nameOf, canWrite, centres, market, onClose, onSaved, onConflict }: {
  list: ReorderList
  names: Map<string, ProductName>
  nameOf: (id: string) => string
  canWrite: boolean
  centres: { id: string; name: string }[]
  market: string | null
  onClose: () => void
  onSaved: () => Promise<void>
  onConflict: () => Promise<void>
}) {
  const [draft, setDraft] = useState<Draft[]>(() => list.lines.map(l => ({
    product_id: l.product_id, qty: String(l.quantity), cost_centre: l.cost_centre ?? '', note: l.note ?? '',
  })))
  const [products, setProducts] = useState<{ id: string; name: string }[]>([])
  const [pick, setPick] = useState('')
  const [problem, setProblem] = useState<string | null>(null)
  const [saving, setSaving] = useState(false)
  useEffect(() => {
    if (!canWrite) return
    void loadBuyableProducts(market).then(r => { if (r.ok) setProducts(r.value) })
  }, [canWrite, market])

  const label = (id: string) => names.get(id)?.name ?? products.find(p => p.id === id)?.name ?? id
  const set = (i: number, patch: Partial<Draft>) => setDraft(d => d.map((x, j) => j === i ? { ...x, ...patch } : x))
  const choices = products.filter(p => !draft.some(d => d.product_id === p.id))

  const add = () => {
    if (!pick) return
    setDraft(d => [...d, { product_id: pick, qty: '1', cost_centre: '', note: '' }])
    setPick('')
  }

  const save = async () => {
    const lines = draft.map(d => ({ product_id: d.product_id, quantity: Number(d.qty), cost_centre: d.cost_centre || null, note: d.note.trim() || null }))
    const bad = lineProblems(lines, label)
    if (bad.length) { setProblem(bad[0].problem); return }
    setSaving(true); setProblem(null)
    const r = await saveReorderList(list.id, list.name, lines, list.updated_at)
    setSaving(false)
    if (!r.ok) {
      if (r.conflict) { await onConflict(); return }
      setProblem(r.missing ? NOT_SET_UP : r.error)
      return
    }
    toast(`${list.name} saved.`)
    await onSaved()
  }

  return (
    <Drawer open onClose={onClose} width="min(720px, 100vw)" title={list.name}
      description={canWrite ? 'Quantities and notes here; prices are your account\'s price when the list is used.' : 'You can view this list.'}
      footer={canWrite ? (
        <>
          <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
          <Btn size="sm" disabled={saving} onClick={() => void save()}>{saving ? 'Saving…' : 'Save list'}</Btn>
        </>
      ) : <Btn variant="secondary" size="sm" onClick={onClose}>Close</Btn>}>
      <div role="alert">{problem && <Callout tone="danger">{problem}</Callout>}</div>
      {draft.length === 0 ? <EmptyState message="No lines yet. Add a product below." /> : (
        <Table headers={['Product', { label: 'Quantity', align: 'right' }, 'Cost centre', 'Note', '']}>
          {draft.map((d, i) => (
            <tr key={d.product_id}>
              <Td kind="text" clamp>
                <div>{label(d.product_id)}</div>
                {names.get(d.product_id) && !names.get(d.product_id)!.live && <StatusBadge tone="warning">Retired</StatusBadge>}
              </Td>
              <Td kind="num">
                {canWrite
                  ? <TextInput aria-label={`Quantity of ${label(d.product_id)}`} inputMode="numeric" value={d.qty} style={{ width: 'calc(var(--space-20) + var(--space-4))', textAlign: 'right' }}
                      onChange={e => set(i, { qty: e.target.value })} />
                  : d.qty}
              </Td>
              <Td kind="text">
                {canWrite
                  ? <Select aria-label={`Cost centre for ${label(d.product_id)}`} value={d.cost_centre} onChange={e => set(i, { cost_centre: e.target.value })}>
                      <option value="">None</option>
                      {centres.map(c => <option key={c.id} value={c.id}>{c.name}</option>)}
                    </Select>
                  : (centres.find(c => c.id === d.cost_centre)?.name ?? '—')}
              </Td>
              <Td kind="text">
                {canWrite
                  ? <TextInput aria-label={`Note for ${label(d.product_id)}`} value={d.note} maxLength={200} onChange={e => set(i, { note: e.target.value })} />
                  : (d.note || '—')}
              </Td>
              <Td>
                {canWrite && <RowActions label={label(d.product_id)} actions={[{
                  id: 'remove', label: 'Remove', srOnly: label(d.product_id), variant: 'danger',
                  onClick: () => setDraft(x => x.filter((_, j) => j !== i)),
                }]} />}
              </Td>
            </tr>
          ))}
        </Table>
      )}
      {canWrite && (
        <div style={{ marginTop: 'var(--space-4)' }}>
          <FieldRow className="c-field-row--form">
            <FormField label="Add a product">
              <Select value={pick} onChange={e => setPick(e.target.value)}>
                <option value="">Choose…</option>
                {choices.map(p => <option key={p.id} value={p.id}>{p.name}</option>)}
              </Select>
            </FormField>
            <Btn variant="secondary" disabled={!pick} onClick={add}>Add</Btn>
          </FieldRow>
        </div>
      )}
      {list.updated_by_name && (
        <p style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', marginTop: 'var(--space-3)' }}>
          Last changed by {list.updated_by_name} on {fmtDate(list.updated_at)}.
        </p>
      )}
    </Drawer>
  )
}
