import { useCallback, useEffect, useMemo, useRef, useState } from 'react'
import type { ReactNode } from 'react'
import { Tabs } from '../ui/Tabs'
import { StatusBadge } from '../ui/StatusBadge'
import { Callout } from '../OnboardingJourney'
import {
  Btn, ConfirmDialog, EmptyState, FilterBar, FormField, Modal, RowActions, SectionCard, Select, Table, Td,
  TextArea, toast,
} from './shared'
import { StepDrawer, DocumentDrawer } from './RequirementDrawers'
import type { DocumentFields, StepFields } from './RequirementDrawers'
import { ApplicantPreview, DiffTable, DocumentBadges, PublishModal } from './RequirementPublish'
import { dueDay } from '../OnboardingFollowups'
import {
  AUDIENCES, DEFAULT_MARKET, applicantView, canRemoveStep, diffVersions, marketName, move, validateVersion,
} from '../../lib/onboardingRequirements'
import type { Audience, PublishedSet, RequirementDocument, RequirementStep, RequirementVersion } from '../../lib/onboardingRequirements'
import {
  addDocument, addStep, closeFollowup, createDraft, discardDraft, listFollowups, listSets, listTemplates,
  listVersions, loadVersion, publishVersion, removeDocument, removeStep, retireVersion, saveOrder,
  updateDocument, updateStep,
} from '../../lib/onboardingRequirementsRepo'
import type { Followup, LoadedVersion, RequirementTemplate } from '../../lib/onboardingRequirementsRepo'
import { loadMarkets } from '../../lib/partnerApplicationRepo'

/* Onboarding › Requirements (spec 21, migration 20261201100000): which steps
   and documents each audience is asked, per market, versioned. A market with
   no rules of its own uses Default. A change is made in a draft, compared
   with what is published (and with Default), previewed as the applicant would
   see it, and published with an audited note. Published versions never
   change; a market's own can be retired, and it falls back to Default. */

const AUDIENCE_LABEL: Record<Audience, string> = { seller: 'Sellers', business: 'Businesses', shopper: 'Shoppers', reseller: 'Resellers' }
const MIGRATION = '20261201100000'

type Sub = 'rules' | 'versions' | 'followups'

/* Focus survives a reorder: React may move the pressed button's node, which
   drops focus, so it is put back by id once the list has re-rendered. */
const refocus = (id: string) => requestAnimationFrame(() => document.getElementById(id)?.focus())

/** Up / Down that stay focusable at the ends (aria-disabled, not disabled), so focus is never lost. */
function MoveButtons({ idBase, label, first, last, onMove }: {
  idBase: string
  label: string
  first: boolean
  last: boolean
  onMove: (dir: -1 | 1, id: string) => void
}) {
  const btn = (dir: -1 | 1, at: boolean, text: string) => {
    const id = `${idBase}-${dir < 0 ? 'up' : 'down'}`
    return (
      <Btn id={id} variant="tertiary" size="sm" aria-disabled={at || undefined}
        title={at ? (dir < 0 ? 'Already first' : 'Already last') : undefined}
        onClick={e => { e.stopPropagation(); if (at) return; onMove(dir, id) }}>
        {text}<span className="sr-only"> {label}</span>
      </Btn>
    )
  }
  return <>{btn(-1, first, 'Up')}{btn(1, last, 'Down')}</>
}

