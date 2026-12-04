import { describe, it, expect } from 'vitest'
import {
  applicationStages, stageSummary,
  answered, optionsOf, splitMulti, joinMulti, toggleMulti,
  stepsOf, outstanding, canSubmit, progress, resumeAt,
  validateStart, looksLikeReference, looksLikeCode, normaliseCode,
  CODE_ALPHABET, CODE_LENGTH,
  deskQueue, waitingDays, canAccept, answerSheet,
  documentsOutstanding, validateDocument, documentPath, safeDocName, DOC_MAX_BYTES,
  acceptOf, docTypesLabel, maxBytesOf, usesDefaultRules,
} from './partnerApplication'
import type {
  FieldSpec, StartDraft, Answers, DeskApplication, DocumentKind, UploadedDocument,
} from './partnerApplication'

const MARKETS = [{ code: 'IN' }, { code: 'AE' }, { code: 'KE' }]

function field(over: Partial<FieldSpec> = {}): FieldSpec {
  return {
    id: 'apply-volume', kind_of: 'seller', gate_id: 'apply', label: 'Expected orders per month',
    hint: null, kind: 'number', options: null, required: true, sort_order: 30, ...over,
  }
}

/* Two gates, four required questions and one optional — small enough to reason
   about and big enough that "all of them" and "the ones on this gate" are
   different answers. */
const FORM: FieldSpec[] = [
  field({ id: 'a1', gate_id: 'apply', label: 'Markets', kind: 'multichoice', options: 'India,Kenya', sort_order: 10 }),
  field({ id: 'a2', gate_id: 'apply', label: 'Volume', sort_order: 20 }),
  field({ id: 'a3', gate_id: 'apply', label: 'Website', required: false, kind: 'text', sort_order: 30 }),
  field({ id: 'k1', gate_id: 'kyc', label: 'Registration number', kind: 'text', sort_order: 40 }),
  field({ id: 'k2', gate_id: 'kyc', label: 'Owners over 25%', kind: 'longtext', sort_order: 50 }),
]

function draft(over: Partial<StartDraft> = {}): StartDraft {
  return {
    email: 'ops@kestrel.example', phone: '+91 80 4000 0000', company: 'Kestrel Devices',
    contact_name: 'R Menon', country: 'IN', kind: 'Reseller', kind_of: 'seller', ...over,
  }
}

describe('what counts as answered', () => {
  it('treats blank, spaces and absent as the same thing', () => {
    /* The single most load-bearing definition here. If these three ever differ,
       a form reports itself complete because somebody pressed space. */
    expect(answered(undefined)).toBe(false)
    expect(answered(null)).toBe(false)
    expect(answered('')).toBe(false)
    expect(answered('   ')).toBe(false)
    expect(answered('\n\t ')).toBe(false)
  })

  it('accepts anything with a character in it, including a bare no', () => {
    /* "false" is an answer to "have you been sanctioned?". Treating a falsy
       string as unanswered would hold the gate on every honest no. */
    expect(answered('false')).toBe(true)
    expect(answered('0')).toBe(true)
    expect(answered('x')).toBe(true)
  })
})

describe('choices', () => {
  it('reads the option list off the field, trimming what the table holds', () => {
    expect(optionsOf({ options: 'India, United Arab Emirates ,Kenya' }))
      .toEqual(['India', 'United Arab Emirates', 'Kenya'])
  })

  it('has no options where there is no list, rather than one empty option', () => {
    expect(optionsOf({ options: null })).toEqual([])
    expect(optionsOf({ options: '' })).toEqual([])
  })

  it('round-trips a multi-select through the single string it is stored as', () => {
    const stored = joinMulti(['India', 'Kenya'])
    expect(splitMulti(stored)).toEqual(['India', 'Kenya'])
  })

  it('adds and removes without disturbing the rest', () => {
    let v = ''
    v = toggleMulti(v, 'India')
    v = toggleMulti(v, 'Kenya')
    expect(splitMulti(v)).toEqual(['India', 'Kenya'])
    v = toggleMulti(v, 'India')
    expect(splitMulti(v)).toEqual(['Kenya'])
  })

  it('leaves nothing behind when the last one is removed', () => {
    /* An emptied multi-select has to be indistinguishable from never answered,
       or it satisfies a required question with no selections in it. */
    const v = toggleMulti(toggleMulti('', 'India'), 'India')
    expect(answered(v)).toBe(false)
  })
})

