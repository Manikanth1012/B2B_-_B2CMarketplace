import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { chooseOption } from '../ui/Dropdown.testing'
import type {
  Audience, RequirementDocument, RequirementStep, RequirementVersion,
} from '../../lib/onboardingRequirements'

/* Onboarding › Requirements (spec 21) against an in-memory stand-in for
   onboardingRequirementsRepo: sets, versions, a draft's steps and documents,
   publishing and follow-ups behave as the database would, so the screen is
   driven the way an operator drives it. */

type Content = RequirementStep[]
type Version = RequirementVersion & { content: Content }

const fake = vi.hoisted(() => ({
  missing: false,
  sets: [] as { id: string; audience: string; market: string }[],
  versions: [] as Version[],
  followups: [] as Record<string, unknown>[],
  templates: [] as { id: string; audience: string; market: string; name: string; note: string }[],
  publishResult: null as unknown,
}))

const doc = (key: string, label: string, over: Partial<RequirementDocument> = {}): RequirementDocument => ({
  key, label, applicant_note: null, regulatory_reference: null, required: true, condition: null,
  validity_months: null, accepted_types: ['pdf', 'jpg'], max_mb: 15, sensitive: false, unlocks: null, sort_order: 1, ...over,
})
const step = (key: string, name: string, documents: RequirementDocument[], sort_order: number): RequirementStep => ({
  key, name, purpose: null, owner: 'applicant', decided_by: 'Desk', is_gate: true, target_days: 2,
  dual_control: false, waivable: false, sort_order, tasks: [],
  documents: documents.map((d, i) => ({ ...d, sort_order: i + 1 })),
})
const version = (id: string, set_id: string, n: number, state: RequirementVersion['state'], content: Content): Version => ({
  id, set_id, version: n, state, effective_from: state === 'draft' ? null : '2026-08-01', based_on: null, template_id: null,
  note: state === 'draft' ? null : `Note ${n}`, created_at: null, created_by: 'Anika', published_at: null,
  published_by: state === 'draft' ? null : 'Anika', retired_at: null, retired_by: null,
  content: content.map(s => ({ ...s, id: `${id}:${s.key}`, documents: s.documents.map(d => ({ ...d, id: `${id}:${d.key}` })) })),
})

const SELLER_V1 = [
  step('apply', 'Application', [], 1),
  step('kyc', 'KYC', [doc('doc-kyc-inc', 'Certificate of incorporation'), doc('doc-kyc-ubo', 'Ownership chart', { required: false })], 2),
]

const repo = vi.hoisted(() => ({
  createDraft: vi.fn(), updateDocument: vi.fn(), addDocument: vi.fn(), saveOrder: vi.fn(),
  publishVersion: vi.fn(), retireVersion: vi.fn(), closeFollowup: vi.fn(), removeStep: vi.fn(),
}))

