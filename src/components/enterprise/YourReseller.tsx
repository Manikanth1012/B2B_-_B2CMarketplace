/* Business › Company (spec 35): "Your reseller: Beacon Reseller Co, since …",
   with "Ask to end", which opens a support ticket to the desk. Nothing shows
   without a reseller, or before the migration. */
import { useEffect, useState } from 'react'
import { Btn, fmtDate, toast } from '../operator/shared'
import { ConfirmDialog } from '../ui/ConfirmDialog'
import { Fact } from './teamPieces'
import { loadAccountReseller } from '../../lib/resellerRepo'
import { loadSupport, raiseTicket } from '../../lib/supportRepo'

export function YourReseller({ accountId, org, raisedBy, memberId }: {
  accountId: string; org: string; raisedBy: string; memberId: string | null
}) {
  const [r, setR] = useState<{ reseller: string; since: string; ends_on: string } | null>(null)
  const [asking, setAsking] = useState(false)
  useEffect(() => {
    let live = true
    void loadAccountReseller().then(x => { if (live) setR(x && x !== 'none' ? x : null) })
    return () => { live = false }
  }, [])
  if (!r) return null

  const ask = async () => {
    const book = await loadSupport()
    const category = book.categories.find(c => c.id === 'account')?.id ?? book.categories[0]?.id ?? 'account'
    const res = await raiseTicket({
      draft: { subject: `End our reseller relationship with ${r.reseller}`, category,
        note: `We would like our assignment to ${r.reseller} (since ${fmtDate(r.since)}) to end.`, ref: null },
      book, persona: 'enterprise', raisedBy, org, accountId, memberId, channel: 'Enterprise portal',
    })
    toast(res.ok ? 'Asked: the desk will reply on Support' : res.reason, res.ok ? 'success' : 'error')
  }

  return (
    <div className="c-stack">
      <Fact label="Your reseller" value={`${r.reseller}, since ${fmtDate(r.since)}`} />
      <div><Btn variant="secondary" size="sm" onClick={() => setAsking(true)}>Ask to end</Btn></div>
      <ConfirmDialog open={asking} onClose={() => setAsking(false)} onConfirm={() => { void ask() }}
        title="Ask to end your reseller relationship?" confirmLabel="Ask the desk" danger
        message={`A ticket goes to the marketplace desk. Until it is ended, orders you place stay attributed to ${r.reseller}; your prices are never affected.`} />
    </div>
  )
}