describe('the form, grouped into gates', () => {
  it('keeps the gates in the order the questions are asked', () => {
    expect(stepsOf(FORM, {}).map(s => s.gate_id)).toEqual(['apply', 'kyc'])
  })

  it('groups regardless of what order the rows arrive in', () => {
    const shuffled = [FORM[3], FORM[1], FORM[4], FORM[0], FORM[2]]
    const steps = stepsOf(shuffled, {})
    expect(steps.map(s => s.gate_id)).toEqual(['apply', 'kyc'])
    expect(steps[0].fields.map(f => f.id)).toEqual(['a1', 'a2', 'a3'])
  })

  it('counts only the required questions towards a gate being done', () => {
    const steps = stepsOf(FORM, { a1: 'India', a2: '400' })
    expect(steps[0].required).toBe(2)
    expect(steps[0].answered).toBe(2)
    /* a3 is optional and blank, and the gate is finished anyway. */
    expect(steps[0].done).toBe(true)
  })

  it('does not call a gate done on a blank required answer', () => {
    expect(stepsOf(FORM, { a1: 'India', a2: '  ' })[0].done).toBe(false)
  })
})

describe('what is outstanding', () => {
  it('lists them in the order they are asked', () => {
    expect(outstanding(FORM, { a2: '400' }).map(f => f.id)).toEqual(['a1', 'k1', 'k2'])
  })

  it('never lists an optional question', () => {
    const all: Answers = { a1: 'India', a2: '400', k1: 'U1234', k2: 'One owner' }
    expect(outstanding(FORM, all)).toEqual([])
  })
})

describe('submitting', () => {
  const complete: Answers = { a1: 'India', a2: '400', k1: 'U1234', k2: 'One owner' }

  it('is allowed once every required question is answered', () => {
    expect(canSubmit(FORM, complete)).toEqual({ ok: true })
  })

  it('names the first thing outstanding rather than just refusing', () => {
    const out = canSubmit(FORM, { a2: '400' })
    expect(out.ok).toBe(false)
    /* "things" rather than "questions": the outstanding list spans questions
       and documents, and a message naming only one of the two would send an
       applicant looking for the wrong thing. */
    expect(out.ok === false && out.reason).toMatch(/3 things are still outstanding, starting with: Markets/)
  })

  it('says "one" rather than "1 questions"', () => {
    const out = canSubmit(FORM, { ...complete, k2: '' })
    expect(out.ok === false && out.reason).toMatch(/^One thing is still outstanding: Owners over 25%/)
  })

  it('refuses on an empty form rather than calling it complete', () => {
    /* The one state where "nothing outstanding" does not mean "everything
       answered" — a form that failed to load has no required questions, so
       every other check here would wave it straight through. */
    const out = canSubmit([], complete)
    expect(out.ok).toBe(false)
    expect(out.ok === false && out.reason).toMatch(/has not loaded/)
  })
})

describe('progress', () => {
  it('counts required questions, not gates', () => {
    /* Seven gates of wildly different sizes make a gate count a misleading
       number: finishing the four-question finance gate is not one seventh. */
    expect(progress(FORM, { a1: 'India' })).toEqual({ required: 4, answered: 1, pct: 25 })
  })

  it('is zero rather than NaN on a form with nothing required', () => {
    expect(progress([field({ required: false })], {}).pct).toBe(0)
  })
})

describe('where somebody coming back is put', () => {
  it('lands on the first gate with something outstanding, not the furthest reached', () => {
    /* Somebody who skipped question a1 and filled in the KYC gate wants to be
       put back in front of a1. */
    const steps = stepsOf(FORM, { a2: '400', k1: 'U1234', k2: 'One owner' })
    expect(resumeAt(steps)).toBe(0)
  })

  it('lands on the last gate when everything is answered — that is where submit is', () => {
    const steps = stepsOf(FORM, { a1: 'India', a2: '400', k1: 'U1234', k2: 'One owner' })
    expect(resumeAt(steps)).toBe(1)
  })

  it('does not return -1 on an empty form', () => {
    expect(resumeAt([])).toBe(0)
  })
})

