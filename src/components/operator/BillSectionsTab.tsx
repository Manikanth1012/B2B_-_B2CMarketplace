import { useMemo, useState } from 'react'
import { Lock, Pencil, ChevronUp, ChevronDown } from 'lucide-react'
import { SectionCard, Btn, FormField, TextInput, TextArea, Select, Table, Td, toast, RowActions } from './shared'
import { Drawer } from '../ui/Drawer'
import { Toggle } from '../ui/Toggle'
import { StatusBadge } from '../ui/StatusBadge'
import { Callout } from '../OnboardingJourney'
import { saveBillSection, moveBillSection } from '../../lib/billTemplateRepo'
import type { BillTemplateBook } from '../../lib/billTemplateRepo'
import {
  ruleOf, RULE_LABEL, AUDIENCE_LABEL, ALL_AUDIENCES, templatesUsing, checkSectionEdit, catalogueMove,
} from '../../lib/billTemplate'
import type { Section, SectionEdit, SectionRule, Audience } from '../../lib/billTemplate'

/* Spec 20: the global section rules. The catalogue is global, so a rule set
   here applies to every template; the section kinds themselves are code. */

export function RuleBadge({ rule }: { rule: SectionRule }) {
  if (rule === 'statutory') {
    return <StatusBadge tone="info" icon={<Lock size={12} aria-hidden="true" />}>{RULE_LABEL.statutory}</StatusBadge>
  }
  if (rule === 'mandatory') return <StatusBadge tone="warning">{RULE_LABEL.mandatory}</StatusBadge>
  return <StatusBadge tone="neutral">{RULE_LABEL.optional}</StatusBadge>
}

const arrowId = (id: string, dir: -1 | 1) => `bill-section-${id}-${dir < 0 ? 'up' : 'down'}`

export function BillSectionsTab({ book, onChanged }: { book: BillTemplateBook; onChanged: () => Promise<void> }) {
  const [editing, setEditing] = useState<Section | null>(null)
  const [moving, setMoving] = useState(false)
  const builtIns = useMemo(
    () => book.sections.filter(s => !s.custom).sort((a, b) => a.sort_order - b.sort_order),
    [book.sections])

  if (!book.rulesReady) {
    return (
      <Callout tone="info" title="Section rules arrive with migration 20261128200000">
        Until it is applied, the sections required by law stay fixed and every other section is optional,
        exactly as before. Templates, assignments and the preview carry on as they are.
      </Callout>
    )
  }

  /* aria-disabled rather than disabled, with the refusal here: a natively
     disabled button drops focus to the page, so a keyboard user pressing Up
     twice lost their place after the first press. Focus is put back on the
     same arrow of the moved row once the list has reloaded. */
  const move = async (s: Section, dir: -1 | 1, allowed: boolean) => {
    if (moving || !allowed) return
    setMoving(true)
    const r = await moveBillSection(s.id, dir)
    setMoving(false)
    if (!r.ok) { toast(r.reason, 'error'); return }
    toast(r.note ?? 'Order saved')
    await onChanged()
    document.getElementById(arrowId(s.id, dir))?.focus()
  }

  return (
    <>
      <Callout tone="info" title="Section kinds are code, not configuration">
        Each section has rendering code behind it, so a new kind of section is a change to the product rather
        than a row here. This tab sets whether a section is required, who it is offered to, and where it lands
        on a new template. A heading and text for one template is added on that template.
      </Callout>

      <SectionCard title="Sections" subtitle={`${builtIns.length} sections, in the order a new template starts with`}>
        <Table headers={['Section', 'Rule', 'Offered to', 'Templates using it', 'Order', 'Actions']}>
          {builtIns.map((s, n) => {
            const using = templatesUsing(s, book.templates, book.chosen)
            const up = catalogueMove(book.sections, s.id, -1)
            const down = catalogueMove(book.sections, s.id, 1)
            return (
              <tr key={s.id} style={{ borderBottom: '1px solid var(--border-light)' }}>
                <Td kind="text" style={{ maxWidth: '46ch' }}>
                  <div style={{ fontWeight: 600, color: 'var(--text)' }}>{s.label}</div>
                  <div className="c-sub">{s.note}</div>
                </Td>
                <Td kind="status"><RuleBadge rule={ruleOf(s)} /></Td>
                <Td kind="text">{s.audiences.map(a => AUDIENCE_LABEL[a]).join(', ')}</Td>
                <Td kind="text" style={{ maxWidth: '32ch' }}>
                  <div>{using.length}</div>
                  {using.length > 0 && <div className="c-sub">{using.map(t => t.name).join(', ')}</div>}
                </Td>
                <Td kind="num" nowrap>
                  <div style={{ display: 'inline-flex', gap: '4px', alignItems: 'center' }}>
                    <span>{n + 1}</span>
                    <Btn variant="tertiary" size="sm" icon id={arrowId(s.id, -1)} aria-label={`Move ${s.label} up`}
                      aria-disabled={moving || !up} title={up ? undefined : 'It cannot move that way.'}
                      onClick={() => void move(s, -1, !!up)}><ChevronUp size={14} aria-hidden="true" /></Btn>
                    <Btn variant="tertiary" size="sm" icon id={arrowId(s.id, 1)} aria-label={`Move ${s.label} down`}
                      aria-disabled={moving || !down} title={down ? undefined : 'It cannot move that way.'}
                      onClick={() => void move(s, 1, !!down)}><ChevronDown size={14} aria-hidden="true" /></Btn>
                  </div>
                </Td>
                <Td>
                  <RowActions label={s.label} actions={[
                    { id: 'edit', label: 'Edit', variant: 'secondary', srOnly: s.label, icon: <Pencil size={12} />,
                      onClick: () => setEditing(s) },
                  ]} />
                </Td>
              </tr>
            )
          })}
        </Table>
      </SectionCard>

      {editing && (
        <SectionDrawer key={editing.id} section={editing} book={book}
          onClose={() => setEditing(null)}
          onSaved={async () => { await onChanged(); setEditing(null) }} />
      )}
    </>
  )
}