export function RequirementsTab() {
  const [audience, setAudience] = useState<Audience>('seller')
  const [market, setMarket] = useState<string>(DEFAULT_MARKET)
  const [sub, setSub] = useState<Sub>('rules')
  const [sets, setSets] = useState<PublishedSet[] | null>(null)
  const [markets, setMarkets] = useState<{ code: string; name: string }[]>([])
  const [templates, setTemplates] = useState<RequirementTemplate[]>([])
  const [missing, setMissing] = useState(false)
  const [loadError, setLoadError] = useState<string | null>(null)

  const [versions, setVersions] = useState<RequirementVersion[]>([])
  const [own, setOwn] = useState<LoadedVersion | null>(null)
  const [dflt, setDflt] = useState<LoadedVersion | null>(null)
  const [draft, setDraft] = useState<LoadedVersion | null>(null)
  const [editing, setEditing] = useState(false)
  const [busy, setBusy] = useState(false)

  const reloadSets = useCallback(async () => {
    const [s, m, t] = await Promise.all([listSets(), loadMarkets(), listTemplates()])
    setMarkets(m)
    if (!s.ok) {
      setMissing(s.missing)
      setLoadError(s.missing ? null : s.error)
      setSets([])
      return [] as PublishedSet[]
    }
    setMissing(false)
    setLoadError(null)
    setSets(s.value)
    setTemplates(t.ok ? t.value : [])
    return s.value
  }, [])

  useEffect(() => { void reloadSets() }, [reloadSets])

  const set = sets?.find(s => s.audience === audience && s.market === market) ?? null
  const isDefault = market === DEFAULT_MARKET
  const mName = marketName(market, markets)

  /* Only the latest pick's answers land: switching market while one is still
     loading must not paint the old market's versions over the new one's. */
  const latest = useRef(0)
  const loadSelection = useCallback(async (all: PublishedSet[]) => {
    const ticket = ++latest.current
    const stale = () => ticket !== latest.current
    const mine = all.find(s => s.audience === audience && s.market === market) ?? null
    const def = all.find(s => s.audience === audience && s.market === DEFAULT_MARKET) ?? null
    const [vs, o, d] = await Promise.all([
      mine ? listVersions(mine.id) : Promise.resolve(null),
      mine?.published ? loadVersion(mine.published) : Promise.resolve(null),
      def?.published ? loadVersion(def.published) : Promise.resolve(null),
    ])
    if (stale()) return
    const list = vs && vs.ok ? vs.value : []
    setVersions(list)
    setOwn(o && o.ok ? o.value : null)
    setDflt(d && d.ok ? d.value : null)
    const open = list.find(v => v.state === 'draft')
    const dr = open ? await loadVersion(open.id) : null
    if (stale()) return
    setDraft(dr && dr.ok ? dr.value : null)
    const failed = [vs, o, d, dr].find(r => r && !r.ok)
    if (failed && !failed.ok) setLoadError(failed.error)
  }, [audience, market])

  /* A new pick loads its versions; a reload after a change does that itself
     (refresh), so the sets changing is not what triggers it. */
  const setsRef = useRef<PublishedSet[] | null>(null)
  setsRef.current = sets
  const ready = sets !== null && !missing
  useEffect(() => {
    setEditing(false)
    if (ready && setsRef.current) void loadSelection(setsRef.current)
  }, [ready, loadSelection])

  const refresh = useCallback(async () => {
    const all = await reloadSets()
    await loadSelection(all)
  }, [reloadSets, loadSelection])

  /* ------------------------------------------------------------- drafting -- */

  const startDraft = async (template: string | null) => {
    setBusy(true)
    const r = await createDraft({ audience, market, template })
    setBusy(false)
    if (!r.ok) { toast(`The draft was not made: ${r.error}`, 'error'); return }
    toast(template ? 'Draft made from the template. Check every document before publishing.' : 'Draft made')
    await refresh()
    setEditing(true)
  }

  const edit = async () => {
    if (draft) { setEditing(true); return }
    await startDraft(null)
  }

  if (sets === null) {
    return <div className="op-req__pad"><div className="spinner op-req__spin" /></div>
  }

  if (missing) {
    return (
      <Callout tone="info" title="Requirements by market are not set up yet">
        Onboarding steps and documents by market arrive with migration {MIGRATION}. Until it is applied, every
        seller and business is asked the one global list, and the rest of this screen works as before.
      </Callout>
    )
  }

  const published = own ?? (isDefault ? null : dflt)
  const inherited = !isDefault && !own
  const marketTemplates = templates.filter(t => t.audience === audience && t.market === market)

  return (
    <div className="op-req">
      <FilterBar ariaLabel="Whose requirements">
        <Select aria-label="Audience" value={audience} onChange={e => { setAudience(e.target.value as Audience) }}>
          {AUDIENCES.map(a => <option key={a} value={a}>{AUDIENCE_LABEL[a]}</option>)}
        </Select>
        <Select aria-label="Market" value={market} onChange={e => setMarket(e.target.value)}>
          <option value={DEFAULT_MARKET}>Default</option>
          {markets.map(m => <option key={m.code} value={m.code}>{m.name}</option>)}
        </Select>
      </FilterBar>

      {loadError && <Callout tone="danger" title="Some of the requirements did not load">{loadError}</Callout>}

      <Tabs ariaLabel="Requirements" panelIdPrefix="op-req-panel-" value={sub} onChange={id => setSub(id as Sub)}
        tabs={[{ id: 'rules', label: 'Rules' }, { id: 'versions', label: 'Versions' }, { id: 'followups', label: 'Follow-ups' }]} />

      <div id={`op-req-panel-${sub}`} role="tabpanel" aria-labelledby={`op-req-panel-${sub}-tab`} className="op-req">
        {sub === 'rules' && (
          <>
            {inherited && (
              <Callout tone="info" title={`${mName} uses Default`}>
                <p className="op-req__p">
                  {AUDIENCE_LABEL[audience]} in {mName} are asked Default’s rules
                  {dflt ? ` (version ${dflt.version.version})` : ''}.
                  {draft ? ' A draft of its own is open; it applies once published.' : ' Rules of its own start as a copy of Default.'}
                </p>
                {!draft && (
                  <div className="op-req__actions">
                    <Btn size="sm" loading={busy} onClick={() => { void startDraft(null) }}>Create rules for this market</Btn>
                    {marketTemplates.map(t => (
                      <Btn key={t.id} size="sm" variant="secondary" disabled={busy} title={t.note}
                        onClick={() => { void startDraft(t.id) }}>
                        Start from template<span className="sr-only">: {t.name}</span>
                      </Btn>
                    ))}
                  </div>
                )}
                {!draft && marketTemplates.length > 0 && (
                  <p className="op-req__p op-req__sub">
                    A template loads typical documents for {mName} as a draft. It is never published by itself.
                  </p>
                )}
              </Callout>
            )}

            {(draft || marketTemplates.length > 0) && (
              <Callout tone="warning">Check every document against current regulation before publishing.</Callout>
            )}

            {editing && draft ? (
              <DraftEditor
                draft={draft} audience={audience} marketLabel={mName} isDefault={isDefault}
                published={own} defaultVersion={isDefault ? null : dflt}
                onChanged={refresh}
                onClose={() => setEditing(false)}
              />
            ) : (
              <SectionCard
                title={published ? `Version ${published.version.version} · published${inherited ? ' (Default)' : ''}` : 'Nothing published'}
                subtitle={published?.version.effective_from ? `In effect since ${dueDay(published.version.effective_from)}` : undefined}
                action={inherited && !draft ? undefined : (
                  /* A market that uses Default starts its own rules from the callout above. */
                  <Btn size="sm" variant={draft ? 'primary' : 'secondary'} loading={busy} onClick={() => { void edit() }}>
                    {draft ? `Continue draft (version ${draft.version.version})` : 'Edit'}
                  </Btn>
                )}>
                {published
                  ? <ContentView content={published.content} audience={audience} />
                  : <EmptyState message="No version is published for this audience yet." />}
              </SectionCard>
            )}
          </>
        )}

        {sub === 'versions' && (
          <VersionsView versions={versions} hasSet={!!set} isDefault={isDefault} marketLabel={mName} onChanged={refresh} />
        )}

        {sub === 'followups' && <FollowupsView audience={audience} />}
      </div>
    </div>
  )
}