describe('starting an application', () => {
  it('accepts a complete one', () => {
    expect(validateStart(draft(), MARKETS)).toEqual({ ok: true })
  })

  it('asks for a company name, a contact and a country', () => {
    expect(validateStart(draft({ company: '  ' }), MARKETS).ok).toBe(false)
    expect(validateStart(draft({ contact_name: '' }), MARKETS).ok).toBe(false)
    expect(validateStart(draft({ country: '' }), MARKETS).ok).toBe(false)
    expect(validateStart(draft({ kind: '' }), MARKETS).ok).toBe(false)
  })

  it('catches a typo in the email without being clever about it', () => {
    expect(validateStart(draft({ email: 'ops@kestrel' }), MARKETS).ok).toBe(false)
    expect(validateStart(draft({ email: 'ops.kestrel.example' }), MARKETS).ok).toBe(false)
    /* And lets through the shapes a regex is tempted to reject. An address
       turned away here is an applicant turned away. */
    expect(validateStart(draft({ email: "o'brien+sales@sub.domain.co.uk" }), MARKETS).ok).toBe(true)
  })

  it('accepts a phone number however it is punctuated', () => {
    for (const phone of ['+91 80 4000 0000', '(020) 7946 0958', '+254-20-1234567', '00971 4 123 4567']) {
      expect(validateStart(draft({ phone }), MARKETS).ok, phone).toBe(true)
    }
  })

  it('refuses something that is not a phone number', () => {
    expect(validateStart(draft({ phone: 'call me' }), MARKETS).ok).toBe(false)
    expect(validateStart(draft({ phone: '12345' }), MARKETS).ok).toBe(false)
  })

  it('refuses a country the marketplace does not operate in', () => {
    const out = validateStart(draft({ country: 'GB' }), MARKETS)
    expect(out.ok).toBe(false)
    expect(out.ok === false && out.reason).toMatch(/does not operate there/)
  })

  it('does not refuse every country when the market list has not loaded', () => {
    /* The screen calls this before and after the markets arrive. Refusing on an
       empty list would mean the form rejects a valid country for as long as the
       network takes, and the database still has the last word. */
    expect(validateStart(draft({ country: 'IN' }), []).ok).toBe(true)
  })
})

/* The gates that matter are decisions on paperwork — "Registration, beneficial
 * ownership over 25%, sanctions and PEP screening" is a file somebody reads,
 * not a text box. Before this the application collected prose and an accepted
 * seller arrived at the KYC gate with nothing attached. */
const KINDS: DocumentKind[] = [
  { id: 'd-inc', kind_of: 'seller', gate_id: 'kyc', label: 'Certificate of incorporation', note: null, required: true, sort_order: 10 },
  { id: 'd-ubo', kind_of: 'seller', gate_id: 'kyc', label: 'Ownership declaration', note: null, required: true, sort_order: 20 },
  { id: 'd-ins', kind_of: 'seller', gate_id: 'kyc', label: 'Insurance certificate', note: null, required: false, sort_order: 30 },
]

function upload(kind: string, over: Partial<UploadedDocument> = {}): UploadedDocument {
  return {
    id: `APD-${kind}`, kind_id: kind, name: 'scan.pdf', mime: 'application/pdf',
    bytes: 120_000, path: `APP-2026-0001/ABCD/${kind}-1.pdf`,
    uploaded_at: '2026-08-01T09:00:00Z', ...over,
  }
}

