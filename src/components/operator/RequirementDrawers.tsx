import { useEffect, useState } from 'react'
import { Drawer } from '../ui/Drawer'
import { Toggle } from '../ui/Toggle'
import { Btn, FieldRow, FormField, Select, TextArea, TextInput } from './shared'
import {
  DEFAULT_TYPES, STORABLE_MAX_MB, STORABLE_TYPES, parseTypes, requirementOf, validateDocument, validateStep,
} from '../../lib/onboardingRequirements'
import type {
  Audience, FieldErrors, Requirement, RequirementDocument, RequirementStep, RequirementTask, StepOwner, TaskOwner,
} from '../../lib/onboardingRequirements'

/* The step and document drawers of the Requirements tab (spec 21). Both check
   every field with the lib's validateStep / validateDocument before anything
   is sent; the database's guards say the same thing again. A key is the
   item's identity (an application keeps one file per document key, a gate is
   named after its step key), so it is set when the item is added and shown,
   not edited, afterwards. */

/** A field's error under it, tied to the control by aria-describedby. */
function FieldError({ id, error }: { id: string; error?: string }) {
  if (!error) return null
  return <span id={id} className="c-field__error op-req__err" role="alert">{error}</span>
}

const num = (s: string): number => (s.trim() === '' ? NaN : Number(s))

/* ------------------------------------------------------------------ step -- */

export type StepFields = Omit<RequirementStep, 'id' | 'documents' | 'sort_order'>

type StepForm = {
  key: string; name: string; purpose: string; owner: StepOwner; decided_by: string; is_gate: boolean
  target_days: string; dual_control: boolean; waivable: boolean
  tasks: { key: string; title: string; detail: string; owner: TaskOwner; days: string }[]
}

const toStepForm = (s: RequirementStep | null): StepForm => ({
  key: s?.key ?? '', name: s?.name ?? '', purpose: s?.purpose ?? '', owner: s?.owner ?? 'applicant',
  decided_by: s?.decided_by ?? '', is_gate: s?.is_gate ?? true, target_days: String(s?.target_days ?? 3),
  dual_control: s?.dual_control ?? false, waivable: s?.waivable ?? false,
  tasks: (s?.tasks ?? []).map(t => ({ ...t, days: String(t.days) })),
})

const fromStepForm = (f: StepForm): StepFields => ({
  key: f.key.trim(), name: f.name.trim(), purpose: f.purpose.trim() || null, owner: f.owner,
  decided_by: f.decided_by.trim() || null, is_gate: f.is_gate, target_days: num(f.target_days),
  dual_control: f.dual_control, waivable: f.waivable,
  tasks: f.tasks.map((t): RequirementTask => ({
    key: t.key.trim(), title: t.title.trim(), detail: t.detail.trim(), owner: t.owner, days: num(t.days),
  })),
})