/* ------------------------------------------------------- read-only view -- */

function DocumentsTable({ docs, actions }: {
  docs: RequirementDocument[]
  actions?: (d: RequirementDocument, i: number) => ReactNode
}) {
  if (docs.length === 0) return <p className="op-req__sub op-req__pad">No documents.</p>
  return (
    <Table headers={['Document', 'Asked', 'Regulatory reference', 'Files', ...(actions ? ['Actions'] : [])]}>
      {docs.map((d, i) => (
        <tr key={d.id ?? d.key}>
          <Td>
            <span className="op-req__doc">{d.label}</span>
            {d.applicant_note && <span className="op-req__note">{d.applicant_note}</span>}
            {d.unlocks && <span className="op-req__note">Unlocks {d.unlocks}</span>}
          </Td>
          <Td><DocumentBadges doc={d} /></Td>
          <Td clamp title={d.regulatory_reference ?? undefined}>{d.regulatory_reference ?? '—'}</Td>
          <Td>{d.accepted_types.join(', ')} · {d.max_mb} MB</Td>
          {actions && <Td>{actions(d, i)}</Td>}
        </tr>
      ))}
    </Table>
  )
}

function stepLine(s: RequirementStep): string {
  return [
    s.owner === 'applicant' ? 'The applicant acts' : 'The marketplace acts',
    s.decided_by ? `decided by ${s.decided_by}` : null,
    s.is_gate ? `${s.target_days} target days` : 'diary entry, not a gate',
    s.dual_control ? 'dual control' : null,
    s.waivable ? 'waivable' : null,
    s.tasks.length ? `${s.tasks.length} task${s.tasks.length === 1 ? '' : 's'}` : null,
  ].filter(Boolean).join(' · ')
}

