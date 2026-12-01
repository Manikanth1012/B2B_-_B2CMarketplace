import { useState } from 'react'
import { Plus, Pencil, Pause, Play } from 'lucide-react'
import {
  SectionCard, Btn, FormField, TextInput, TextArea, Select, Table, Td, toast, RowActions, FilterBar,
  EmptyState, fmtDate, isoDay,
} from './shared'
import { Drawer } from '../ui/Drawer'
import { StatusBadge } from '../ui/StatusBadge'
import { Callout } from '../OnboardingJourney'
import { saveBillAdvert, setBillAdvertEnabled } from '../../lib/billTemplateRepo'
import type { BillTemplateBook } from '../../lib/billTemplateRepo'
import {
  pickAdvert, noAdvertBecause, validateAdvert, advertState, bannerRunning, AUDIENCE_LABEL,
} from '../../lib/billTemplate'
import type { BillAdvert, AdvertBanner, AdvertDraft, Audience } from '../../lib/billTemplate'

/* Spec 20: which storefront banner the advert section of a bill prints. The
   database decides (`pick_bill_advert`); `pickAdvert` mirrors it here. */

function Thumb({ banner }: { banner: AdvertBanner | undefined }) {
  if (!banner?.image_url) return <span className="c-sub">No picture</span>
  return (
    <img src={banner.image_url} alt={banner.alt ?? ''} width={64} height={36}
      style={{ display: 'block', objectFit: 'cover', borderRadius: 'var(--radius-sm)', flexShrink: 0 }} />
  )
}

const bannerName = (b: AdvertBanner | undefined, id: string) => b ? (b.name || b.title) : id

export function BillAdvertsTab({ book, onChanged }: { book: BillTemplateBook; onChanged: () => Promise<void> }) {
  const today = isoDay(new Date())
  const [editing, setEditing] = useState<BillAdvert | 'new' | null>(null)
  const [busy, setBusy] = useState<string | null>(null)
  const [on, setOn] = useState(today)
  const [market, setMarket] = useState(book.markets[0] ?? '')
  const [audience, setAudience] = useState<Audience>('consumer')

  if (book.advertsState === 'missing') {
    return (
      <Callout tone="info" title="Bill adverts arrive with migration 20261128200000">
        Until it is applied, a consumer bill's advert section prints the first live storefront banner, as it
        always has. Nothing else on this page depends on it.
      </Callout>
    )
  }
  if (book.advertsState === 'error') {
    return <Callout tone="danger" title="The bill adverts did not load">{book.advertsError}</Callout>
  }

  const byId = new Map(book.banners.map(b => [b.id, b]))
  const toggle = async (a: BillAdvert) => {
    setBusy(a.id)
    const r = await setBillAdvertEnabled(a.id, !a.enabled)
    setBusy(null)
    if (!r.ok) { toast(r.reason, 'error'); return }
    toast(r.note ?? 'Saved')
    await onChanged()
  }

  const q = { market: market || null, audience, on, kind: 'bill' }
  const pick = pickAdvert(q, book.adverts, book.banners)
  const why = noAdvertBecause(q)

  return (
    <>
      <Callout tone="info" title="One offer per bill, and never beside a debt">
        A bill prints the highest-priority placement running on its date for its market and audience. Nothing
        is printed on a dunning or final notice, on a bill with an overdue balance, or on a seller statement.
        A paused or ended storefront banner drops out by itself.
      </Callout>

      <SectionCard title="Placements" subtitle={`${book.adverts.length} on file. Paused, never deleted.`}
        action={<Btn size="sm" onClick={() => setEditing('new')}><Plus size={14} aria-hidden="true" />Add placement</Btn>}>
        <Table headers={['Banner', 'Market', 'Audience', 'Dates', { label: 'Priority', align: 'right' }, 'State', 'Actions']}>
          {book.adverts.map(a => {
            const b = byId.get(a.banner_id)
            const state = advertState(a, b, today)
            const name = bannerName(b, a.banner_id)
            return (
              <tr key={a.id} style={{ borderBottom: '1px solid var(--border-light)' }}>
                <Td kind="text" style={{ maxWidth: '46ch' }}>
                  <div style={{ display: 'flex', gap: '10px', alignItems: 'center' }}>
                    <Thumb banner={b} />
                    <div style={{ minWidth: 0 }}>
                      <div style={{ fontWeight: 600, color: 'var(--text)' }}>{name}</div>
                      <div className="c-sub">Alt text: {b?.alt || 'none'}</div>
                    </div>
                  </div>
                </Td>
                <Td kind="text" nowrap>{a.market ?? 'All markets'}</Td>
                <Td kind="text" nowrap>{AUDIENCE_LABEL[a.audience]}</Td>
                <Td kind="date" nowrap>{fmtDate(a.starts_on)} to {a.ends_on ? fmtDate(a.ends_on) : 'open'}</Td>
                <Td kind="num">{a.priority}</Td>
                <Td kind="status"><StatusBadge tone={state.tone}>{state.label}</StatusBadge></Td>
                <Td>
                  <RowActions label={name} actions={[
                    { id: 'edit', label: 'Edit', variant: 'secondary', srOnly: name, icon: <Pencil size={12} />,
                      onClick: () => setEditing(a) },
                    { id: 'toggle', label: a.enabled ? 'Pause' : 'Resume', variant: 'secondary', srOnly: name,
                      icon: a.enabled ? <Pause size={12} /> : <Play size={12} />, loading: busy === a.id,
                      onClick: () => { void toggle(a) } },
                  ]} />
                </Td>
              </tr>
            )
          })}
        </Table>
        {!book.adverts.length && <EmptyState message="No placements. Bills carry no advert until one is added." />}
      </SectionCard>

      <SectionCard pad title="Which advert a bill would carry">
        <FilterBar ariaLabel="Preview a bill"
          summary={
            <span data-testid="advert-preview">
              A bill dated {fmtDate(on)} for market {market || 'any'}, audience {AUDIENCE_LABEL[audience].toLowerCase()} would
              carry {pick
                ? <strong>{bannerName(pick.banner, pick.banner.id)}</strong>
                : 'no advert'}
              {pick ? ` (placement ${pick.placement.id}, priority ${pick.placement.priority})` : why ? `: ${why}` : ': no placement is running for it'}.
            </span>
          }>
          <FormField compact label="Bill date">
            <TextInput type="date" value={on} onChange={e => setOn(e.target.value || today)} />
          </FormField>
          <FormField compact label="Market">
            <Select value={market} onChange={e => setMarket(e.target.value)}>
              {book.markets.map(m => <option key={m} value={m}>{m}</option>)}
            </Select>
          </FormField>
          <FormField compact label="Audience">
            <Select value={audience} onChange={e => setAudience(e.target.value as Audience)}>
              {(['consumer', 'enterprise', 'partner'] as Audience[]).map(a => <option key={a} value={a}>{AUDIENCE_LABEL[a]}</option>)}
            </Select>
          </FormField>
        </FilterBar>
      </SectionCard>

      {editing && (
        <AdvertDrawer key={editing === 'new' ? 'new' : editing.id} advert={editing === 'new' ? null : editing}
          book={book} today={today} onClose={() => setEditing(null)}
          onSaved={async () => { await onChanged(); setEditing(null) }} />
      )}
    </>
  )
}