vi.mock('../../lib/supabase', () => ({ supabase: {} }))
vi.mock('../../lib/partnerApplicationRepo', () => ({
  loadMarkets: async () => [{ code: 'IN', name: 'India' }, { code: 'AE', name: 'UAE' }],
}))
vi.mock('../../lib/onboardingRequirementsRepo', () => {
  const missing = { ok: false, missing: true, error: 'relation "public.onboarding_requirement_sets" does not exist' }
  const clone = <T,>(v: T): T => JSON.parse(JSON.stringify(v))
  const findDoc = (id: string) => {
    for (const v of fake.versions) for (const s of v.content) {
      const d = s.documents.find(x => x.id === id)
      if (d) return { v, s, d }
    }
    return null
  }
  return {
    listSets: async () => (fake.missing ? missing : {
      ok: true,
      value: fake.sets.map(s => ({ ...s, published: fake.versions.find(v => v.set_id === s.id && v.state === 'published')?.id ?? null })),
    }),
    listTemplates: async () => (fake.missing ? missing : { ok: true, value: fake.templates }),
    listVersions: async (setId: string) => ({
      ok: true, value: fake.versions.filter(v => v.set_id === setId).sort((a, b) => b.version - a.version).map(({ content: _c, ...v }) => v),
    }),
    loadVersion: async (id: string) => {
      const v = fake.versions.find(x => x.id === id)!
      const set = fake.sets.find(s => s.id === v.set_id)!
      const { content, ...version } = clone(v)
      return { ok: true, value: { version, set, content } }
    },
    createDraft: async (args: { audience: Audience; market: string; template?: string | null }) => {
      repo.createDraft(args)
      let set = fake.sets.find(s => s.audience === args.audience && s.market === args.market)
      if (!set) { set = { id: `set-${args.audience}-${args.market}`, audience: args.audience, market: args.market }; fake.sets.push(set) }
      const own = fake.versions.filter(v => v.set_id === set!.id)
      const from = fake.versions.find(v => v.set_id === set!.id && v.state === 'published')
        ?? fake.versions.find(v => v.state === 'published' && fake.sets.find(s => s.id === v.set_id)?.market === 'default'
          && fake.sets.find(s => s.id === v.set_id)?.audience === args.audience)!
      const n = own.length + 1
      const id = `${set.id}-v${n}`
      fake.versions.push(version(id, set.id, n, 'draft', clone(from.content)))
      return { ok: true, value: id }
    },
    discardDraft: async () => ({ ok: true, value: 1 }),
    addStep: async () => ({ ok: true, value: {} }),
    updateStep: async () => ({ ok: true, value: {} }),
    removeStep: async (id: string) => { repo.removeStep(id); return { ok: true, value: 1 } },
    addDocument: async (stepId: string, fields: RequirementDocument) => {
      repo.addDocument(stepId, fields)
      for (const v of fake.versions) for (const s of v.content) if (s.id === stepId) s.documents.push({ ...fields, id: `${v.id}:${fields.key}` })
      return { ok: true, value: fields }
    },
    updateDocument: async (id: string, patch: Partial<RequirementDocument>) => {
      repo.updateDocument(id, patch)
      const hit = findDoc(id)!
      Object.assign(hit.d, patch)
      return { ok: true, value: hit.d }
    },
    removeDocument: async () => ({ ok: true, value: 1 }),
    saveOrder: async (table: 'steps' | 'documents', rows: { id?: string; sort_order: number }[]) => {
      repo.saveOrder(table, rows.map(r => [r.id, r.sort_order]))
      for (const v of fake.versions) {
        if (table === 'steps') {
          for (const s of v.content) { const r = rows.find(x => x.id === s.id); if (r) s.sort_order = r.sort_order }
          v.content.sort((a, b) => a.sort_order - b.sort_order)
        } else {
          for (const s of v.content) {
            for (const d of s.documents) { const r = rows.find(x => x.id === d.id); if (r) d.sort_order = r.sort_order }
            s.documents.sort((a, b) => a.sort_order - b.sort_order)
          }
        }
      }
      return { ok: true, value: rows.length }
    },
    publishVersion: async (...args: unknown[]) => { repo.publishVersion(...args); return fake.publishResult },
    retireVersion: async (...args: unknown[]) => { repo.retireVersion(...args); return { ok: true, value: true } },
    listFollowups: async () => (fake.missing ? missing : { ok: true, value: fake.followups }),
    closeFollowup: async (id: string) => {
      repo.closeFollowup(id)
      fake.followups = fake.followups.filter(f => f.id !== id)
      return { ok: true, value: {} }
    },
  }
})

/* For the screen around the tab. */
vi.mock('../../lib/partnerRepo', () => ({ loadPartnerDirectory: async () => ({ rows: [] }) }))
vi.mock('../../lib/onboardingRepo', () => ({ clearGate: vi.fn(), loadOnboarding: vi.fn() }))
vi.mock('./ApplicationsQueue', () => ({ ApplicationsQueue: () => <div>The applications queue</div> }))

import { RequirementsTab } from './OnboardingRequirements'
import { OperatorOnboarding } from './OperatorOnboarding'
import { ToastHost } from './shared'

function seedDefault() {
  fake.missing = false
  fake.sets = [{ id: 'set-seller-default', audience: 'seller', market: 'default' }, { id: 'set-business-default', audience: 'business', market: 'default' }]
  fake.versions = [
    version('sd-v1', 'set-seller-default', 1, 'published', SELLER_V1),
    version('bd-v1', 'set-business-default', 1, 'published', [step('company', 'Company verification', [doc('bizdoc-inc', 'Certificate')], 1)]),
  ]
  fake.followups = []
  fake.templates = [{ id: 'seller-IN', audience: 'seller', market: 'IN', name: 'India: GSTIN, PAN, CIN', note: 'To be confirmed' }]
  fake.publishResult = null
}

beforeEach(() => {
  seedDefault()
  for (const f of Object.values(repo)) f.mockReset()
})
afterEach(cleanup)

/* The row a document's label sits in, in the rules table (the diff and the preview name it too). */
const docRow = (label: string) => screen.getAllByText(label).map(e => e.closest('tr')).find(r => r?.querySelector('.op-req__doc'))!