function ContentView({ content, audience }: { content: RequirementStep[]; audience: Audience }) {
  if (audience === 'shopper') {
    return <DocumentsTable docs={content.flatMap(s => s.documents)} />
  }
  return (
    <ol className="op-req__steps">
      {content.map((s, i) => (
        <li key={s.key} className="op-req__step">
          <div className="op-req__step-head">
            <span className="op-req__step-name">{i + 1}. {s.name}</span>
            <span className="op-req__sub">{stepLine(s)}</span>
            {s.purpose && <span className="op-req__note">{s.purpose}</span>}
          </div>
          <DocumentsTable docs={s.documents} />
        </li>
      ))}
    </ol>
  )
}

/* --------------------------------------------------------------- editor -- */

type DrawerState =
  | { kind: 'step'; step: RequirementStep | null }
  | { kind: 'doc'; doc: RequirementDocument | null; stepKey: string }
  | null

function DraftEditor({ draft, audience, marketLabel, isDefault, published, defaultVersion, onChanged, onClose }: {
  draft: LoadedVersion
  audience: Audience
  marketLabel: string
  isDefault: boolean
  /** The set's own published version, if any. */
  published: LoadedVersion | null
  /** Default's published version, for a market set. */
  defaultVersion: LoadedVersion | null
  onChanged: () => Promise<void>
  onClose: () => void
}) {
  const content = draft.content
  const [drawer, setDrawer] = useState<DrawerState>(null)
  const [removing, setRemoving] = useState<{ kind: 'step'; step: RequirementStep } | { kind: 'doc'; doc: RequirementDocument } | null>(null)
  const [publishing, setPublishing] = useState(false)
  const [discarding, setDiscarding] = useState(false)

  const stepOf = (key: string) => content.find(s => s.key === key)
  const stepName = (key: string) => stepOf(key)?.name ?? key
  const allDocKeys = content.flatMap(s => s.documents.map(d => d.key))

  /* What it is compared with: the version it retires, else (a market's first) Default's. */
  const base = published ?? defaultVersion
  const diffBase = useMemo(() => diffVersions(base?.content ?? null, content), [base, content])
  const diffDefault = useMemo(
    () => (!isDefault && defaultVersion && published ? diffVersions(defaultVersion.content, content) : null),
    [isDefault, defaultVersion, published, content])
  const view = useMemo(() => applicantView(content, audience, marketLabel), [content, audience, marketLabel])
  const problems = validateVersion(content, audience)
  const docLabel = (key: string) => content.flatMap(s => s.documents).find(d => d.key === key)?.label ?? key
  const repaper = audience === 'shopper' || audience === 'reseller' ? [] : diffBase.repaperKeys.map(key => ({ key, label: docLabel(key) }))

  const after = async (r: { ok: true } | { ok: false; error: string }, done: string): Promise<string | null> => {
    if (!r.ok) return r.error
    toast(done)
    await onChanged()
    return null
  }

  const saveStep = async (fields: StepFields): Promise<string | null> => {
    if (drawer?.kind !== 'step') return null
    if (drawer.step?.id) {
      const { key: _key, ...patch } = fields
      const r = await updateStep(drawer.step.id, patch)
      const out = await after(r, 'Step saved')
      if (!out) setDrawer(null)
      return out
    }
    const r = await addStep(draft.version.id, { ...fields, sort_order: content.length + 1 })
    const out = await after(r, 'Step added')
    if (!out) setDrawer(null)
    return out
  }

  const saveDoc = async (fields: DocumentFields, stepKey: string): Promise<string | null> => {
    if (drawer?.kind !== 'doc') return null
    const target = stepOf(stepKey)
    if (!target?.id) return 'That step is not saved yet.'
    if (drawer.doc?.id) {
      const { key: _key, ...patch } = fields
      const moving = stepKey !== drawer.stepKey
      const r = await updateDocument(drawer.doc.id, {
        ...patch, ...(moving ? { stepId: target.id, sort_order: target.documents.length + 1 } : {}),
      })
      const out = await after(r, 'Document saved')
      if (!out) setDrawer(null)
      return out
    }
    const r = await addDocument(target.id, { ...fields, sort_order: target.documents.length + 1 })
    const out = await after(r, 'Document added')
    if (!out) setDrawer(null)
    return out
  }

  const moveStep = async (i: number, dir: -1 | 1, focusId: string) => {
    const r = await saveOrder('steps', move(content, i, dir))
    if (!r.ok) { toast(`The order was not saved: ${r.error}`, 'error'); return }
    await onChanged()
    refocus(focusId)
  }

  const moveDoc = async (step: RequirementStep, i: number, dir: -1 | 1, focusId: string) => {
    const r = await saveOrder('documents', move(step.documents, i, dir))
    if (!r.ok) { toast(`The order was not saved: ${r.error}`, 'error'); return }
    await onChanged()
    refocus(focusId)
  }

  const confirmRemove = async () => {
    if (!removing) return
    const r = removing.kind === 'step' ? await removeStep(removing.step.id!) : await removeDocument(removing.doc.id!)
    if (!r.ok) { toast(`Not removed: ${r.error}`, 'error'); return }
    toast(removing.kind === 'step' ? 'Step removed' : 'Document removed')
    await onChanged()
  }

  const docActions = (step: RequirementStep) => (d: RequirementDocument, i: number) => (
    <div className="c-row-actions">
      <MoveButtons idBase={`req-doc-${d.key}`} label={d.label} first={i === 0} last={i === step.documents.length - 1}
        onMove={(dir, id) => { void moveDoc(step, i, dir, id) }} />
      <RowActions label={d.label} max={3} actions={[
        { id: 'edit', label: 'Edit', srOnly: d.label, onClick: () => setDrawer({ kind: 'doc', doc: d, stepKey: step.key }) },
        { id: 'remove', label: 'Remove', srOnly: d.label, variant: 'danger', onClick: () => setRemoving({ kind: 'doc', doc: d }) },
      ]} />
    </div>
  )

  const onlyStep = !canRemoveStep(content)

  return (
    <>
      <SectionCard title={`Draft · version ${draft.version.version}`}
        subtitle={`${AUDIENCE_LABEL[audience]} in ${marketLabel} · not asked of anybody until it is published`}
        action={
          <div className="op-req__actions">
            <Btn size="sm" variant="secondary" onClick={onClose}>Close the draft</Btn>
            <Btn size="sm" variant="danger" onClick={() => setDiscarding(true)}>Discard draft</Btn>
          </div>
        }>
        {audience === 'shopper' ? (
          <div className="op-req__pad">
            <p className="op-req__sub">Shopper rules list documents only.</p>
            {content[0] && (
              <>
                <DocumentsTable docs={content[0].documents} actions={docActions(content[0])} />
                <div className="op-req__actions op-req__pad-top">
                  <Btn size="sm" variant="secondary" onClick={() => setDrawer({ kind: 'doc', doc: null, stepKey: content[0].key })}>Add a document</Btn>
                </div>
              </>
            )}
          </div>
        ) : (
          <ol className="op-req__steps">
            {content.map((s, i) => (
              <li key={s.key} className="op-req__step">
                <div className="op-req__step-head op-req__step-head--edit">
                  <div>
                    <span className="op-req__step-name">{i + 1}. {s.name}</span>
                    <span className="op-req__sub">{stepLine(s)}</span>
                  </div>
                  <div className="c-row-actions">
                    <MoveButtons idBase={`req-step-${s.key}`} label={s.name} first={i === 0} last={i === content.length - 1}
                      onMove={(dir, id) => { void moveStep(i, dir, id) }} />
                    <Btn id={`req-step-${s.key}-edit`} size="sm" variant="tertiary" onClick={() => setDrawer({ kind: 'step', step: s })}>
                      Edit<span className="sr-only"> {s.name}</span>
                    </Btn>
                    <Btn id={`req-step-${s.key}-remove`} size="sm" variant="danger" aria-disabled={onlyStep || undefined}
                      title={onlyStep ? 'A version needs at least one step.' : undefined}
                      onClick={() => { if (onlyStep) return; setRemoving({ kind: 'step', step: s }) }}>
                      Remove<span className="sr-only"> {s.name}</span>
                    </Btn>
                  </div>
                </div>
                <DocumentsTable docs={s.documents} actions={docActions(s)} />
                <div className="op-req__actions op-req__pad-top">
                  <Btn size="sm" variant="secondary" onClick={() => setDrawer({ kind: 'doc', doc: null, stepKey: s.key })}>
                    Add a document<span className="sr-only"> to {s.name}</span>
                  </Btn>
                </div>
              </li>
            ))}
          </ol>
        )}
        {audience !== 'shopper' && (
          <div className="op-req__pad">
            <Btn size="sm" variant="secondary" onClick={() => setDrawer({ kind: 'step', step: null })}>Add a step</Btn>
          </div>
        )}
      </SectionCard>

      <SectionCard title="Before publishing" subtitle="What changes, and what an applicant sees">
        <div className="op-req__pad op-req">
          <h4 className="op-req__h">
            Against {published ? `version ${published.version.version} (published)` : defaultVersion ? 'Default (what this market uses now)' : 'nothing published'}
          </h4>
          <DiffTable diff={diffBase} stepName={stepName}
            against={published ? `version ${published.version.version}` : defaultVersion ? 'Default' : 'nothing'} />
          {diffDefault && (
            <>
              <h4 className="op-req__h">Against Default</h4>
              <DiffTable diff={diffDefault} stepName={stepName} against="Default" />
            </>
          )}
          {problems.length > 0 && (
            <Callout tone="danger" title="This draft cannot be published yet">
              <ul className="op-rules__list">{problems.map(p => <li key={p}>{p}</li>)}</ul>
            </Callout>
          )}
          <div className="op-req__actions">
            <Btn onClick={() => setPublishing(true)} disabled={problems.length > 0}>Publish version {draft.version.version}…</Btn>
            <span className="op-req__sub">Takes effect when published.</span>
          </div>
        </div>
      </SectionCard>

      <ApplicantPreview view={view} />

      <StepDrawer open={drawer?.kind === 'step'} step={drawer?.kind === 'step' ? drawer.step : null} audience={audience}
        otherKeys={content.filter(s => drawer?.kind !== 'step' || s.key !== drawer.step?.key).map(s => s.key)}
        onClose={() => setDrawer(null)} onSave={saveStep} />
      <DocumentDrawer open={drawer?.kind === 'doc'} doc={drawer?.kind === 'doc' ? drawer.doc : null}
        stepKey={drawer?.kind === 'doc' ? drawer.stepKey : content[0]?.key ?? ''}
        steps={content.map(s => ({ key: s.key, name: s.name }))} audience={audience}
        otherKeys={allDocKeys.filter(k => drawer?.kind !== 'doc' || k !== drawer.doc?.key)}
        onClose={() => setDrawer(null)} onSave={saveDoc} />

      <ConfirmDialog open={removing !== null} onClose={() => setRemoving(null)} onConfirm={() => { void confirmRemove() }} danger
        title={removing?.kind === 'step' ? 'Remove this step?' : 'Remove this document?'}
        message={removing?.kind === 'step'
          ? `${removing.step.name} and its documents leave the draft. Evidence already given is never deleted; it just stops being asked for.`
          : `${removing?.kind === 'doc' ? removing.doc.label : ''} leaves the draft. Evidence already given is never deleted; it just stops being asked for.`}
        confirmLabel="Remove" />
      <ConfirmDialog open={discarding} onClose={() => setDiscarding(false)} danger
        onConfirm={() => {
          void discardDraft(draft.version.id).then(async r => {
            if (!r.ok) { toast(`The draft was not discarded: ${r.error}`, 'error'); return }
            toast('Draft discarded')
            onClose()
            await onChanged()
          })
        }}
        title="Discard this draft?" message="Every change in it is thrown away. What is published stays as it is." confirmLabel="Discard" />

      <PublishModal open={publishing} version={draft.version.version} replaces={published?.version.version ?? null}
        audienceLabel={AUDIENCE_LABEL[audience]} marketLabel={marketLabel} isDefault={isDefault} repaper={repaper}
        onClose={() => setPublishing(false)}
        onPublish={async (note, apply, days) => publishVersion(draft.version.id, note, apply, days)}
        onDone={() => { onClose(); void onChanged() }} />
    </>
  )
}

