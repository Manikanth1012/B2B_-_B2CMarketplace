import { KbBlocks } from './KbBlocks'
import { useState, useEffect, useCallback } from 'react'
import { ChevronLeft, Clock, Paperclip, TriangleAlert as AlertTriangle } from 'lucide-react'
import { SectionCard, EmptyState, Btn, TextInput, Select, Modal, FormField, TextArea, toast } from './operator/shared'
import { loadKb, raiseContentFeedback } from '../lib/kbRepo'
import type { KbSnapshot } from '../lib/kbRepo'
import {
  KB_KINDS, kbKind, filterArticles, allTags, canAct, assetsFor,
  faqsByTopic, searchFaqs, helpfulness, visibleTo,
} from '../lib/kb'
import type { KbArticle } from '../lib/kb'
import { KbAssets } from './KbAssets'
import type { Persona } from '../types/view'

export function KnowledgeBase({ persona, title, myRole = null, feedbackAs, previewAs }: {
  persona: Persona
  title: string
  /**
   * Set only by the operator, previewing somebody else's knowledge base.
   *
   * Every other caller can leave this alone: RLS already returns exactly what
   * that reader may see, so filtering again would be the same rule stated
   * twice. The operator is the exception — their policy hands them every row,
   * including drafts and pieces addressed to named readers — so a preview has
   * to apply the narrowing here or it shows the operator's view wearing
   * somebody else's label.
   */
  previewAs?: { persona: string; holderIds: string[] }
  /* Not yet supplied by any caller — App.tsx renders all four consoles without it, and
     Session (src/types/view.ts) carries no current-role field to source it from. Until
     that plumbing exists this is always null, so canAct() always returns true and the
     "you can read this, but performing it needs role X" banner below is unreachable. */
  myRole?: string | null
  /* Omitted for the operator: they are the queue. */
  feedbackAs?: { actor: string; org: string }
}) {
  const [snap, setSnap] = useState<KbSnapshot | null>(null)
  const [loading, setLoading] = useState(true)
  const [kind, setKind] = useState('')
  const [tag, setTag] = useState('')
  const [q, setQ] = useState('')
  const [tab, setTab] = useState<'articles' | 'faqs'>('articles')
  const [open, setOpen] = useState<KbArticle | null>(null)
  const [fbFor, setFbFor] = useState<KbArticle | null>(null)
  const [note, setNote] = useState('')

  const load = useCallback(async () => { setSnap(await loadKb(persona)) }, [persona])
  useEffect(() => { load().then(() => setLoading(false)) }, [load])

  if (loading || !snap) {
    return <div className="c-center c-p-10"><div className="spinner c-auto-x"  /></div>
  }

  if (snap.loadError) {
    return (
      <div className="kb-error">
        <strong>The knowledge base could not be loaded.</strong>
        <div className="c-text-sm c-mt-1">{snap.loadError}</div>
      </div>
    )
  }

  /* ---------- Reader ---------- */
  if (open) {
    const actionable = canAct(open, myRole)
    return (
      <div className="c-col c-gap-5">
        <Btn variant="secondary" size="sm" onClick={() => setOpen(null)}><ChevronLeft size={14} /> Back to {title}</Btn>
        <SectionCard title={open.title} subtitle={open.summary}>
          <div className="kb-pad">
            <div className="pd-review__head c-text-xs c-text-subtle">
              <span className="pill">{kbKind(open.kind).label}</span>
              <span className="c-inline-flex c-items-center c-gap-1"><Clock size={12} /> {open.mins} min read</span>
              {open.updated && <span>Reviewed {open.updated}</span>}
              {open.tags.map(t => <span key={t} className="pill">{t}</span>)}
            </div>

            {!actionable && (
              <div className="kb-warn">
                <AlertTriangle size={14} style={{ verticalAlign: '-2px', marginRight: '6px' }} />
                You can read this, but performing it needs one of: {open.roles.join(', ')}.
              </div>
            )}

            <KbBlocks body={open.body} />

            <KbAssets assets={assetsFor(snap.assets, open.id)} />

            {feedbackAs && (
              <div className="kb-divider">
                <div className="c-text-xs c-text-subtle c-mb-2">
                  Wrong, missing or unclear? Tell us — the articles that fail are the ones worth finding.
                </div>
                <Btn size="sm" variant="secondary" onClick={() => { setFbFor(open); setNote('') }}>This did not answer my question</Btn>
              </div>
            )}

          </div>
        </SectionCard>

        <Modal open={!!fbFor} onClose={() => setFbFor(null)} title="Tell us what is wrong"
          footer={<>
            <Btn variant="secondary" size="sm" onClick={() => setFbFor(null)}>Cancel</Btn>
            <Btn size="sm" onClick={async () => {
              if (!fbFor || !feedbackAs) return
              const res = await raiseContentFeedback({ article: fbFor, actor: feedbackAs.actor, org: feedbackAs.org, note })
              if (!res.ok) { toast(res.reason, 'error'); return }
              setFbFor(null)
              toast(`Thanks — logged as ${res.ticketId}. We review content feedback separately from support.`)
            }}>Send</Btn>
          </>}>
          <FormField label={`About: ${fbFor?.title ?? ''}`} required>
            <TextArea value={note} onChange={e => setNote(e.target.value)} placeholder="What did you expect to find?" />
          </FormField>
          <p className="c-text-xs c-text-subtle">
            This goes to the team that maintains these articles, not to support. You will get a reference, not a case to track.
          </p>
        </Modal>
      </div>
    )
  }

  /* ---------- List ---------- */
  /* In preview the operator holds every row, so the narrowing their reader's
     policy would have done is applied here. Outside preview this is the
     identity function — RLS has already done it. */
  const visible = <T extends { personas: string[]; status: typeof snap.articles[number]['status']; audience_ids?: string[] }>(
    rows: readonly T[],
  ): T[] => previewAs ? rows.filter(r => visibleTo(r, previewAs.persona, previewAs.holderIds)) : [...rows]

  const articles = visible(snap.articles)
  const faqs = visible(snap.faqs)

  const shown = filterArticles(articles, { kind: kind || undefined, tag: tag || undefined, q })
  const tags = allTags(articles)
  /* The FAQ tab searches on the same box. Two search fields on one screen is
     two places to have typed the thing you were looking for. */
  const questions = faqsByTopic(searchFaqs(faqs, q))
  const faqCount = faqs.length

  return (
    <div className="c-col c-gap-5">
      <div>
        <h1 className="c-text-2xl c-text-ink c-w-800">{title}</h1>
        <p className="c-text-sm c-text-subtle c-mt-1">
          {articles.length} articles · {faqCount} common {faqCount === 1 ? 'question' : 'questions'} ·
          {' '}what this console does and why the rules are the way they are
        </p>
      </div>

      <div className="kb-tabs">
        {([['articles', `Articles (${articles.length})`], ['faqs', `FAQs (${faqCount})`]] as const).map(([id, label]) => (
          <button key={id} onClick={() => setTab(id)} className="kb-tab" style={{ fontWeight: tab === id ? 700 : 500, color: tab === id ? 'var(--brand-navy)' : 'var(--text-tertiary)', borderBottom: `2px solid ${tab === id ? 'var(--brand-navy)' : 'transparent'}` }}>{label}</button>
        ))}
      </div>

      <div className="kb-filters">
        <div className="pd-score__bars">
          <TextInput value={q} onChange={e => setQ(e.target.value)}
            placeholder={tab === 'faqs' ? 'Search the questions…' : 'Search articles…'} />
        </div>
        {tab === 'articles' && (
          <>
            <div className="kb-select">
              <Select value={kind} onChange={e => setKind(e.target.value)}>
                <option value="">All kinds</option>
                {KB_KINDS.map(k => <option key={k.id} value={k.id}>{k.label}</option>)}
              </Select>
            </div>
            <div className="kb-select">
              <Select value={tag} onChange={e => setTag(e.target.value)}>
                <option value="">All topics</option>
                {tags.map(t => <option key={t} value={t}>{t}</option>)}
              </Select>
            </div>
          </>
        )}
      </div>

      {tab === 'faqs' && (
        questions.length === 0 ? <EmptyState message="No question matches that" /> : (
          <div className="c-vstack">
            {questions.map(group => (
              <SectionCard key={group.topic} title={group.topic}
                subtitle={`${group.faqs.length} ${group.faqs.length === 1 ? 'question' : 'questions'}`}>
                <div className="kb-answer">
                  {group.faqs.map(f => {
                    const article = f.article_id ? articles.find(a => a.id === f.article_id) : null
                    return (
                      <details key={f.id} className="kb-qa">
                        <summary className="kb-q">{f.question}</summary>
                        <p className="kb-a">{f.answer}</p>
                        <div className="c-cluster--loose c-items-center c-mt-2">
                          {/* The doorway case: the answer is really an article. */}
                          {article && (
                            <button onClick={() => setOpen(article)} className="kb-link">Read {article.title} →</button>
                          )}
                          {/* Null, not zero, when nobody has voted — "0% helpful"
                              and "nobody has said" are different facts. */}
                          {helpfulness(f) !== null && (
                            <span className="c-text-xs c-text-muted">
                              {helpfulness(f)}% of {f.asked.toLocaleString()} readers found this helpful
                            </span>
                          )}
                        </div>
                      </details>
                    )
                  })}
                </div>
              </SectionCard>
            ))}
          </div>
        )
      )}

      {tab === 'articles' && (

      <SectionCard title="Articles" subtitle={shown.length === articles.length ? undefined : `${shown.length} of ${articles.length} shown`}>
        {shown.length === 0 ? <EmptyState message="Nothing matches that search" /> : (
          <div className="c-vstack--tight c-p-3">
            {shown.map(a => (
              <button key={a.id} onClick={() => setOpen(a)} className="kb-card">
                <div className="c-row c-mb-1">
                  <span className="pill">{kbKind(a.kind).label}</span>
                  <span className="c-text-xs c-text-subtle">{a.mins} min</span>
                  {/* Which articles carry a manual or a video, without opening
                      each one to find out. */}
                  {assetsFor(snap.assets, a.id).length > 0 && (
                    <span className="c-text-xs c-text-accent c-w-600 c-inline-flex c-items-center c-gap-1">
                      <Paperclip size={11} />
                      {assetsFor(snap.assets, a.id).length} download{assetsFor(snap.assets, a.id).length === 1 ? '' : 's'}
                    </span>
                  )}
                </div>
                <div className="c-text-sm c-text-ink c-w-700">{a.title}</div>
                <div className="kb-meta">{a.summary}</div>
              </button>
            ))}
          </div>
        )}
      </SectionCard>
      )}
    </div>
  )
}