describe('the documents a gate reads', () => {
  const answered4: Answers = { a1: 'India', a2: '400', k1: 'U1234', k2: 'One owner' }

  it('holds a gate open until its required documents are there', () => {
    /* The bug this exists for: counting only the questions let the KYC gate
       read "done" with no certificate of incorporation against it. */
    const withNone = stepsOf(FORM, answered4, KINDS, [])
    expect(withNone.find(s => s.gate_id === 'kyc')!.done).toBe(false)

    const withBoth = stepsOf(FORM, answered4, KINDS, [upload('d-inc'), upload('d-ubo')])
    expect(withBoth.find(s => s.gate_id === 'kyc')!.done).toBe(true)
  })

  it('does not hold a gate open over an optional one', () => {
    const steps = stepsOf(FORM, answered4, KINDS, [upload('d-inc'), upload('d-ubo')])
    const kyc = steps.find(s => s.gate_id === 'kyc')!
    expect(kyc.documents.find(d => d.kind.id === 'd-ins')!.file).toBeNull()
    expect(kyc.done).toBe(true)
  })

  it('counts documents alongside questions, so the total is what is actually asked', () => {
    /* Four required questions plus two required documents. */
    expect(progress(FORM, answered4, KINDS, [])).toEqual({ required: 6, answered: 4, pct: 67 })
    expect(progress(FORM, answered4, KINDS, [upload('d-inc'), upload('d-ubo')]).pct).toBe(100)
  })

  it('lists an outstanding document in the same breath as an outstanding answer', () => {
    /* One list, because an applicant told about the questions, who fixes them
       and is then told about the documents, has been made to go round twice. */
    const out = canSubmit(FORM, { a1: 'India', a2: '400', k1: 'U1234' }, KINDS, [])
    expect(out.ok).toBe(false)
    expect(out.ok === false && out.reason).toMatch(/3 things are still outstanding/)
    expect(out.ok === false && out.reason).toMatch(/Owners over 25%/)
  })

  it('is complete only when both are', () => {
    expect(canSubmit(FORM, answered4, KINDS, []).ok).toBe(false)
    expect(canSubmit(FORM, answered4, KINDS, [upload('d-inc'), upload('d-ubo')])).toEqual({ ok: true })
  })

  it('lists what is outstanding in the order it is asked for', () => {
    expect(documentsOutstanding(KINDS, []).map(k => k.id)).toEqual(['d-inc', 'd-ubo'])
    expect(documentsOutstanding(KINDS, [upload('d-inc')]).map(k => k.id)).toEqual(['d-ubo'])
  })

  it('keeps a gate that asks only for documents and no questions', () => {
    /* Otherwise it is dropped from the form entirely and the applicant is
       never asked for the file at all. */
    const only: DocumentKind[] = [{ ...KINDS[0], gate_id: 'assure' }]
    const steps = stepsOf(FORM, answered4, only, [])
    expect(steps.map(s => s.gate_id)).toContain('assure')
    expect(steps.find(s => s.gate_id === 'assure')!.done).toBe(false)
  })

  it('puts somebody coming back in front of the gate missing a document', () => {
    const steps = stepsOf(FORM, answered4, KINDS, [])
    expect(steps[resumeAt(steps)].gate_id).toBe('kyc')
  })
})

describe('a file the applicant chose', () => {
  const file = (over: Partial<{ name: string; type: string; size: number }> = {}) =>
    ({ name: 'incorporation.pdf', type: 'application/pdf', size: 500_000, ...over })

  it('accepts the shapes a certificate actually arrives in', () => {
    for (const f of [file(), file({ name: 'scan.jpg', type: 'image/jpeg' }),
                     file({ name: 'photo.png', type: 'image/png' })]) {
      expect(validateDocument(f).ok, f.name).toBe(true)
    }
  })

  it('accepts a PDF a browser reported no type for', () => {
    /* Dragged from some file managers, `type` arrives empty. Refusing it would
       refuse the single most common document on the list. */
    expect(validateDocument(file({ type: '' })).ok).toBe(true)
  })

  it('refuses what the desk would have to open in something else', () => {
    expect(validateDocument(file({ name: 'accounts.xlsx', type: 'application/vnd.ms-excel' })).ok).toBe(false)
    expect(validateDocument(file({ name: 'setup.exe', type: 'application/x-msdownload' })).ok).toBe(false)
  })

  it('refuses an empty file rather than storing nothing', () => {
    const out = validateDocument(file({ size: 0 }))
    expect(out.ok).toBe(false)
    expect(out.ok === false && out.reason).toMatch(/empty/)
  })

  it('refuses one over the limit, and says what the limit is', () => {
    const out = validateDocument(file({ size: DOC_MAX_BYTES + 1 }))
    expect(out.ok).toBe(false)
    expect(out.ok === false && out.reason).toMatch(/15\.0 MB/)
  })
})

