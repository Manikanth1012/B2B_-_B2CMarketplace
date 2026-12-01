import { useState, useEffect, useCallback } from 'react'
import { Pager, usePaging } from '../Pager'
import { MessageSquareWarning, ThumbsUp, ThumbsDown, FileText } from 'lucide-react'
import { supabase } from '../../lib/supabase'
import {
  SectionCard, EmptyState, Btn, Modal, FormField, TextArea, Select,
  Table, Td, toast, fmtDate, PageHeader,
} from './shared'
import { KpiCard, KpiRow } from '../ui/KpiCard'
import { Callout } from '../OnboardingJourney'
import {
  summarise, bySurface, themes, byPersona, triage, canClose, REASONS, SURFACE_LABEL,
} from '../../lib/contentFeedback'
import type { Feedback, FeedbackState } from '../../lib/contentFeedback'

/* Reader feedback on the marketplace's own words. Never published — it is a
   work queue for whoever owns the content, which is the whole difference
   between this and a product review.

   The useful output is not a satisfaction score. It is which page is failing,
   for whom, and in what way: three facts that together make a ticket somebody
   can pick up, where a percentage makes none. */

const ACTOR = 'Content desk'

export function OperatorContentFeedback() {
  const [items, setItems] = useState<Feedback[] | null>(null)
  const [titles, setTitles] = useState<Record<string, string>>({})
  const [deciding, setDeciding] = useState<Feedback | null>(null)
  const [openOnly, setOpenOnly] = useState(true)

  const reload = useCallback(async () => {
    const [f, kb, cat, prod] = await Promise.all([
      supabase.from('content_feedback').select('*').order('sort_order'),
      supabase.from('kb_articles').select('id,title'),
      supabase.from('categories').select('id,name'),
      supabase.from('products').select('id,name'),
    ])
    setItems((f.data ?? []) as Feedback[])
    setTitles(Object.fromEntries([
      ...((kb.data ?? []) as { id: string; title: string }[]).map(a => [a.id, a.title]),
      ...((cat.data ?? []) as { id: string; name: string }[]).map(c => [c.id, c.name]),
      ...((prod.data ?? []) as { id: string; name: string }[]).map(p => [p.id, p.name]),
    ]))
  }, [])

  useEffect(() => { void reload() }, [reload])

  /* Above the loading guard: `usePaging` is a hook, and a hook after an
     early return runs on some renders and not others. */
  const page = usePaging(bySurface(items ?? []))

  if (!items) return <div className="gov-loading"><div className="spinner" /></div>

  const nameOf = (ref: string) => titles[ref] ?? ref
  const stats = summarise(items)
  const surfaces = bySurface(items)
  const themeRows = themes(items)
  const personas = byPersona(items)
  const shown = triage(openOnly ? items.filter(f => f.state === 'new' || f.state === 'triaged') : items)

  return (
    <div className="gov-page">
      <PageHeader title="Content feedback"
        description="What readers say about the marketplace's own words — help articles, marketplace pages, product descriptions and banner copy" />

      <Callout tone="info">
        This is not a review queue. A review is a buyer's opinion of something a seller sells, and it gets
        published. This is a reader's opinion of something we wrote, and it never does — it is a work list
        for whoever owns the page. Closing an item asks what changed, because a disposition with no account
        of it is a status somebody set to make a number go down.
      </Callout>

      <KpiRow>
        <KpiCard label="Awaiting a decision" value={String(stats.awaiting)}
                 tone={stats.awaiting > 0 ? 'warning' : undefined}
                 context="Undecided, oldest and most misleading first" />
        <KpiCard label="Found it helpful"
                 value={stats.helpfulPct === null ? '—' : `${stats.helpfulPct}%`}
                 context={`${stats.helpful} of ${stats.total} responses`} />
        <KpiCard label="Pages with complaints" value={String(surfaces.filter(s => s.unhelpful > 0).length)}
                 context="Ranked by how many readers each let down" />
        <KpiCard label="Fixed" value={String(stats.actioned)} tone="success"
                 context="Closed with a note saying what changed" />
      </KpiRow>

      {/* Who is unhappy. Sellers are the ones nobody usually asks and the ones
          who read the same six pages until they are fluent. */}
      <SectionCard title="By whose eyes" subtitle="The same page fails different readers differently">
        <div className="gov-tiles">
          {personas.map(p => (
            <div key={p.persona} className="gov-tile">
              <div className="gov-tile__name">{p.persona}</div>
              <div className={`gov-tile__value${(p.helpfulPct ?? 100) < 40 ? ' gov-tile__value--bad' : ''}`}>
                {p.helpfulPct === null ? '—' : `${p.helpfulPct}% helpful`}
              </div>
              <div className="gov-tile__sub">
                {p.total} response{p.total === 1 ? '' : 's'} · {p.awaiting} awaiting
              </div>
            </div>
          ))}
        </div>
      </SectionCard>

      {themeRows.length > 0 && (
        <SectionCard title="What is actually wrong"
                     subtitle="Themes across every complaint, with what each one implies about the fix">
          <div className="gov-stack gov-stack--tight">
            {themeRows.map(t => (
              <div key={t.reason} className="gov-theme">
                <div className="gov-theme__head">
                  <strong className="gov-theme__name">{t.label}</strong>
                  <span className="gov-theme__count">
                    {t.count} of the complaints ({t.pct}%)
                  </span>
                  <span className="gov-card__meta gov-card__meta--end">
                    {t.surfaces.map(s => SURFACE_LABEL[s]).join(' · ')}
                  </span>
                </div>
                <div className="gov-theme__bar">
                  <div style={{ width: `${t.pct}%` }} />
                </div>
                <p className="gov-theme__fix">{t.fix}</p>
              </div>
            ))}
          </div>
        </SectionCard>
      )}

      <SectionCard title="Which content is failing"
                   subtitle="Ranked by readers let down, not by percentage — one unhappy reader out of one is 0% and is not the problem">
        {/* Paged rather than `.slice(0, 12)`, which dropped the thirteenth
            worst-performing piece of content off the end of a table headed
            "which content is failing" and said nothing about having done it. */}
        <><Table headers={['Content', 'Type', 'Responses', 'Complaints', 'Helpful', 'Read by', 'Commonest complaint', 'Open']}>
          {/* One type size across the row (the table's own), so every cell sits
              on the same line; secondary columns are told apart by colour, not
              by shrinking them. Figures are tabular so the columns line up. */}
          {page.rows.map(s => (
            <tr key={`${s.surface}-${s.ref}`}>
              <Td kind="text">
                <strong>{nameOf(s.ref)}</strong>
                <div className="c-sub">{s.ref}</div>
              </Td>
              <Td kind="text" nowrap>{SURFACE_LABEL[s.surface]}</Td>
              <Td kind="num">{s.total}</Td>
              <Td kind="num">
                <strong className={s.unhelpful > 1 ? 'gov-bad' : undefined}>{s.unhelpful}</strong>
              </Td>
              <Td kind="num">{s.helpfulPct === null ? '—' : `${s.helpfulPct}%`}</Td>
              <Td kind="text" clamp={2} title={s.personas.join(', ')}>{s.personas.join(', ')}</Td>
              <Td kind="text" clamp={2} title={s.topReason ? REASONS[s.topReason].label : 'None'}>
                {s.topReason ? REASONS[s.topReason].label : 'None'}
              </Td>
              <Td kind="num">{s.awaiting === 0 ? '—' : s.awaiting}</Td>
            </tr>
          ))}
        </Table>
        <div className="gov-pager"><Pager page={page} noun="pieces of content" /></div></>
      </SectionCard>

      <SectionCard
        title={openOnly ? `The queue (${shown.length})` : `Everything (${shown.length})`}
        subtitle="Undecided first, then whichever misleads readers most, then whoever has waited longest"
        action={
          <label className="gov-check">
            <input type="checkbox" checked={openOnly} onChange={e => setOpenOnly(e.target.checked)} />
            Only what is still open
          </label>
        }>
        {shown.length === 0 ? <EmptyState message="Nothing outstanding" /> : (
          <div className="gov-stack gov-stack--tight">
            {shown.map(f => (
              <div key={f.id} className={`gov-card${f.state === 'new' ? ' gov-card--warning' : ''}`}>
                <div className={`gov-card__head${f.state === 'new' ? ' gov-card__head--warning' : ''}`}>
                  {f.helpful
                    ? <ThumbsUp size={13} className="gov-good" />
                    : <ThumbsDown size={13} className="gov-bad" />}
                  <FileText size={12} className="gov-card__head-icon" />
                  <strong>{nameOf(f.ref)}</strong>
                  <span className="gov-card__meta">
                    {SURFACE_LABEL[f.surface]} · {f.ref}
                  </span>
                  <span className={`gov-pill ${f.helpful ? 'gov-pill--good' : 'gov-pill--bad'}`}>
                    {REASONS[f.reason].label}
                  </span>
                  <span className="gov-card__meta gov-card__meta--end">
                    {f.author} · {f.persona} · {fmtDate(f.submitted)}
                  </span>
                  <span className={`gov-state gov-state--${f.state}`}>{f.state}</span>
                </div>

                {f.comment && (
                  <p className="gov-card__text gov-card__text--sm">
                    “{f.comment}”
                  </p>
                )}

                {f.action_taken && (
                  <div className="gov-card__note">
                    <div className={`gov-card__note-title${f.state === 'declined' ? ' gov-card__note-title--muted' : ''}`}>
                      {f.state === 'declined' ? 'Declined' : 'Fixed'} by {f.reviewed_by}
                      {f.reviewed_at ? ` · ${fmtDate(f.reviewed_at)}` : ''}
                    </div>
                    <div className="c-sub">{f.action_taken}</div>
                  </div>
                )}

                {(f.state === 'new' || f.state === 'triaged') && !f.helpful && (
                  <div className="gov-card__foot gov-card__foot--plain">
                    <span className="gov-card__foot-hint">
                      {REASONS[f.reason].fix}
                    </span>
                    <Btn size="sm" onClick={() => setDeciding(f)}>Close it out</Btn>
                  </div>
                )}
              </div>
            ))}
          </div>
        )}
      </SectionCard>

      {deciding && (
        <CloseDialog
          item={deciding}
          title={nameOf(deciding.ref)}
          onClose={() => setDeciding(null)}
          onSaved={async () => { setDeciding(null); await reload() }}
        />
      )}
    </div>
  )
}