const renderTab = async () => {
  const user = userEvent.setup()
  render(<><RequirementsTab /><ToastHost /></>)
  await screen.findByRole('tablist', { name: 'Requirements' })
  return user
}

describe('the published rules', () => {
  it('shows Default’s steps in order, each with its documents and badges', async () => {
    fake.versions[0].content[1].documents[0] = {
      ...fake.versions[0].content[1].documents[0], validity_months: 12, sensitive: true, regulatory_reference: 'Companies Act 2013',
    }
    fake.versions[0].content[1].documents.push({ ...doc('doc-kyc-treaty', 'Treaty form', { condition: 'only if claiming treaty relief' }), id: 'sd-v1:t' })
    await renderTab()
    expect(await screen.findByText('Version 1 · published')).toBeTruthy()
    const names = Array.from(document.querySelectorAll('.op-req__step-name')).map(n => n.textContent)
    expect(names).toEqual(['1. Application', '2. KYC'])
    const inc = docRow('Certificate of incorporation')
    expect(within(inc).getByText('Required')).toBeTruthy()
    expect(within(inc).getByText('Sensitive')).toBeTruthy()
    expect(within(inc).getByText('Valid 12 months')).toBeTruthy()
    expect(within(inc).getByText('Companies Act 2013')).toBeTruthy()
    expect(within(screen.getByText('Treaty form').closest('tr')!).getByText('Conditional: only if claiming treaty relief')).toBeTruthy()
    expect(within(screen.getByText('Ownership chart').closest('tr')!).getByText('Optional')).toBeTruthy()
  })
})

describe('a market’s own rules', () => {
  it('a market with none uses Default, and “Create rules for this market” makes a draft copied from it', async () => {
    const user = await renderTab()
    chooseOption(screen.getByRole('combobox', { name: 'Market' }), 'IN')
    expect(await screen.findByText('India uses Default')).toBeTruthy()
    expect(screen.getByText('Check every document against current regulation before publishing.')).toBeTruthy()
    /* Default's content, read-only, while it inherits. */
    expect(screen.getByText('Version 1 · published (Default)')).toBeTruthy()

    await user.click(screen.getByRole('button', { name: 'Create rules for this market' }))
    expect(repo.createDraft).toHaveBeenCalledWith({ audience: 'seller', market: 'IN', template: null })
    expect(await screen.findByText('Draft · version 1')).toBeTruthy()
    expect(docRow('Certificate of incorporation')).toBeTruthy()
    expect(repo.publishVersion).not.toHaveBeenCalled()
    /* The diff is against Default, which is what the market uses until this is published. */
    expect(screen.getByText('Against Default (what this market uses now)')).toBeTruthy()
    expect(screen.getByText('No changes against Default.')).toBeTruthy()
  })

  it('“Start from template” loads the template as a draft, never published', async () => {
    const user = await renderTab()
    chooseOption(screen.getByRole('combobox', { name: 'Market' }), 'IN')
    await user.click(await screen.findByRole('button', { name: /^Start from template\s*:\s*India: GSTIN, PAN, CIN$/ }))
    expect(repo.createDraft).toHaveBeenCalledWith({ audience: 'seller', market: 'IN', template: 'seller-IN' })
    expect(await screen.findByText('Draft · version 1')).toBeTruthy()
    expect(repo.publishVersion).not.toHaveBeenCalled()
    /* A market with no template has none to offer. */
    chooseOption(screen.getByRole('combobox', { name: 'Market' }), 'AE')
    expect(await screen.findByText('UAE uses Default')).toBeTruthy()
    expect(screen.queryByRole('button', { name: /Start from template/ })).toBeNull()
  })
})