describe('a document with its own types and size (spec 21)', () => {
  const file = (over: Partial<{ name: string; type: string; size: number }> = {}) =>
    ({ name: 'licence.pdf', type: 'application/pdf', size: 500_000, ...over })
  const rules = { accepted_types: ['pdf'], max_mb: 2 }

  it('takes only the types the version names, and says which', () => {
    expect(validateDocument(file(), rules).ok).toBe(true)
    const png = validateDocument(file({ name: 'licence.png', type: 'image/png' }), rules)
    expect(png.ok === false && png.reason).toMatch(/is not a PDF\./)
    expect(validateDocument(file({ name: 'scan.jpeg', type: '' }), { accepted_types: ['jpg'] }).ok).toBe(true)
  })

  it('holds the version’s size, not the global 15 MB', () => {
    const big = validateDocument(file({ size: 3 * 1024 * 1024 }), rules)
    expect(big.ok === false && big.reason).toMatch(/limit is 2\.0 MB/)
    expect(maxBytesOf(rules)).toBe(2 * 1024 * 1024)
    expect(maxBytesOf({})).toBe(DOC_MAX_BYTES)
  })

  it('knows a document that asks the default list, which reads as it always has', () => {
    expect(usesDefaultRules({ accepted_types: ['pdf', 'jpg', 'png'], max_mb: 15 })).toBe(true)
    expect(usesDefaultRules({ accepted_types: ['png', 'jpeg', 'pdf'], max_mb: 15 })).toBe(true)
    expect(usesDefaultRules({})).toBe(true)
    expect(usesDefaultRules({ accepted_types: ['pdf'], max_mb: 15 })).toBe(false)
    expect(usesDefaultRules({ accepted_types: ['pdf', 'jpg', 'png'], max_mb: 10 })).toBe(false)
  })

  it('refuses HEIC, which the evidence bucket refuses too', () => {
    expect(validateDocument({ name: 'IMG_1.HEIC', type: 'image/heic', size: 1000 }).ok).toBe(false)
  })

  it('builds the picker and the words from the same list', () => {
    expect(acceptOf({ accepted_types: ['pdf', 'jpg'] })).toBe('application/pdf,.pdf,image/jpeg,.jpg,.jpeg')
    expect(acceptOf({ accepted_types: ['docx'] })).toBe('.docx')
    expect(docTypesLabel({ accepted_types: ['pdf', 'png'] })).toBe('PDF or PNG')
    expect(docTypesLabel()).toBe('PDF, JPEG or PNG')
    expect(acceptOf({ accepted_types: ['csv', 'xlsx'] })).toBe('text/csv,.csv,application/vnd.openxmlformats-officedocument.spreadsheetml.sheet,.xlsx')
  })
})

describe('where the bytes go', () => {
  it('puts the reference and the code in the path, because storage has nothing else to check', () => {
    const path = documentPath('APP-2026-0007', 'TP4F2PND9HV8', 'd-inc', 'My Cert.PDF')
    expect(path.startsWith('APP-2026-0007/TP4F2PND9HV8/')).toBe(true)
    /* The shape `application_upload_open` reads back — the first two segments
       are the credential, and the policy splits on exactly this. */
    expect(path.split('/').length).toBe(3)
  })

  it('cannot be talked out of its own folder by a filename', () => {
    const path = documentPath('APP-2026-0007', 'CODE12345678', 'd-inc', '../../etc/passwd')
    expect(path.split('/').length).toBe(3)
    expect(path).toContain('passwd')
    expect(path).not.toContain('..')
  })

  it('lowercases and strips what would change meaning in a URL', () => {
    expect(safeDocName('My Cert (final).PDF')).toBe('my-cert-final.pdf')
    /* A leading dot is a name and not an extension, so `.hidden` has no
       extension at all and the dot is stripped as punctuation like any other. */
    expect(safeDocName('.hidden')).toBe('hidden')
    expect(safeDocName('')).toBe('document')
  })
})

describe('the queue the desk works', () => {
  const app = (over: Partial<DeskApplication> = {}): DeskApplication => ({
    id: 'APP-2026-0001', email: 'a@b.test', phone: '+91 80 4000 0000',
    company: 'Kestrel Devices', contact_name: 'R Menon', country: 'IN', kind: 'Reseller',
    state: 'submitted', kind_of: 'seller', reached: 7,
    started: '2026-07-01T09:00:00Z', last_saved: '2026-07-02T09:00:00Z',
    submitted_on: '2026-07-02T09:00:00Z', partner_id: null, account_id: null, ...over,
  })

  it('separates what is owed from what is not', () => {
    /* A draft is nobody's turn. Mixing the two makes a queue where most rows
       are things nobody is waiting on, which is how a desk learns to ignore
       its own queue. */
    const q = deskQueue([
      app({ id: 'A', state: 'submitted' }),
      app({ id: 'B', state: 'draft', submitted_on: null }),
      app({ id: 'C', state: 'accepted', partner_id: 'PTR-1016' }),
      app({ id: 'D', state: 'withdrawn' }),
    ])
    expect(q.waiting.map(a => a.id)).toEqual(['A'])
    expect(q.drafts.map(a => a.id)).toEqual(['B'])
    expect(q.decided.map(a => a.id).sort()).toEqual(['C', 'D'])
  })

  it('puts the longest wait at the top', () => {
    const q = deskQueue([
      app({ id: 'new', submitted_on: '2026-07-20T09:00:00Z' }),
      app({ id: 'old', submitted_on: '2026-07-02T09:00:00Z' }),
    ])
    expect(q.waiting.map(a => a.id)).toEqual(['old', 'new'])
  })

  it('counts the days somebody has been waiting', () => {
    const now = new Date('2026-07-09T09:00:00Z')
    expect(waitingDays(app({ submitted_on: '2026-07-02T09:00:00Z' }), now)).toBe(7)
    expect(waitingDays(app({ submitted_on: '2026-07-09T08:00:00Z' }), now)).toBe(0)
  })

  it('has no waiting time for something that was never sent', () => {
    expect(waitingDays(app({ state: 'draft', submitted_on: null }))).toBeNull()
    expect(waitingDays(app({ submitted_on: 'not a date' }))).toBeNull()
  })
})