/* ------------------------------------------------------------- versions -- */

function VersionsView({ versions, hasSet, isDefault, marketLabel, onChanged }: {
  versions: RequirementVersion[]
  hasSet: boolean
  isDefault: boolean
  marketLabel: string
  onChanged: () => Promise<void>
}) {
  const [retiring, setRetiring] = useState<RequirementVersion | null>(null)
  const [note, setNote] = useState('')
  const [busy, setBusy] = useState(false)

  if (!hasSet || versions.length === 0) {
    return <EmptyState message={`${marketLabel} has no rules of its own, so it has no versions. It uses Default.`} />
  }

  const retire = async () => {
    if (!retiring) return
    setBusy(true)
    const r = await retireVersion(retiring.id, note.trim())
    setBusy(false)
    if (!r.ok) { toast(`Not retired: ${r.error}`, 'error'); return }
    toast(`Version ${retiring.version} retired. ${marketLabel} uses Default.`)
    setRetiring(null)
    await onChanged()
  }

  const tone = (s: RequirementVersion['state']) => (s === 'published' ? 'success' : s === 'draft' ? 'info' : 'neutral')
  return (
    <>
      <Table headers={['Version', 'State', 'Effective from', 'By', 'Note', 'Actions']}>
        {versions.map(v => (
          <tr key={v.id}>
            <Td kind="id">v{v.version}</Td>
            <Td kind="status"><StatusBadge tone={tone(v.state)}>{v.state[0].toUpperCase() + v.state.slice(1)}</StatusBadge></Td>
            <Td kind="date">{v.state === 'draft' ? 'When published' : v.effective_from ? dueDay(v.effective_from) : '—'}</Td>
            <Td>{v.published_by ?? v.created_by ?? '—'}</Td>
            <Td clamp title={v.note ?? undefined}>{v.note ?? '—'}</Td>
            <Td>
              <RowActions label={`version ${v.version}`} actions={[
                v.state === 'published' && !isDefault && {
                  id: 'retire', label: 'Retire', variant: 'danger' as const, srOnly: `version ${v.version}`,
                  onClick: () => { setNote(''); setRetiring(v) },
                },
              ]} />
            </Td>
          </tr>
        ))}
      </Table>
      <p className="op-req__sub">A version is never deleted. Default’s published version cannot be retired: every market without its own rules uses it.</p>

      <Modal open={retiring !== null} onClose={() => setRetiring(null)} title={`Retire version ${retiring?.version ?? ''}`}
        footer={<>
          <Btn variant="secondary" size="sm" onClick={() => setRetiring(null)}>Cancel</Btn>
          <Btn variant="danger" size="sm" loading={busy} disabled={!note.trim()} onClick={() => { void retire() }}>Retire</Btn>
        </>}>
        <p className="op-req__lead">{marketLabel} goes back to Default’s rules for new applications. Applications already started keep their version.</p>
        <FormField label="Note for the audit log" required>
          <TextArea rows={3} value={note} onChange={e => setNote(e.target.value)} />
        </FormField>
      </Modal>
    </>
  )
}