export function StepDrawer({ open, step, audience, otherKeys, onClose, onSave }: {
  open: boolean
  /** Null: a new step. */
  step: RequirementStep | null
  audience: Audience
  /** The version's other step keys. */
  otherKeys: string[]
  onClose: () => void
  /** Resolves to an error to show, or null when saved. */
  onSave: (fields: StepFields) => Promise<string | null>
}) {
  const [form, setForm] = useState<StepForm>(() => toStepForm(step))
  const [tried, setTried] = useState(false)
  const [busy, setBusy] = useState(false)
  const [refused, setRefused] = useState<string | null>(null)

  useEffect(() => {
    if (open) { setForm(toStepForm(step)); setTried(false); setRefused(null) }
  }, [open, step])

  const fields = fromStepForm(form)
  const errors: FieldErrors = validateStep(fields, otherKeys.map(key => ({ key })))
  const shown = tried ? errors : {}
  const set = (patch: Partial<StepForm>) => setForm(f => ({ ...f, ...patch }))
  const setTask = (i: number, patch: Partial<StepForm['tasks'][number]>) =>
    setForm(f => ({ ...f, tasks: f.tasks.map((t, j) => (j === i ? { ...t, ...patch } : t)) }))

  const save = async () => {
    setTried(true)
    if (Object.keys(errors).length) return
    setBusy(true)
    const problem = await onSave(fields)
    setBusy(false)
    if (problem) setRefused(problem)
  }

  const isNew = step === null
  return (
    <Drawer open={open} onClose={onClose} width="min(640px, 100vw)"
      title={isNew ? 'Add a step' : `Edit step: ${step.name}`}
      description="A step is a gate the desk decides, in order. Its documents are edited from the step's list."
      footer={<>
        <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
        <Btn size="sm" loading={busy} onClick={() => { void save() }}>{isNew ? 'Add step' : 'Save step'}</Btn>
      </>}>
      <div className="op-req__form">
        <FieldRow className="c-field-row--form">
          <FormField label="Key" required hint={isNew ? 'Lower-case, e.g. kyc. It names the gate and cannot change later.' : 'Set when the step was added.'}>
            <TextInput value={form.key} readOnly={!isNew} onChange={e => set({ key: e.target.value })}
              aria-invalid={shown.key ? true : undefined} aria-describedby={shown.key ? 'req-step-key-err' : undefined} />
          </FormField>
          <FormField label="Name" required>
            <TextInput value={form.name} onChange={e => set({ name: e.target.value })}
              aria-invalid={shown.name ? true : undefined} aria-describedby={shown.name ? 'req-step-name-err' : undefined} />
          </FormField>
        </FieldRow>
        <FieldError id="req-step-key-err" error={shown.key} />
        <FieldError id="req-step-name-err" error={shown.name} />

        <FormField label="What it is for" hint="Shown to the applicant under the step's name.">
          <TextArea rows={2} value={form.purpose} onChange={e => set({ purpose: e.target.value })} />
        </FormField>

        {audience !== 'shopper' && (
          <>
            <FieldRow className="c-field-row--form">
              <FormField label="Who acts">
                <Select value={form.owner} onChange={e => set({ owner: e.target.value as StepOwner })}>
                  <option value="applicant">The applicant</option>
                  <option value="marketplace">The marketplace</option>
                </Select>
              </FormField>
              <FormField label="Decided by" hint="The desk team, e.g. Risk and compliance.">
                <TextInput value={form.decided_by} onChange={e => set({ decided_by: e.target.value })} />
              </FormField>
              <FormField label="Target days" required>
                <TextInput type="number" min={0} value={form.target_days} onChange={e => set({ target_days: e.target.value })}
                  aria-invalid={shown.target_days ? true : undefined}
                  aria-describedby={shown.target_days ? 'req-step-days-err' : undefined} />
              </FormField>
            </FieldRow>
            <FieldError id="req-step-days-err" error={shown.target_days} />

            <div className="op-req__toggles">
              <Toggle label="A gate (off: a diary entry such as a yearly review)" checked={form.is_gate} onChange={v => set({ is_gate: v })} />
              <Toggle label="Dual control (two people decide)" checked={form.dual_control} onChange={v => set({ dual_control: v })} />
              <Toggle label="Waivable (with a reason, audited)" checked={form.waivable} onChange={v => set({ waivable: v })} />
            </div>
          </>
        )}

        {audience === 'seller' && (
          <fieldset className="op-req__tasks">
            <legend className="c-field__label">Tasks in this step</legend>
            {form.tasks.length === 0 && <p className="op-req__sub">No tasks. A task is something the seller or the desk has to do before the gate clears.</p>}
            {form.tasks.map((t, i) => (
              <div key={i} className="op-req__task" role="group" aria-label={`Task ${i + 1}`}>
                <FieldRow className="c-field-row--form">
                  <FormField label="Task key" compact>
                    <TextInput value={t.key} onChange={e => setTask(i, { key: e.target.value })}
                      aria-invalid={shown[`tasks.${i}.key`] ? true : undefined}
                      aria-describedby={shown[`tasks.${i}.key`] ? `req-task-${i}-key-err` : undefined} />
                  </FormField>
                  <FormField label="Title" compact>
                    <TextInput value={t.title} onChange={e => setTask(i, { title: e.target.value })}
                      aria-invalid={shown[`tasks.${i}.title`] ? true : undefined}
                      aria-describedby={shown[`tasks.${i}.title`] ? `req-task-${i}-title-err` : undefined} />
                  </FormField>
                </FieldRow>
                <FieldRow>
                  <FormField label="Detail" compact>
                    <TextInput value={t.detail} onChange={e => setTask(i, { detail: e.target.value })} />
                  </FormField>
                  <FormField label="Owner" compact>
                    <Select value={t.owner} onChange={e => setTask(i, { owner: e.target.value as TaskOwner })}>
                      <option value="Partner">The seller</option>
                      <option value="Marketplace">The marketplace</option>
                    </Select>
                  </FormField>
                  <FormField label="Days" compact>
                    <TextInput type="number" min={0} className="op-req__num" value={t.days} onChange={e => setTask(i, { days: e.target.value })}
                      aria-invalid={shown[`tasks.${i}.days`] ? true : undefined}
                      aria-describedby={shown[`tasks.${i}.days`] ? `req-task-${i}-days-err` : undefined} />
                  </FormField>
                  <Btn variant="tertiary" size="sm" onClick={() => setForm(f => ({ ...f, tasks: f.tasks.filter((_, j) => j !== i) }))}>
                    Remove<span className="sr-only"> task {i + 1}</span>
                  </Btn>
                </FieldRow>
                {(['key', 'title', 'days'] as const).map(k => (
                  <FieldError key={k} id={`req-task-${i}-${k}-err`} error={shown[`tasks.${i}.${k}`]} />
                ))}
              </div>
            ))}
            <div>
              <Btn variant="secondary" size="sm"
                onClick={() => setForm(f => ({ ...f, tasks: [...f.tasks, { key: '', title: '', detail: '', owner: 'Partner', days: '1' }] }))}>
                Add a task
              </Btn>
            </div>
          </fieldset>
        )}

        {refused && <p role="alert" className="op-req__refused">Not saved: {refused}</p>}
      </div>
    </Drawer>
  )
}

