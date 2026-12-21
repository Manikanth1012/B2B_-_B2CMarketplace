import { useEffect, useState } from 'react'
import { Modal, Btn, FormField, TextInput, Select, toast } from '../operator/shared'
import { Callout } from '../OnboardingJourney'
import { loadReorderLists, saveReorderList, NOT_SET_UP } from '../../lib/reorderListsRepo'
import { addProductToLines, nameProblem } from '../../lib/reorderLists'
import type { ReorderLine, ReorderList } from '../../lib/reorderLists'

/* The small dialogs reorder lists share: asking for a name, saving a past
   order or requisition as a list, and putting a product on a list (spec 29). */

/** Asks for a list's name. The same dialog names a new list, renames one and names a copy. */
export function ListNameDialog({ open, title, initial, others, selfId = null, confirmLabel = 'Save', onSubmit, onClose }: {
  open: boolean
  title: string
  initial: string
  others: readonly { id: string; name: string }[]
  selfId?: string | null
  confirmLabel?: string
  /** Resolves to a problem to show, or null when done (the dialog then closes). */
  onSubmit: (name: string) => Promise<string | null>
  onClose: () => void
}) {
  const [name, setName] = useState(initial)
  const [problem, setProblem] = useState<string | null>(null)
  const [busy, setBusy] = useState(false)
  useEffect(() => { if (open) { setName(initial); setProblem(null); setBusy(false) } }, [open, initial])

  const submit = async () => {
    const own = nameProblem(name, others, selfId)
    if (own) { setProblem(own); return }
    setBusy(true)
    const p = await onSubmit(name.trim())
    setBusy(false)
    if (p) setProblem(p); else onClose()
  }

  return (
    <Modal open={open} onClose={onClose} title={title}
      footer={<>
        <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
        <Btn size="sm" disabled={busy} onClick={() => void submit()}>{busy ? 'Saving…' : confirmLabel}</Btn>
      </>}>
      <FormField label="List name" required hint="Shared with everybody on your account.">
        <TextInput value={name} maxLength={80} onChange={e => { setName(e.target.value); setProblem(null) }}
          onKeyDown={e => { if (e.key === 'Enter') { e.preventDefault(); void submit() } }} />
      </FormField>
      <div role="alert">{problem && <Callout tone="danger">{problem}</Callout>}</div>
    </Modal>
  )
}

/** "Save as reorder list" on a past order or a requisition. */
export function SaveAsListButton({ lines, suggested, leftOut = 0, canWrite }: {
  lines: readonly ReorderLine[]
  suggested: string
  /** Bundle parts that were not put on the list, so it can say so. */
  leftOut?: number
  canWrite: boolean
}) {
  const [open, setOpen] = useState(false)
  const [others, setOthers] = useState<{ id: string; name: string }[]>([])
  if (!canWrite || lines.length === 0) return null

  const start = async () => {
    const r = await loadReorderLists()
    if (!r.ok) {
      if (r.missing) { toast(NOT_SET_UP, 'info'); return }
      toast(`Your reorder lists did not load (${r.error}).`, 'error'); return
    }
    setOthers(r.value.map(l => ({ id: l.id, name: l.name })))
    setOpen(true)
  }
  return (
    <>
      <Btn variant="secondary" size="sm" onClick={e => { e.stopPropagation(); void start() }}>Save as reorder list</Btn>
      <ListNameDialog open={open} title="Save as reorder list" initial={suggested} others={others} confirmLabel="Save list"
        onClose={() => setOpen(false)}
        onSubmit={async name => {
          const r = await saveReorderList(null, name, lines)
          if (!r.ok) return r.missing ? NOT_SET_UP : r.error
          toast(`Saved as ${name}. Find it under Reorder lists.${leftOut ? ` ${leftOut} bundle ${leftOut === 1 ? 'part was' : 'parts were'} left off: a bundle is bought again from its own screen.` : ''}`)
          return null
        }} />
    </>
  )
}

const NEW = '__new'

/** "Add to list…" on a product: into one of the account's lists, or a new one. */
export function AddToListDialog({ product, onClose }: { product: { id: string; name: string } | null; onClose: () => void }) {
  const [lists, setLists] = useState<ReorderList[] | null>(null)
  const [pick, setPick] = useState('')
  const [fresh, setFresh] = useState('')
  const [qty, setQty] = useState('1')
  const [problem, setProblem] = useState<string | null>(null)
  const [busy, setBusy] = useState(false)

  useEffect(() => {
    if (!product) return
    let live = true
    setLists(null); setPick(''); setFresh(''); setQty('1'); setProblem(null)
    void loadReorderLists().then(r => {
      if (!live) return
      if (!r.ok) { setProblem(r.missing ? NOT_SET_UP : `Your reorder lists did not load (${r.error}).`); setLists([]); return }
      setLists(r.value)
      setPick(r.value.length ? r.value[0].id : NEW)
    })
    return () => { live = false }
  }, [product])

  if (!product) return null
  const chosen = lists?.find(l => l.id === pick) ?? null
  const q = Number(qty)

  const submit = async () => {
    if (!Number.isInteger(q) || q < 1) { setProblem('Ask for a whole number, at least one.'); return }
    setBusy(true); setProblem(null)
    let r
    let name: string
    if (chosen) {
      name = chosen.name
      r = await saveReorderList(chosen.id, chosen.name, addProductToLines(chosen.lines, product.id, q), chosen.updated_at)
    } else {
      const bad = nameProblem(fresh, lists ?? [])
      if (bad) { setBusy(false); setProblem(bad); return }
      name = fresh.trim()
      r = await saveReorderList(null, name, addProductToLines([], product.id, q))
    }
    setBusy(false)
    if (!r.ok) {
      setProblem(r.missing ? NOT_SET_UP : r.error)
      /* A colleague changed the list: read it again, so the next try adds to what is there now. */
      if (r.conflict) { const again = await loadReorderLists(); if (again.ok) setLists(again.value) }
      return
    }
    toast(`${product.name} added to ${name}.`)
    onClose()
  }

  return (
    <Modal open onClose={onClose} title={`Add ${product.name} to a list`}
      footer={<>
        <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
        <Btn size="sm" disabled={busy || lists === null || (lists.length === 0 && !!problem)} onClick={() => void submit()}>{busy ? 'Adding…' : 'Add to list'}</Btn>
      </>}>
      {lists === null ? <div className="spinner" style={{ margin: '0 auto' }} /> : (
        <>
          <FormField label="List">
            <Select value={pick} onChange={e => setPick(e.target.value)}>
              {lists.map(l => <option key={l.id} value={l.id}>{l.name}</option>)}
              <option value={NEW}>New list…</option>
            </Select>
          </FormField>
          {pick === NEW && (
            <FormField label="New list name" required>
              <TextInput value={fresh} maxLength={80} onChange={e => setFresh(e.target.value)} />
            </FormField>
          )}
          <FormField label="Quantity" required hint={chosen?.lines.some(l => l.product_id === product.id) ? 'It is on this list already; this adds to its quantity.' : undefined}>
            <TextInput inputMode="numeric" value={qty} onChange={e => setQty(e.target.value)} />
          </FormField>
        </>
      )}
      <div role="alert">{problem && <Callout tone="danger">{problem}</Callout>}</div>
    </Modal>
  )
}