describe('whether the desk can accept one', () => {
  const complete: Answers = { a1: 'India', a2: '400', k1: 'U1234', k2: 'One owner' }
  const app = (over: Partial<DeskApplication> = {}): DeskApplication => ({
    id: 'APP-2026-0001', email: 'a@b.test', phone: '+91 80 4000 0000',
    company: 'Kestrel Devices', contact_name: 'R Menon', country: 'IN', kind: 'Reseller',
    state: 'submitted', kind_of: 'seller', reached: 7,
    started: '2026-07-01T09:00:00Z', last_saved: '2026-07-02T09:00:00Z',
    submitted_on: '2026-07-02T09:00:00Z', partner_id: null, account_id: null, ...over,
  })

  it('accepts a complete one that has been sent', () => {
    expect(canAccept(app(), FORM, complete)).toEqual({ ok: true })
  })

  it('refuses one still being filled in', () => {
    const out = canAccept(app({ state: 'draft' }), FORM, complete)
    expect(out.ok).toBe(false)
    expect(out.ok === false && out.reason).toMatch(/still being filled in/)
  })

  it('refuses one already accepted, and names the partner it became', () => {
    const out = canAccept(app({ state: 'accepted', partner_id: 'PTR-1016' }), FORM, complete)
    expect(out.ok === false && out.reason).toMatch(/already partner PTR-1016/)
  })

  it('refuses a submitted one that is missing an answer the form now wants', () => {
    /* The case the state alone cannot tell you about: the desk adds a question
       after somebody submitted, and a submitted application really is
       incomplete. Checked against the form as it stands, not as it stood. */
    const out = canAccept(app(), FORM, { a1: 'India', a2: '400', k1: 'U1234' })
    expect(out.ok).toBe(false)
    expect(out.ok === false && out.reason).toMatch(/sent before "Owners over 25%" was asked for/)
  })
})

describe('the answer sheet the desk reads', () => {
  it('is grouped by gate, in the order the gates are assessed', () => {
    const sheet = answerSheet(FORM, { a1: 'India' })
    expect(sheet.map(g => g.gate_id)).toEqual(['apply', 'kyc'])
  })

  it('keeps unanswered questions rather than dropping them', () => {
    /* A blank the reviewer cannot see is a blank they cannot ask about. */
    const sheet = answerSheet(FORM, { a1: 'India' })
    const apply = sheet[0].rows
    expect(apply.map(r => r.field.id)).toEqual(['a1', 'a2', 'a3'])
    expect(apply.find(r => r.field.id === 'a2')!.value).toBeNull()
  })

  it('reports a blank answer as absent, not as an empty string', () => {
    const sheet = answerSheet(FORM, { a1: '   ' })
    expect(sheet[0].rows[0].value).toBeNull()
  })
})