describe('editing a draft', () => {
  it('edits a document in a drawer, refusing a bad field until it is fixed', async () => {
    const user = await renderTab()
    await user.click(await screen.findByRole('button', { name: 'Edit' }))
    expect(repo.createDraft).toHaveBeenCalledWith({ audience: 'seller', market: 'default', template: null })
    await screen.findByText('Draft · version 2')

    await user.click(screen.getByRole('button', { name: 'Edit Certificate of incorporation' }))
    const drawer = await screen.findByRole('dialog', { name: 'Edit document: Certificate of incorporation' })
    const label = within(drawer).getByLabelText(/^Label/)
    await user.clear(label)
    const max = within(drawer).getByLabelText(/^Largest file/)
    await user.clear(max)
    await user.click(within(drawer).getByRole('button', { name: 'Save document' }))
    expect(within(drawer).getByText('Give the document a label.')).toBeTruthy()
    expect(within(drawer).getByText('More than 0 MB.')).toBeTruthy()
    expect(label.getAttribute('aria-invalid')).toBe('true')
    expect(repo.updateDocument).not.toHaveBeenCalled()

    await user.type(label, 'Certificate of incorporation (certified)')
    await user.type(max, '10')
    await user.type(within(drawer).getByLabelText(/^Valid for/), '12')
    await user.click(within(drawer).getByRole('button', { name: 'Save document' }))
    await waitFor(() => expect(repo.updateDocument).toHaveBeenCalledTimes(1))
    expect(repo.updateDocument).toHaveBeenCalledWith('set-seller-default-v2:doc-kyc-inc',
      expect.objectContaining({ label: 'Certificate of incorporation (certified)', max_mb: 10, validity_months: 12 }))
    /* The key is the document's identity and is not sent as a change. */
    expect(repo.updateDocument.mock.calls[0][1]).not.toHaveProperty('key')
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull())
    const row = docRow('Certificate of incorporation (certified)')
    expect(within(row).getByText('Valid 12 months')).toBeTruthy()
    /* The diff says what changed. */
    expect(screen.getByText(/Label: Certificate of incorporation → Certificate of incorporation \(certified\)/)).toBeTruthy()
  })

  it('chooses Mandatory, Optional or Conditional, asking for the condition only when conditional', async () => {
    const user = await renderTab()
    await user.click(await screen.findByRole('button', { name: 'Edit' }))
    await screen.findByText('Draft · version 2')
    await user.click(screen.getByRole('button', { name: 'Edit Certificate of incorporation' }))
    const drawer = await screen.findByRole('dialog', { name: 'Edit document: Certificate of incorporation' })
    const group = within(drawer).getByRole('group', { name: 'Mandatory or optional' })
    expect((within(group).getByRole('radio', { name: /^Mandatory/ }) as HTMLInputElement).checked).toBe(true)
    expect(within(drawer).queryByRole('textbox', { name: /^Condition/ })).toBeNull()

    await user.click(within(group).getByRole('radio', { name: /^Conditional/ }))
    await user.click(within(drawer).getByRole('button', { name: 'Save document' }))
    expect(within(drawer).getByText('Say when it applies, or choose Mandatory or Optional.')).toBeTruthy()
    expect(repo.updateDocument).not.toHaveBeenCalled()

    await user.click(within(group).getByRole('radio', { name: /^Optional/ }))
    expect(within(drawer).queryByRole('textbox', { name: /^Condition/ })).toBeNull()
    await user.click(within(drawer).getByRole('button', { name: 'Save document' }))
    await waitFor(() => expect(repo.updateDocument).toHaveBeenCalledTimes(1))
    expect(repo.updateDocument).toHaveBeenCalledWith('set-seller-default-v2:doc-kyc-inc',
      expect.objectContaining({ required: false, condition: null }))
  })

  it('reorders with Up and Down, which stay focusable at the ends, and keeps focus on the pressed button', async () => {
    const user = await renderTab()
    await user.click(await screen.findByRole('button', { name: 'Edit' }))
    await screen.findByText('Draft · version 2')

    const up = screen.getByRole('button', { name: 'Up Application' })
    expect(up.getAttribute('aria-disabled')).toBe('true')
    expect((up as HTMLButtonElement).disabled).toBe(false)
    await user.click(up)
    expect(repo.saveOrder).not.toHaveBeenCalled()

    const down = screen.getByRole('button', { name: 'Down Application' })
    down.focus()
    await user.keyboard('{Enter}')
    await waitFor(() => expect(repo.saveOrder).toHaveBeenCalledWith('steps', [
      ['set-seller-default-v2:kyc', 1], ['set-seller-default-v2:apply', 2],
    ]))
    await waitFor(() => expect(Array.from(document.querySelectorAll('.op-req__step-name')).map(n => n.textContent))
      .toEqual(['1. KYC', '2. Application']))
    await waitFor(() => expect(document.activeElement?.id).toBe('req-step-apply-down'))
    /* Now last: still focused, now inert. */
    expect(document.activeElement?.getAttribute('aria-disabled')).toBe('true')
  })

  it('a step cannot be removed while it is the only one', async () => {
    const user = await renderTab()
    chooseOption(screen.getByRole('combobox', { name: 'Audience' }), 'business')
    await user.click(await screen.findByRole('button', { name: 'Edit' }))
    await screen.findByText('Draft · version 2')
    const remove = screen.getByRole('button', { name: 'Remove Company verification' })
    expect(remove.getAttribute('aria-disabled')).toBe('true')
    await user.click(remove)
    expect(screen.queryByRole('dialog')).toBeNull()
    expect(repo.removeStep).not.toHaveBeenCalled()
  })
})