function SectionDrawer({ section, book, onClose, onSaved }: {
  section: Section; book: BillTemplateBook; onClose: () => void; onSaved: () => Promise<void>
}) {
  const statutory = ruleOf(section) === 'statutory'
  const [edit, setEdit] = useState<SectionEdit>({
    label: section.label, note: section.note, rule: ruleOf(section), audiences: [...section.audiences],
  })
  const [confirming, setConfirming] = useState(false)
  const [saving, setSaving] = useState(false)
  const verdict = checkSectionEdit(section, edit, book.templates, book.chosen)
  const lacking = verdict.ok ? verdict.lacking : []

  const setAud = (a: Audience, on: boolean) => {
    setConfirming(false)
    setEdit(e => ({ ...e, audiences: on ? ALL_AUDIENCES.filter(x => x === a || e.audiences.includes(x)) : e.audiences.filter(x => x !== a) }))
  }

  const save = async (add: boolean) => {
    if (!verdict.ok) return
    if (lacking.length && !add) { setConfirming(true); return }
    setSaving(true)
    const r = await saveBillSection({ id: section.id, edit, addToTemplates: add })
    setSaving(false)
    if (!r.ok) { toast(r.reason, 'error'); return }
    toast(r.note ?? 'Saved')
    await onSaved()
  }

  const n = lacking.length
  const plural = n === 1 ? 'template' : 'templates'

  return (
    <Drawer open onClose={onClose} title={`Edit ${section.label}`}
      description="A rule here applies to every template. Existing templates keep their own order."
      footer={confirming ? (
        <>
          <Btn variant="secondary" size="sm" onClick={() => setConfirming(false)}>Back</Btn>
          <Btn size="sm" loading={saving} onClick={() => void save(true)}>Add to the {n} {plural}</Btn>
        </>
      ) : (
        <>
          <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
          <Btn size="sm" loading={saving} disabled={!verdict.ok} onClick={() => void save(false)}>Save section</Btn>
        </>
      )}>
      <FormField label="Label" required>
        <TextInput value={edit.label} onChange={e => setEdit(x => ({ ...x, label: e.target.value }))} />
      </FormField>
      <FormField label="Note" hint="Shown beside the section in the template editor.">
        <TextArea rows={2} value={edit.note} onChange={e => setEdit(x => ({ ...x, note: e.target.value }))} />
      </FormField>

      {statutory ? (
        <div className="c-field">
          <div className="c-field__label">Rule</div>
          <RuleBadge rule="statutory" />
          <div className="c-field__hint">A tax document without it is not a bill, so its rule and audiences are fixed.</div>
        </div>
      ) : (
        <FormField label="Rule" hint="Mandatory: every template offered one of its audiences carries it.">
          <Select value={edit.rule} onChange={e => { setConfirming(false); setEdit(x => ({ ...x, rule: e.target.value as SectionRule })) }}>
            <option value="optional">{RULE_LABEL.optional}</option>
            <option value="mandatory">{RULE_LABEL.mandatory}</option>
          </Select>
        </FormField>
      )}

      <fieldset className="c-field" style={{ border: 0, padding: 0, margin: 0 }}>
        <legend className="c-field__label">Offered to</legend>
        <div style={{ display: 'flex', flexDirection: 'column', gap: '8px' }}>
          {ALL_AUDIENCES.map(a => (
            <Toggle key={a} label={AUDIENCE_LABEL[a]} checked={edit.audiences.includes(a)}
              disabled={statutory} onChange={on => setAud(a, on)} />
          ))}
        </div>
      </fieldset>

      {!verdict.ok && (
        <div role="alert" style={{ marginTop: '12px' }}>
          <Callout tone="danger" title="This cannot be saved">{verdict.reason}</Callout>
        </div>
      )}
      {verdict.ok && n > 0 && (
        <div role={confirming ? 'alert' : undefined} style={{ marginTop: '12px' }}>
          <Callout tone="warning" title={`${n} ${plural} ${n === 1 ? "does" : "do"} not carry ${edit.label}`}>
            <ul style={{ margin: '4px 0 0', paddingLeft: '16px' }}>
              {lacking.map(t => <li key={t.id}>{t.name}</li>)}
            </ul>
            Making it mandatory adds it to {n === 1 ? 'it' : 'them'}, at the position the catalogue gives it.
            Nothing else on {n === 1 ? 'it' : 'them'} changes.
            <div className="c-sub" style={{ marginTop: '4px' }}>
              A template for any audience counts only when the section is offered to all three audiences.
            </div>
          </Callout>
        </div>
      )}
    </Drawer>
  )
}