function CloseDialog({ item, title, onClose, onSaved }: {
  item: Feedback; title: string; onClose: () => void; onSaved: () => Promise<void>
}) {
  const [state, setState] = useState<FeedbackState>('actioned')
  const [action, setAction] = useState('')
  const [busy, setBusy] = useState(false)

  const verdict = canClose(state, action)

  return (
    <Modal open onClose={onClose} title={`Close out — ${title}`}
      footer={<>
        <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
        <Btn size="sm" disabled={!verdict.ok || busy} onClick={async () => {
          setBusy(true)
          try {
            const { error } = await supabase.from('content_feedback').update({
              state, action_taken: action.trim(),
              reviewed_by: ACTOR, reviewed_at: new Date().toISOString().slice(0, 10),
            }).eq('id', item.id)
            if (error) { toast(`That did not save: ${error.message}`, 'error'); return }
            toast(state === 'actioned' ? 'Marked as fixed' : 'Declined, with the reason recorded')
            await onSaved()
          } finally { setBusy(false) }
        }}>Save</Btn>
      </>}>
      <div className="gov-form">
        <Callout tone="info" title={REASONS[item.reason].label}>{REASONS[item.reason].fix}</Callout>

        {item.comment && (
          <div className="gov-quote">
            <div className="gov-card__meta">
              {item.author} · {item.persona} · {fmtDate(item.submitted)}
            </div>
            <p className="gov-card__text gov-card__text--sm gov-quote__text">
              “{item.comment}”
            </p>
          </div>
        )}

        <FormField label="Outcome" required>
          <Select value={state} onChange={e => setState(e.target.value as FeedbackState)}>
            <option value="actioned">Fixed — the content changed</option>
            <option value="declined">Declined — no change needed</option>
            <option value="triaged">Triaged — picked up, not done yet</option>
          </Select>
        </FormField>

        <FormField
          label={state === 'declined' ? 'Why it was declined' : 'What changed'}
          required
          hint={state === 'declined'
            ? 'A dismissal with no reason comes back as the same complaint next month.'
            : 'The next person to read this page needs to know it was already fixed once.'}>
          <TextArea value={action} onChange={e => setAction(e.target.value)} rows={3} />
        </FormField>

        {!verdict.ok && <Callout tone="danger">{verdict.reason}</Callout>}
      </div>
    </Modal>
  )
}