describe('before publishing, and publishing', () => {
  /* India has its own published v1 (Default's copy) and a draft v2 that adds a required PAN card. */
  function seedIndia() {
    fake.sets.push({ id: 'set-seller-IN', audience: 'seller', market: 'IN' })
    fake.versions.push(version('in-v1', 'set-seller-IN', 1, 'published', SELLER_V1))
    const v2 = version('in-v2', 'set-seller-IN', 2, 'draft', SELLER_V1)
    v2.content[1].documents.push({ ...doc('doc-kyc-pan', 'PAN card', { regulatory_reference: 'Income-tax Act 1961' }), id: 'in-v2:doc-kyc-pan', sort_order: 3 })
    fake.versions.push(v2)
  }

  it('diffs against the published version and against Default, flags the required document added, and previews the form', async () => {
    seedIndia()
    const user = await renderTab()
    chooseOption(screen.getByRole('combobox', { name: 'Market' }), 'IN')
    await user.click(await screen.findByRole('button', { name: 'Continue draft (version 2)' }))
    expect(await screen.findByText('Against version 1 (published)')).toBeTruthy()
    expect(screen.getByText('Against Default')).toBeTruthy()
    const flagged = screen.getAllByText('Required added')
    expect(flagged).toHaveLength(2)
    for (const f of flagged) expect(f.closest('tr')!.textContent).toMatch(/Document added.*PAN card.*KYC/)
    expect(screen.getAllByText('1 required document added')).toHaveLength(2)

    expect(screen.getByText('What a seller in India sees')).toBeTruthy()
    expect(screen.getByText(/2 required · 0 conditional · 1 optional/)).toBeTruthy()
  })

  it('publishes with a required note, asks everyone already approved in India, and shows the follow-ups and unplaced accounts', async () => {
    seedIndia()
    fake.publishResult = {
      ok: true,
      value: { versionId: 'in-v2', version: 2, retired: 'in-v1', unplaced: ['PTR-9 Kestrel Devices'], unplacedIncluded: false,
        repaper: [{ key: 'doc-kyc-pan', label: 'PAN card' }], followups: 3 },
    }
    const user = await renderTab()
    chooseOption(screen.getByRole('combobox', { name: 'Market' }), 'IN')
    await user.click(await screen.findByRole('button', { name: 'Continue draft (version 2)' }))
    await user.click(await screen.findByRole('button', { name: 'Publish version 2…' }))

    const modal = await screen.findByRole('dialog', { name: 'Publish version 2' })
    expect(within(modal).getByText(/takes effect when published, today/i)).toBeTruthy()
    const publish = within(modal).getByRole('button', { name: 'Publish' }) as HTMLButtonElement
    expect(publish.disabled).toBe(true)

    const ask = within(modal).getByRole('switch', { name: 'Ask everyone already approved in India for the new required documents' })
    expect(within(modal).getByText(/PAN card/)).toBeTruthy()
    await user.click(ask)
    expect((within(modal).getByLabelText(/^Deadline/) as HTMLInputElement).value).toBe('30')
    await user.type(within(modal).getByLabelText(/^Note for the audit log/), 'PAN is required by the Income-tax Act')
    expect(publish.disabled).toBe(false)
    await user.click(publish)

    expect(repo.publishVersion).toHaveBeenCalledWith('in-v2', 'PAN is required by the Income-tax Act', true, 30)
    const done = await screen.findByRole('dialog', { name: 'Version 2 published' })
    expect(within(done).getByText('3 follow-ups created.')).toBeTruthy()
    expect(within(within(done).getByRole('list', { name: 'Accounts with no market' })).getByText('PTR-9 Kestrel Devices')).toBeTruthy()
    expect(within(done).getByText(/They were not asked/)).toBeTruthy()
  })

  it('offers no “ask everyone” when no required document is added or changed', async () => {
    const user = await renderTab()
    await user.click(await screen.findByRole('button', { name: 'Edit' }))
    await user.click(await screen.findByRole('button', { name: 'Publish version 2…' }))
    const modal = await screen.findByRole('dialog', { name: 'Publish version 2' })
    expect(within(modal).queryByRole('switch')).toBeNull()
    expect(within(modal).getByText(/nobody already approved is asked for anything/)).toBeTruthy()
  })
})