/* -------------------------------------------------------------- document -- */

export type DocumentFields = Omit<RequirementDocument, 'id' | 'sort_order'>

type DocForm = {
  key: string; label: string; applicant_note: string; regulatory_reference: string; requirement: Requirement
  condition: string; validity_months: string; accepted_types: string; max_mb: string; sensitive: boolean; unlocks: string
  stepKey: string
}

const REQUIREMENT_CHOICES: { value: Requirement; label: string; hint: string }[] = [
  { value: 'required', label: 'Mandatory', hint: 'Always asked; the form waits for it.' },
  { value: 'optional', label: 'Optional', hint: 'Asked, but the applicant may skip it.' },
  { value: 'conditional', label: 'Conditional', hint: 'Only when a condition applies; never holds the form.' },
]

const toDocForm = (d: RequirementDocument | null, stepKey: string): DocForm => ({
  key: d?.key ?? '', label: d?.label ?? '', applicant_note: d?.applicant_note ?? '',
  regulatory_reference: d?.regulatory_reference ?? '',
  requirement: d ? requirementOf(d) : 'required', condition: d?.condition ?? '',
  validity_months: d?.validity_months ? String(d.validity_months) : '',
  accepted_types: (d?.accepted_types ?? DEFAULT_TYPES).join(', '),
  max_mb: String(d?.max_mb ?? 15), sensitive: d?.sensitive ?? false, unlocks: d?.unlocks ?? '', stepKey,
})

const fromDocForm = (f: DocForm): DocumentFields => ({
  key: f.key.trim(), label: f.label.trim(), applicant_note: f.applicant_note.trim() || null,
  regulatory_reference: f.regulatory_reference.trim() || null, required: f.requirement === 'required',
  condition: f.requirement === 'conditional' ? (f.condition.trim() || null) : null,
  validity_months: f.validity_months.trim() === '' ? null : num(f.validity_months),
  accepted_types: parseTypes(f.accepted_types), max_mb: num(f.max_mb), sensitive: f.sensitive,
  unlocks: f.unlocks.trim() || null,
})

