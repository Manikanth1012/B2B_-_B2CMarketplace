/* What the account holder can produce when somebody asks them to.
 *
 * A retail customer had no documents at all. Not a thin list — no table, no
 * concept: the agreement they signed, the mandate the bank quotes back at them,
 * the cover certificate they need when the handset goes through a washing
 * machine, none of it existed anywhere they could reach. The seller and the
 * business account both had a document trail and the customer had a bill.
 *
 * Each row says what the document is for in a sentence, because the names
 * alone do not distinguish "the mandate" from "the agreement that mentions the
 * mandate", and the customer opening this is looking for one of them.
 */
import { useState, useEffect } from 'react'
import { FileText, ShieldCheck } from 'lucide-react'
import { loadConsumerDocuments } from '../../lib/evidenceRepo'
import type { ConsumerDocument } from '../../lib/evidenceRepo'
import { EvidenceLink } from '../EvidenceLink'
import type { Viewer } from '../../lib/evidence'
import { Pager, usePaging } from '../Pager'

export function CustomerDocuments({ viewer }: { viewer: Viewer }) {
  const [docs, setDocs] = useState<ConsumerDocument[]>([])
  const [loading, setLoading] = useState(true)
  const [error, setError] = useState<string | null>(null)

  useEffect(() => {
    let live = true
    loadConsumerDocuments().then(r => {
      if (!live) return
      setDocs(r.documents); setError(r.loadError); setLoading(false)
    })
    return () => { live = false }
  }, [])

  /* Hooks before any early return. A `usePaging` below a `if (loading)` is a
     conditional hook, and React responds by rendering nothing at all. */
  const paged = usePaging(docs, { initialSize: 5 })

  if (loading) {
    return <p className="av-hint">Loading your documents…</p>
  }

  if (error) {
    return <p className="av-hint av-hint--danger">{error}</p>
  }

  if (docs.length === 0) {
    return (
      <p className="av-hint">
        Nothing on file yet. Documents appear here as the account collects them — the agreement when it
        opens, a confirmation whenever the plan changes, and a certificate for anything covered.
      </p>
    )
  }

  return (
    <div className="av-form">
      <div className="av-note av-note--info">
        <span className="av-note__icon av-note__icon--info"><ShieldCheck size={16} aria-hidden="true" /></span>
        <p className="av-hint">
          Yours to keep. Every link is signed for a couple of minutes and only works while you are signed in,
          so a link forwarded to somebody else is a dead link by the time they open it.
        </p>
      </div>

      <div className="av-list av-list--tight">
        {paged.rows.map(d => (
          <div key={d.id} className="av-item av-item--center">
            <span className="av-doc-icon"><FileText size={17} aria-hidden="true" /></span>
            <div className="av-item__main">
              <div className="av-item__title">{d.name}</div>
              <div className="av-item__sub">
                {d.category} · {d.issued} · {d.kind} {d.size}
              </div>
              <p className="av-hint av-hint--tight">
                {d.detail}
              </p>
            </div>
            <EvidenceLink viewer={viewer} doc={d} />
          </div>
        ))}
      </div>

      <Pager page={paged} noun="documents" />
    </div>
  )
}
