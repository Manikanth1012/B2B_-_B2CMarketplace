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
    return <div className="sx-KnowledgeBase-1"><div className="spinner sx-KnowledgeBase-2"  /></div>
  }

  if (snap.loadError) {
    return (
      <div className="sx-KnowledgeBase-3">
        <strong>The knowledge base could not be loaded.</strong>
        <div className="sx-KnowledgeBase-4">{snap.loadError}</div>
      </div>
    )
  }

  /* ---------- Reader ---------- */
  if (open) {
    const actionable = canAct(open, myRole)
    return (
      <div className="sx-KnowledgeBase-5">
        <Btn variant="secondary" size="sm" onClick={() => setOpen(null)}><ChevronLeft size={14} /> Back to {title}</Btn>
        <SectionCard title={open.title} subtitle={open.summary}>
          <div className="sx-KnowledgeBase-6">
            <div className="sx-KnowledgeBase-7">
              <span className="pill">{kbKind(open.kind).label}</span>
              <span className="sx-KnowledgeBase-8"><Clock size={12} /> {open.mins} min read</span>
              {open.updated && <span>Reviewed {open.updated}</span>}
              {open.tags.map(t => <span key={t} className="pill">{t}</span>)}
            </div>

            {!actionable && (
              <div className="sx-KnowledgeBase-9">
                <AlertTriangle size={14} style={{ verticalAlign: '-2px', marginRight: '6px' }} />
                You can read this, but performing it needs one of: {open.roles.join(', ')}.
              </div>
            )}

            <KbBlocks body={open.body} />

            <KbAssets assets={assetsFor(snap.assets, open.id)} />

            {feedbackAs && (
              <div className="sx-KnowledgeBase-10">
                <div className="sx-KnowledgeBase-11">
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
          <p className="sx-KnowledgeBase-12">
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
    <div className="sx-KnowledgeBase-5">
      <div>
        <h1 className="sx-KnowledgeBase-13">{title}</h1>
        <p className="sx-KnowledgeBase-14">
          {articles.length} articles · {faqCount} common {faqCount === 1 ? 'question' : 'questions'} ·
          {' '}what this console does and why the rules are the way they are
        </p>
      </div>

      <div className="sx-KnowledgeBase-15">
        {([['articles', `Articles (${articles.length})`], ['faqs', `FAQs (${faqCount})`]] as const).map(([id, label]) => (
          <button key={id} onClick={() => setTab(id)} className="sx-KnowledgeBase-16" style={{ fontWeight: tab === id ? 700 : 500, color: tab === id ? 'var(--brand-navy)' : 'var(--text-tertiary)', borderBottom: `2px solid ${tab === id ? 'var(--brand-navy)' : 'transparent'}` }}>{label}</button>
        ))}
      </div>

      <div className="sx-KnowledgeBase-17">
        <div className="sx-KnowledgeBase-18">
          <TextInput value={q} onChange={e => setQ(e.target.value)}
            placeholder={tab === 'faqs' ? 'Search the questions…' : 'Search articles…'} />
        </div>
        {tab === 'articles' && (
          <>
            <div className="sx-KnowledgeBase-19">
              <Select value={kind} onChange={e => setKind(e.target.value)}>
                <option value="">All kinds</option>
                {KB_KINDS.map(k => <option key={k.id} value={k.id}>{k.label}</option>)}
              </Select>
            </div>
            <div className="sx-KnowledgeBase-19">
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
          <div className="sx-KnowledgeBase-20">
            {questions.map(group => (
              <SectionCard key={group.topic} title={group.topic}
                subtitle={`${group.faqs.length} ${group.faqs.length === 1 ? 'question' : 'questions'}`}>
                <div className="sx-KnowledgeBase-21">
                  {group.faqs.map(f => {
                    const article = f.article_id ? articles.find(a => a.id === f.article_id) : null
                    return (
                      <details key={f.id} className="sx-KnowledgeBase-22">
                        <summary className="sx-KnowledgeBase-23">{f.question}</summary>
                        <p className="sx-KnowledgeBase-24">{f.answer}</p>
                        <div className="sx-KnowledgeBase-25">
                          {/* The doorway case: the answer is really an article. */}
                          {article && (
                            <button onClick={() => setOpen(article)} className="sx-KnowledgeBase-26">Read {article.title} →</button>
                          )}
                          {/* Null, not zero, when nobody has voted — "0% helpful"
                              and "nobody has said" are different facts. */}
                          {helpfulness(f) !== null && (
                            <span className="sx-KnowledgeBase-27">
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
          <div className="sx-KnowledgeBase-28">
            {shown.map(a => (
              <button key={a.id} onClick={() => setOpen(a)} className="sx-KnowledgeBase-29">
                <div className="sx-KnowledgeBase-30">
                  <span className="pill">{kbKind(a.kind).label}</span>
                  <span className="sx-KnowledgeBase-12">{a.mins} min</span>
                  {/* Which articles carry a manual or a video, without opening
                      each one to find out. */}
                  {assetsFor(snap.assets, a.id).length > 0 && (
                    <span className="sx-KnowledgeBase-31">
                      <Paperclip size={11} />
                      {assetsFor(snap.assets, a.id).length} download{assetsFor(snap.assets, a.id).length === 1 ? '' : 's'}
                    </span>
                  )}
                </div>
                <div className="sx-KnowledgeBase-32">{a.title}</div>
                <div className="sx-KnowledgeBase-33">{a.summary}</div>
              </button>
            ))}
          </div>
        )}
      </SectionCard>
      )}
    </div>
  )
}