/* ----------------------------------------------------------- follow-ups -- */

function FollowupsView({ audience }: { audience: Audience }) {
  const [rows, setRows] = useState<Followup[] | null>(null)
  const [error, setError] = useState<string | null>(null)
  const [search, setSearch] = useState('')

  const load = useCallback(async () => {
    const r = await listFollowups({ state: ['open', 'overdue'], withNames: true })
    if (r.ok) { setRows(r.value); setError(null) } else { setRows([]); setError(r.error) }
  }, [])
  useEffect(() => { void load() }, [load])

  if (audience === 'shopper') {
    return <EmptyState message="Shoppers are never asked for documents after they sign up, so they have no follow-ups." />
  }
  if (audience === 'reseller') {
    return <EmptyState message="A reseller's steps are tracked on its role (Partners › Reseller programme), so there are no follow-ups here." />
  }
  if (rows === null) return <div className="op-req__pad"><div className="spinner op-req__spin" /></div>

  const id = (f: Followup) => f.partner_id ?? f.account_id ?? '—'
  const who = (f: Followup) => f.name ?? id(f)
  const q = search.trim().toLowerCase()
  const shown = rows
    .filter(f => f.audience === audience)
    .filter(f => !q || [who(f), id(f), f.document_label, f.market ?? ''].some(v => v.toLowerCase().includes(q)))
    .sort((a, b) => who(a).localeCompare(who(b)) || a.due_on.localeCompare(b.due_on))
  const overdue = shown.filter(f => f.state === 'overdue').length

  const done = async (f: Followup) => {
    const r = await closeFollowup(f.id)
    if (!r.ok) { toast(`Not marked done: ${r.error}`, 'error'); return }
    toast(`${f.document_label} marked done for ${who(f)}`)
    await load()
  }

  return (
    <>
      {error && <Callout tone="danger" title="The follow-ups did not load">{error}</Callout>}
      <FilterBar ariaLabel="Search follow-ups"
        search={{ value: search, onChange: setSearch, placeholder: 'Search account, document or market', ariaLabel: 'Search follow-ups' }}
        summary={`${shown.length} open${overdue ? ` · ${overdue} overdue` : ''} · ${AUDIENCE_LABEL[audience].toLowerCase()}`} />
      {shown.length === 0 ? (
        <EmptyState message="Nobody already approved owes a document." />
      ) : (
        <Table headers={['Account', 'Market', 'Document', 'Reason', 'Due', 'State', 'Actions']}>
          {shown.map(f => (
            <tr key={f.id}>
              <Td>
                {who(f)}
                {f.name && <span className="op-req__note">{id(f)}</span>}
              </Td>
              <Td>{f.market ?? '—'}</Td>
              <Td clamp title={f.document_label}>{f.document_label}</Td>
              <Td>{f.reason}</Td>
              <Td kind="date">{dueDay(f.due_on)}</Td>
              <Td kind="status">
                <StatusBadge tone={f.state === 'overdue' ? 'danger' : 'warning'}>{f.state === 'overdue' ? 'Overdue' : 'Open'}</StatusBadge>
              </Td>
              <Td>
                <RowActions label={`${f.document_label} for ${who(f)}`} actions={[
                  { id: 'done', label: 'Mark done', variant: 'secondary', srOnly: `${f.document_label} for ${who(f)}`, onClick: () => { void done(f) } },
                ]} />
              </Td>
            </tr>
          ))}
        </Table>
      )}
      <p className="op-req__sub">Overdue flags the account for the desk. Nothing is suspended automatically.</p>
    </>
  )
}