export function DocumentDrawer({ open, doc, stepKey, steps, audience, otherKeys, onClose, onSave }: {
  open: boolean
  /** Null: a new document. */
  doc: RequirementDocument | null
  /** The step it is (or will be) under. */
  stepKey: string
  /** The draft's steps, to move a document to another. */
  steps: { key: string; name: string }[]
  audience: Audience
  /** Every other document key in the version. */
  otherKeys: string[]
  onClose: () => void
  onSave: (fields: DocumentFields, stepKey: string) => Promise<string | null>
}) {
  const [form, setForm] = useState<DocForm>(() => toDocForm(doc, stepKey))
  const [tried, setTried] = useState(false)
  const [busy, setBusy] = useState(false)
  const [refused, setRefused] = useState<string | null>(null)

  useEffect(() => {
    if (open) { setForm(toDocForm(doc, stepKey)); setTried(false); setRefused(null) }
  }, [open, doc, stepKey])

  const fields = fromDocForm(form)
  const errors = validateDocument(fields, otherKeys)
  if (form.requirement === 'conditional' && !form.condition.trim()) {
    errors.condition = 'Say when it applies, or choose Mandatory or Optional.'
  }
  const shown = tried ? errors : {}
  const set = (patch: Partial<DocForm>) => setForm(f => ({ ...f, ...patch }))
  const invalid = (k: string) => (shown[k] ? { 'aria-invalid': true as const, 'aria-describedby': `req-doc-${k}-err` } : {})

  const save = async () => {
    setTried(true)
    if (Object.keys(errors).length) return
    setBusy(true)
    const problem = await onSave(fields, form.stepKey)
    setBusy(false)
    if (problem) setRefused(problem)
  }

  const isNew = doc === null
  return (
    <Drawer open={open} onClose={onClose} width="min(640px, 100vw)"
      title={isNew ? 'Add a document' : `Edit document: ${doc.label}`}
      description="Check every document against current regulation before publishing."
      footer={<>
        <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
        <Btn size="sm" loading={busy} onClick={() => { void save() }}>{isNew ? 'Add document' : 'Save document'}</Btn>
      </>}>
      <div className="op-req__form">
        <FieldRow className="c-field-row--form">
          <FormField label="Key" required hint={isNew ? 'Lower-case, unique in this version, e.g. doc-kyc-pan.' : 'Set when the document was added.'}>
            <TextInput value={form.key} readOnly={!isNew} onChange={e => set({ key: e.target.value })} {...invalid('key')} />
          </FormField>
          <FormField label="Label" required>
            <TextInput value={form.label} onChange={e => set({ label: e.target.value })} {...invalid('label')} />
          </FormField>
        </FieldRow>
        <FieldError id="req-doc-key-err" error={shown.key} />
        <FieldError id="req-doc-label-err" error={shown.label} />

        <FormField label="Note to the applicant" hint="Shown under the label on the form.">
          <TextArea rows={2} value={form.applicant_note} onChange={e => set({ applicant_note: e.target.value })} />
        </FormField>
        <FormField label="Regulatory reference" hint='The rule it answers to, e.g. "GST registration (CGST Act 2017)".'>
          <TextInput value={form.regulatory_reference} onChange={e => set({ regulatory_reference: e.target.value })} />
        </FormField>

        {audience !== 'shopper' && steps.length > 1 && (
          <FormField label="Step">
            <Select value={form.stepKey} onChange={e => set({ stepKey: e.target.value })}>
              {steps.map(s => <option key={s.key} value={s.key}>{s.name}</option>)}
            </Select>
          </FormField>
        )}

        <fieldset className="c-choice-group">
          <legend className="c-field__label">Mandatory or optional</legend>
          <div className="c-choice-group__options">
            {REQUIREMENT_CHOICES.map(c => (
              <label key={c.value} className="c-choice">
                <input type="radio" name="req-doc-requirement" value={c.value}
                  checked={form.requirement === c.value} onChange={() => set({ requirement: c.value })} />
                <span className="c-choice__text">{c.label}<span className="c-choice__hint">{c.hint}</span></span>
              </label>
            ))}
          </div>
        </fieldset>
        {form.requirement === 'conditional' && (
          <>
            <FormField label="Condition" required hint="In plain words. The desk decides whether it applies to an applicant.">
              <TextInput value={form.condition} placeholder="e.g. only if claiming treaty relief"
                onChange={e => set({ condition: e.target.value })} {...invalid('condition')} />
            </FormField>
            <FieldError id="req-doc-condition-err" error={shown.condition} />
          </>
        )}
        <div className="op-req__toggles">
          <Toggle label="Sensitive (masked under data protection)" checked={form.sensitive} onChange={v => set({ sensitive: v })} />
        </div>

        <FieldRow className="c-field-row--form">
          <FormField label="Valid for (months)" hint="Empty: never expires.">
            <TextInput type="number" min={1} value={form.validity_months} onChange={e => set({ validity_months: e.target.value })} {...invalid('validity_months')} />
          </FormField>
          <FormField label="Accepted file types" required hint={`Any of ${STORABLE_TYPES.join(', ')}: what the document store keeps.`}>
            <TextInput value={form.accepted_types} onChange={e => set({ accepted_types: e.target.value })} {...invalid('accepted_types')} />
          </FormField>
          <FormField label="Largest file (MB)" required hint={`At most ${STORABLE_MAX_MB}.`}>
            <TextInput type="number" min={1} max={STORABLE_MAX_MB} value={form.max_mb} onChange={e => set({ max_mb: e.target.value })} {...invalid('max_mb')} />
          </FormField>
        </FieldRow>
        <FieldError id="req-doc-validity_months-err" error={shown.validity_months} />
        <FieldError id="req-doc-accepted_types-err" error={shown.accepted_types} />
        <FieldError id="req-doc-max_mb-err" error={shown.max_mb} />

        {audience === 'shopper' && (
          <FormField label="What it unlocks" hint='e.g. "eSIM activation".'>
            <TextInput value={form.unlocks} onChange={e => set({ unlocks: e.target.value })} />
          </FormField>
        )}

        {refused && <p role="alert" className="op-req__refused">Not saved: {refused}</p>}
      </div>
    </Drawer>
  )
}