function AdvertDrawer({ advert, book, today, onClose, onSaved }: {
  advert: BillAdvert | null; book: BillTemplateBook; today: string
  onClose: () => void; onSaved: () => Promise<void>
}) {
  const [draft, setDraft] = useState<AdvertDraft>(() => advert
    ? { banner_id: advert.banner_id, market: advert.market, audience: advert.audience, starts_on: advert.starts_on,
        ends_on: advert.ends_on, priority: advert.priority, note: advert.note ?? '' }
    : { banner_id: '', market: null, audience: 'consumer', starts_on: today, ends_on: null, priority: 50, note: '' })
  const [saving, setSaving] = useState(false)
  const set = <K extends keyof AdvertDraft>(k: K, v: AdvertDraft[K]) => setDraft(d => ({ ...d, [k]: v }))
  const verdict = validateAdvert(draft)
  const banner = book.banners.find(b => b.id === draft.banner_id)

  const save = async () => {
    setSaving(true)
    const r = await saveBillAdvert({ id: advert?.id ?? null, draft })
    setSaving(false)
    if (!r.ok) { toast(r.reason, 'error'); return }
    toast(r.note ?? 'Saved')
    await onSaved()
  }

  return (
    <Drawer open onClose={onClose} title={advert ? 'Edit placement' : 'Add placement'}
      description="The picture, alt text, headline and link are the storefront banner's own."
      footer={<>
        <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
        <Btn size="sm" loading={saving} disabled={!verdict.ok} onClick={() => void save()}>
          {advert ? 'Save placement' : 'Add placement'}
        </Btn>
      </>}>
      <FormField label="Storefront banner" required>
        <Select value={draft.banner_id} onChange={e => set('banner_id', e.target.value)}>
          <option value="">Choose a banner</option>
          {book.banners.map(b => <option key={b.id} value={b.id}>{`${b.name || b.title} (${b.status})`}</option>)}
        </Select>
      </FormField>
      {banner && (
        <div style={{ display: 'flex', gap: '10px', alignItems: 'center', marginBottom: '16px' }}>
          <Thumb banner={banner} />
          <span className="c-sub">{banner.title}{banner.alt ? ` · Alt text: ${banner.alt}` : ''}</span>
        </div>
      )}
      <FormField label="Market">
        <Select value={draft.market ?? ''} onChange={e => set('market', e.target.value || null)}>
          <option value="">All markets</option>
          {book.markets.map(m => <option key={m} value={m}>{m}</option>)}
        </Select>
      </FormField>
      <FormField label="Audience" hint="Consumer bills by default. Never a seller statement.">
        <Select value={draft.audience} onChange={e => set('audience', e.target.value as AdvertDraft['audience'])}>
          <option value="consumer">Consumer</option>
          <option value="enterprise">Enterprise</option>
        </Select>
      </FormField>
      <FormField label="Starts on" required>
        <TextInput type="date" value={draft.starts_on} onChange={e => set('starts_on', e.target.value)} />
      </FormField>
      <FormField label="Ends on" hint="Leave empty to run until paused.">
        <TextInput type="date" value={draft.ends_on ?? ''} onChange={e => set('ends_on', e.target.value || null)} />
      </FormField>
      <FormField label="Priority" hint="0 to 100. The highest running placement is the one a bill prints.">
        <TextInput type="number" min={0} max={100} value={draft.priority ?? ''}
          onChange={e => set('priority', e.target.value.trim() === '' ? null : Number(e.target.value))} />
      </FormField>
      <FormField label="Note">
        <TextArea rows={2} value={draft.note} onChange={e => set('note', e.target.value)} />
      </FormField>

      {banner && !bannerRunning(banner, today) && (
        <Callout tone="warning" title="That banner is not running">
          It is {banner.status} on the storefront, so bills will not carry it until it runs again.
        </Callout>
      )}
      {!verdict.ok && draft.banner_id && (
        <div role="alert"><Callout tone="danger" title="This cannot be saved">{verdict.reason}</Callout></div>
      )}
      {verdict.ok && verdict.note && <Callout tone="warning" title="Worth a second look">{verdict.note}</Callout>}
    </Drawer>
  )
}
