import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'

/* The apply form asks for the documents of the requirement version its
   application was stamped with (spec 21), through
   application_requirement_documents; before migration 20261201100000 it falls
   back to application_document_kinds. Supabase is a stand-in that answers by
   table or function name. */
type Res = { data: unknown; error: unknown }
const db = vi.hoisted(() => {
  const tables: Record<string, Res> = {}
  const rpcs: Record<string, Res> = {}
  const calls: string[] = []
  const upload = vi.fn(async () => ({ data: {}, error: null }))
  function builder(table: string) {
    calls.push(table)
    const b: Record<string, unknown> = {}
    for (const op of ['select', 'insert', 'update', 'delete', 'eq', 'in', 'order', 'limit']) b[op] = () => b
    const res = () => tables[table] ?? { data: [], error: null }
    b.single = () => Promise.resolve(res())
    b.maybeSingle = () => Promise.resolve(res())
    b.then = (ok: (v: unknown) => unknown, bad?: (e: unknown) => unknown) => Promise.resolve(res()).then(ok, bad)
    return b
  }
  const rpc = vi.fn((name: string) => {
    calls.push(`rpc:${name}`)
    return Promise.resolve(rpcs[name] ?? { data: null, error: { code: 'PGRST202', message: `Could not find the function public.${name} in the schema cache` } })
  })
  return {
    tables, rpcs, calls, upload, rpc, from: vi.fn((t: string) => builder(t)),
    storage: { from: () => ({ upload, remove: vi.fn(async () => ({ data: {}, error: null })) }) },
  }
})

vi.mock('../../lib/supabase', () => ({ supabase: { from: db.from, rpc: db.rpc, storage: db.storage } }))

import { ApplyToSell } from './ApplyToSell'
import { ToastHost } from '../operator/shared'

const MISSING = { data: null, error: { code: 'PGRST202', message: 'Could not find the function in the schema cache' } }

const FIELDS = [
  { id: 'apply-volume', kind_of: 'seller', gate_id: 'apply', label: 'Expected orders per month', hint: null, kind: 'number', options: null, required: true, sort_order: 10 },
  { id: 'kyc-reg', kind_of: 'seller', gate_id: 'kyc', label: 'Registration number', hint: null, kind: 'text', options: null, required: true, sort_order: 20 },
]

/* Today's list, as application_document_kinds holds it. */
const LEGACY = [
  { id: 'doc-kyc-inc', kind_of: 'seller', gate_id: 'kyc', label: 'Certificate of incorporation', note: 'Issued by the registrar', required: true, sort_order: 20 },
  { id: 'doc-kyc-ubo', kind_of: 'seller', gate_id: 'kyc', label: 'Ownership chart', note: null, required: false, sort_order: 30 },
]

/* Version 1 of default, seeded from it: same keys, labels, notes and requirement. */
const V1 = [
  { key: 'doc-kyc-inc', label: 'Certificate of incorporation', step_key: 'kyc', applicant_note: 'Issued by the registrar', regulatory_reference: null,
    required: true, condition: null, accepted_types: ['pdf', 'jpg', 'png'], max_mb: 15, sensitive: false, sort_order: 20 },
  { key: 'doc-kyc-ubo', label: 'Ownership chart', step_key: 'kyc', applicant_note: null, regulatory_reference: null,
    required: false, condition: null, accepted_types: ['pdf', 'jpg', 'png'], max_mb: 15, sensitive: true, sort_order: 30 },
]

/* A later version adds a required PAN card (PDF only, 2 MB) and a conditional treaty form. */
const V2 = [
  ...V1,
  { key: 'doc-kyc-pan', label: 'PAN card', step_key: 'kyc', applicant_note: 'Both sides on one page', regulatory_reference: 'Income-tax Act 1961',
    required: true, condition: null, accepted_types: ['pdf'], max_mb: 2, sensitive: true, sort_order: 40 },
  { key: 'doc-kyc-treaty', label: 'Tax residency certificate', step_key: 'kyc', applicant_note: null, regulatory_reference: null,
    required: true, condition: 'only if claiming treaty relief', accepted_types: ['pdf'], max_mb: 5, sensitive: false, sort_order: 50 },
]

function seed(stamped: Res) {
  for (const k of Object.keys(db.tables)) delete db.tables[k]
  for (const k of Object.keys(db.rpcs)) delete db.rpcs[k]
  db.calls.length = 0
  db.upload.mockClear()
  db.tables.application_fields = { data: FIELDS, error: null }
  db.tables.markets = { data: [{ code: 'IN', name: 'India' }], error: null }
  db.tables.application_document_kinds = { data: LEGACY, error: null }
  db.tables.onboarding_requirement_documents = { data: [], error: null }
  db.rpcs.resolve_requirement_version = { data: 'ver-default-1', error: null }
  db.rpcs.resume_application = { data: [{ reference: 'APP-2026-0007', state: 'draft', kind_of: 'seller', company: 'Acme Devices', email: 'a@acme.test', phone: '1', contact_name: 'A', country: 'IN', kind: 'Reseller', reached: 2, started: '2026-11-30', last_saved: '2026-11-30', submitted_on: null }], error: null }
  db.rpcs.answers_for_application = { data: [{ field_id: 'apply-volume', value: '10' }, { field_id: 'kyc-reg', value: 'U12345' }], error: null }
  db.rpcs.documents_for_application = { data: [], error: null }
  db.rpcs.application_requirement_documents = stamped
}