describe('the reference and the code', () => {
  it('recognises a reference and rejects what is not one', () => {
    expect(looksLikeReference('APP-2026-0007')).toBe(true)
    expect(looksLikeReference(' app-2026-0007 ')).toBe(true)
    expect(looksLikeReference('APP-2026-7')).toBe(false)
    expect(looksLikeReference('PTR-1009')).toBe(false)
    expect(looksLikeReference('')).toBe(false)
  })

  it('forgives the case and the spacing somebody types a code with', () => {
    expect(normaliseCode(' tp4f-2pnd 9hv8 ')).toBe('TP4F2PND9HV8')
  })

  it('does not invent a character for one that cannot be in a code', () => {
    /* The alphabet excludes 0 and O, 1 and I and L, so a typed 0 has nothing it
       could have been meant as. Mapping it to something would be guessing, and
       the guess would silently fail against a real code anyway. */
    expect(normaliseCode('TP4F2PND9HV0')).toBe('TP4F2PND9HV0')
    expect(looksLikeCode('TP4F2PND9HV0')).toBe(false)
  })

  it('knows the shape of a real code', () => {
    expect(looksLikeCode('TP4F2PND9HV8')).toBe(true)
    expect(looksLikeCode('TP4F2PND9HV')).toBe(false)
    expect(looksLikeCode('')).toBe(false)
  })

  it('describes the alphabet the database actually generates from', () => {
    /* This constant exists only to check against. If the two ever disagree,
       every code the database issues fails the client's own shape test — so
       the excluded characters are asserted rather than trusted. */
    for (const ch of '01OIL') expect(CODE_ALPHABET.includes(ch), ch).toBe(false)
    expect(CODE_LENGTH).toBe(12)
    expect(CODE_ALPHABET.length).toBe(31)
  })
})

describe('the stages the desk reads', () => {
  const at = (state: string, over: Record<string, unknown> = {}) => ({
    state, submitted_on: null, partner_id: null, ...over,
  } as Parameters<typeof applicationStages>[0])

  it('shows a draft part-way through, with nothing decided', () => {
    const st = applicationStages(at('draft'), { answered: 4, required: 9 }, null)
    expect(st.map(s => s.tone)).toEqual(['cleared', 'current', 'pending', 'pending'])
    expect(st[1].note).toBe('4 of 9 answered')
  })

  it('counts a finished draft as filled in without pretending it was sent', () => {
    const st = applicationStages(at('draft'), { answered: 9, required: 9 }, null)
    expect(st[1].tone).toBe('cleared')
    expect(st[2].tone).toBe('pending')
  })

  it('puts a submitted one in front of the desk, and says how long', () => {
    const st = applicationStages(at('submitted', { submitted_on: '2026-08-01' }), { answered: 9, required: 9 }, 3)
    expect(st.map(s => s.tone)).toEqual(['cleared', 'cleared', 'cleared', 'current'])
    expect(st[3].note).toMatch(/3d/)
  })

  it('shows the day it was sent, not the timestamp it was stored as', () => {
    /* `submitted_on` is a timestamptz and rendered raw it reads
       "2026-08-02T18:59:31.483347+00:00" on a tile four words wide. */
    const st = applicationStages(
      at('submitted', { submitted_on: '2026-08-02T18:59:31.483347+00:00' }),
      { answered: 9, required: 9 }, 2,
    )
    expect(st[2].note).toBe('02 Aug 2026')
  })

  it('says today rather than 0d', () => {
    const st = applicationStages(at('submitted'), { answered: 9, required: 9 }, 0)
    expect(st[3].note).toMatch(/today/)
  })

  it('clears every stage once accepted, and names what it became', () => {
    const st = applicationStages(at('accepted', { partner_id: 'PTR-1020' }), { answered: 9, required: 9 }, null)
    expect(st.every(s => s.tone === 'cleared')).toBe(true)
    expect(st[3].note).toContain('PTR-1020')
  })

  it('stops at the decision when withdrawn, rather than showing it cleared', () => {
    const st = applicationStages(at('withdrawn'), { answered: 2, required: 9 }, null)
    expect(st[3].tone).toBe('failed')
    /* And does not claim the form was finished on the way out. */
    expect(st[1].tone).not.toBe('cleared')
  })

  it('summarises in the shape the gate rail uses', () => {
    const draft = stageSummary(applicationStages(at('draft'), { answered: 1, required: 9 }, null))
    expect(draft.cleared).toBe(1)
    expect(draft.total).toBe(4)
    expect(draft.says).toMatch(/Waiting on filled in/)

    const gone = stageSummary(applicationStages(at('withdrawn'), { answered: 1, required: 9 }, null))
    expect(gone.says).toMatch(/^Stopped at Decided/)

    const done = stageSummary(applicationStages(at('accepted'), { answered: 9, required: 9 }, null))
    expect(done.says).toMatch(/Through every stage/)
  })
})