describe('versions and follow-ups', () => {
  it('lists the versions with state, effective date, who and note; retire is offered, delete never', async () => {
    fake.sets.push({ id: 'set-seller-IN', audience: 'seller', market: 'IN' })
    fake.versions.push(version('in-v1', 'set-seller-IN', 1, 'published', SELLER_V1))
    const user = await renderTab()
    chooseOption(screen.getByRole('combobox', { name: 'Market' }), 'IN')
    await screen.findByText('Version 1 · published')
    await user.click(screen.getByRole('tab', { name: 'Versions' }))
    const row = (await screen.findByText('v1')).closest('tr')!
    expect(within(row).getByText('Published')).toBeTruthy()
    expect(within(row).getByText('Anika')).toBeTruthy()
    expect(screen.queryByRole('button', { name: /Delete/ })).toBeNull()
    await user.click(within(row).getByRole('button', { name: 'Retire version 1' }))
    const modal = await screen.findByRole('dialog', { name: 'Retire version 1' })
    await user.type(within(modal).getByLabelText(/^Note/), 'Back to Default')
    await user.click(within(modal).getByRole('button', { name: 'Retire' }))
    expect(repo.retireVersion).toHaveBeenCalledWith('in-v1', 'Back to Default')
  })

  it('lists open and overdue follow-ups per account, and marks one done', async () => {
    fake.followups = [
      { id: 'f1', audience: 'seller', partner_id: 'PTR-7', account_id: null, market: 'IN', version_id: 'in-v2', document_key: 'doc-kyc-pan',
        document_label: 'PAN card', reason: 'Document needed', due_on: '2026-12-31', state: 'open', name: 'Kestrel Devices' },
      { id: 'f2', audience: 'seller', partner_id: 'PTR-3', account_id: null, market: 'IN', version_id: 'in-v2', document_key: 'doc-kyc-pan',
        document_label: 'PAN card', reason: 'Document needed', due_on: '2026-11-20', state: 'overdue', name: 'Acme Sensors' },
      { id: 'f3', audience: 'business', partner_id: null, account_id: 'ACC-1', market: 'IN', version_id: 'b-v2', document_key: 'bizdoc-pan',
        document_label: 'PAN card', reason: 'Document needed', due_on: '2026-12-01', state: 'open', name: 'Meridian Foods' },
    ]
    const user = await renderTab()
    await user.click(screen.getByRole('tab', { name: 'Follow-ups' }))
    const rows = (await screen.findAllByRole('row')).slice(1)
    /* Sellers only (the audience picked), by name, with the id under it. */
    expect(rows.map(r => within(r).getAllByRole('cell')[0].textContent)).toEqual(['Acme SensorsPTR-3', 'Kestrel DevicesPTR-7'])
    expect(within(rows[0]).getByText('Overdue')).toBeTruthy()
    expect(screen.getByText('2 open · 1 overdue · sellers')).toBeTruthy()
    await user.type(screen.getByRole('searchbox', { name: 'Search follow-ups' }), 'kestrel')
    expect(screen.queryByText('Acme Sensors')).toBeNull()
    await user.click(screen.getByRole('button', { name: 'Mark done PAN card for Kestrel Devices' }))
    expect(repo.closeFollowup).toHaveBeenCalledWith('f1')
    await waitFor(() => expect(screen.queryByText('Kestrel Devices')).toBeNull())

    chooseOption(screen.getByRole('combobox', { name: 'Audience' }), 'shopper')
    expect(await screen.findByText(/Shoppers are never asked for documents after they sign up/)).toBeTruthy()
  })
})

describe('before migration 20261201100000', () => {
  it('the tab says so calmly, and the rest of the Onboarding screen works', async () => {
    fake.missing = true
    const user = userEvent.setup()
    render(<OperatorOnboarding />)
    expect(await screen.findByText('The applications queue')).toBeTruthy()
    await user.click(screen.getByRole('tab', { name: 'Requirements' }))
    const notice = await screen.findByText(/arrive with migration 20261201100000/)
    expect(notice.closest('.callout--info')).toBeTruthy()
    expect(screen.queryByRole('alert')).toBeNull()
    await user.click(screen.getByRole('tab', { name: 'Applications and journeys' }))
    expect(await screen.findByText('The applications queue')).toBeTruthy()
  })
})