async function resume(kindOf: 'seller' | 'business' = 'seller') {
  const user = userEvent.setup()
  render(<><ApplyToSell kindOf={kindOf} startAt="resume" onLeave={() => {}} onSignIn={() => {}} /><ToastHost /></>)
  await user.type(screen.getByLabelText(/Reference/), 'APP-2026-0007')
  await user.type(screen.getByLabelText(/Access code/), 'ABCD-EFGH-JKMN')
  await user.click(screen.getByRole('button', { name: 'Continue' }))
  /* Everything is answered, so it lands on the step with documents outstanding. */
  await screen.findByText('Documents this gate reads')
  return user
}

const asked = () => Array.from(document.querySelectorAll('input[type="file"]')).map(i => i.getAttribute('aria-label'))

beforeEach(() => seed(MISSING))
afterEach(cleanup)

describe('the apply form asks for its application’s requirement version', () => {
  it('with version 1 seeded, asks exactly what it asked before the migration', async () => {
    seed(MISSING)
    await resume()
    const before = asked()
    expect(db.calls).toContain('application_document_kinds')
    cleanup()

    seed({ data: V1, error: null })
    await resume()
    expect(asked()).toEqual(before)
    expect(before).toEqual(['Upload Certificate of incorporation', 'Upload Ownership chart'])
    expect(db.calls).toContain('rpc:application_requirement_documents')
    expect(db.calls).not.toContain('application_document_kinds')
    expect(screen.getByText('Issued by the registrar')).toBeTruthy()
    /* The same words as before: one sentence on types and size for the gate,
       none per document, since version 1 asks the default list. */
    expect(screen.getByText(/PDF, JPEG or PNG, up to 15\.0 MB each\./)).toBeTruthy()
    expect(screen.queryByText(/^PDF, JPEG or PNG, up to 15\.0 MB$/)).toBeNull()
    /* Only the certificate holds the form, as before. */
    expect(screen.getByText(/One thing is still outstanding: Certificate of incorporation/)).toBeTruthy()
  })

  it('a later version that adds a required document asks for it, with its note, types and size', async () => {
    seed({ data: V2, error: null })
    await resume()
    expect(asked()).toEqual([
      'Upload Certificate of incorporation', 'Upload Ownership chart', 'Upload PAN card', 'Upload Tax residency certificate',
    ])
    expect(screen.getByText('Both sides on one page')).toBeTruthy()
    expect(screen.getByText('PDF, up to 2.0 MB')).toBeTruthy()
    expect(screen.getByText(/conditional: only if claiming treaty relief/)).toBeTruthy()
    /* The new document holds submission; the conditional one never does. */
    expect(screen.getByText(/2 things are still outstanding, starting with: Certificate of incorporation/)).toBeTruthy()
    expect(screen.getByLabelText('Upload PAN card').getAttribute('accept')).toBe('application/pdf,.pdf')
  })

  it('refuses a file of the wrong type or size before anything is sent', async () => {
    seed({ data: V2, error: null })
    await resume()
    const pan = screen.getByLabelText('Upload PAN card')
    fireEvent.change(pan, { target: { files: [new File(['x'], 'pan.png', { type: 'image/png' })] } })
    expect(await screen.findByText(/pan\.png is not a PDF/)).toBeTruthy()
    const big = new File([new Uint8Array(3 * 1024 * 1024)], 'pan.pdf', { type: 'application/pdf' })
    fireEvent.change(pan, { target: { files: [big] } })
    expect(await screen.findByText(/the limit is 2\.0 MB/)).toBeTruthy()
    expect(db.upload).not.toHaveBeenCalled()
    expect(db.calls).not.toContain('rpc:record_application_document')

    /* The right file goes up against the document's key. */
    db.rpcs.record_application_document = { data: null, error: null }
    fireEvent.change(pan, { target: { files: [new File(['%PDF'], 'pan.pdf', { type: 'application/pdf' })] } })
    await waitFor(() => expect(db.upload).toHaveBeenCalledTimes(1))
    expect((db.upload.mock.calls[0] as unknown[])[0]).toMatch(/^APP-2026-0007\/ABCDEFGHJKMN\/doc-kyc-pan-/)
  })

  it('a step a later version adds is named from the version, never by its position', async () => {
    seed({ data: [
      { key: 'bizdoc-inc', label: 'Certificate of incorporation', step_key: 'verify', step_name: 'Company verification', step_purpose: null, step_sort: 1,
        applicant_note: null, regulatory_reference: null, required: true, condition: null, accepted_types: ['pdf'], max_mb: 15, sensitive: false, sort_order: 10 },
      { key: 'bizdoc-esg', label: 'Sustainability policy', step_key: 'esg', step_name: 'Sustainability review', step_purpose: 'Your published environmental policy.', step_sort: 2,
        applicant_note: null, regulatory_reference: null, required: true, condition: null, accepted_types: ['pdf'], max_mb: 15, sensitive: false, sort_order: 20 },
    ], error: null })
    db.tables.application_fields = { data: [
      { id: 'verify-reg', kind_of: 'business', gate_id: 'verify', label: 'Registration number', hint: null, kind: 'text', options: null, required: true, sort_order: 10 },
    ], error: null }
    db.rpcs.answers_for_application = { data: [{ field_id: 'verify-reg', value: 'U1' }], error: null }
    const user = await resume('business')
    expect(screen.getByRole('heading', { name: '1. Company verification' })).toBeTruthy()
    /* The second step is the new one, not "Tax registration", the old second business step. */
    await user.click(screen.getByRole('button', { name: /Sustainability review/ }))
    expect(await screen.findByRole('heading', { name: '2. Sustainability review' })).toBeTruthy()
    expect(screen.getByText(/Your published environmental policy\./)).toBeTruthy()
    expect(screen.queryByText(/Tax registration/)).toBeNull()
    expect(screen.getByLabelText('Upload Sustainability policy')).toBeTruthy()
  })
})
