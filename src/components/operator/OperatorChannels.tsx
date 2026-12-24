import { useState, useEffect } from 'react'
import { Pager, usePaging } from '../Pager'
import { supabase } from '../../lib/supabase'
import type { OperatorChannel } from '../../types'
import { SectionCard, Table, Td, StatusPill, EmptyState, Btn, Modal, FormField, TextInput, Select, TextArea, toast, ConfirmDialog, PageHeader, RowActions } from './shared'
import { money } from '../../lib/notifications'
import type { Rate } from '../../lib/notifications'
import { DeliveryChannels } from './DeliveryChannels'
import { loadDeliveryBook } from '../../lib/notifyRepo'
import type { DeliveryBook } from '../../lib/notifyRepo'
import { PageLoading } from '../ui/PageLoading'

/* Operator › Channels. With migration 20261224100000 it is the delivery
   screen (spec 37): the mode, gateways, keys, webhooks, health and test
   sends. Before it, the channel master as it was. */
export function OperatorChannels({ load = loadDeliveryBook }: { load?: () => Promise<DeliveryBook> } = {}) {
  const [book, setBook] = useState<DeliveryBook | null>(null)
  useEffect(() => { void load().then(setBook) }, [load])
  if (!book) return <PageLoading label="Loading channels…" />
  if (!book.available) return <LegacyChannels />
  return <DeliveryChannels book={book} reload={async () => setBook(await load())} />
}

function LegacyChannels() {
  /* What the marketplace pays a carrier is not one number and not one currency.
     Route Mobile bills Indian termination in rupees and Kenyan termination in
     shillings; SES bills in dollars. This screen used to hold a single
     `unit_cost` column and render it in the reporting currency by assumption,
     which is the same class of bug as a price that is "dollars because somebody
     typed a dollar sign". The rates live in `channel_rate`, one per channel and
     destination, each carrying the currency it is quoted in. */
  const [rates, setRates] = useState<Rate[]>([])
  const [channels, setChannels] = useState<OperatorChannel[]>([])
  const [loading, setLoading] = useState(true)
  const [editModal, setEditModal] = useState<OperatorChannel | null>(null)
  const [addModal, setAddModal] = useState(false)
  const [deleting, setDeleting] = useState<OperatorChannel | null>(null)

  useEffect(() => {
    void (async () => {
      const [c, r] = await Promise.all([
        supabase.from('operator_channels').select('*').order('sort_order'),
        supabase.from('channel_rate').select('*').is('effective_to', null).order('destination'),
      ])
      if (c.data) setChannels(c.data as OperatorChannel[])
      if (r.data) setRates(r.data as Rate[])
      setLoading(false)
    })()
  }, [])

  /* Above the loading guard: `usePaging` is a hook, and a hook after an
     early return runs on some renders and not others. */
  const page = usePaging(channels)

  if (loading) return <div style={{ textAlign: 'center', padding: '40px' }}><div className="spinner" style={{ margin: '0 auto' }} /></div>

  const refresh = async () => {
    const { data } = await supabase.from('operator_channels').select('*').order('sort_order')
    if (data) setChannels(data as OperatorChannel[])
  }

  const handleToggle = async (c: OperatorChannel) => {
    await supabase.from('operator_channels').update({ enabled: !c.enabled }).eq('id', c.id)
    toast(`Channel ${c.enabled ? 'disabled' : 'enabled'}`)
    await refresh()
  }

  const handleDelete = async (id: string) => {
    await supabase.from('operator_channels').delete().eq('id', id)
    toast('Channel deleted')
    await refresh()
  }

  const handleSave = async (c: OperatorChannel) => {
    if (c.id) {
      await supabase.from('operator_channels').update(c).eq('id', c.id)
      toast('Channel updated')
    } else {
      const id = `ch-${Date.now()}`
      const sortOrder = channels.length > 0 ? Math.max(...channels.map(x => x.sort_order)) + 1 : 0
      await supabase.from('operator_channels').insert({ ...c, id, sort_order: sortOrder })
      toast('Channel created')
    }
    await refresh()
    setEditModal(null)
    setAddModal(false)
  }

  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: '20px' }}>
      <PageHeader title="Channels"
        description={`${channels.length} channels · ${channels.filter(c => c.enabled).length} enabled · ${channels.filter(c => c.is_primary).length} primary`}
        actions={<Btn onClick={() => setAddModal(true)}>New channel</Btn>} />

      {/* Twelve columns did not fit, and the twelfth held the buttons. Two pairs
          collapse because each pair was always one fact: a transport and its
          protocol are how the message is carried, and whether a channel is
          primary is part of its status rather than a column of dashes beside it. */}
      <SectionCard title="Channel Master" subtitle="A channel is what the customer experiences; a provider is what carries it.">
        {channels.length === 0 ? <EmptyState message="No channels configured" /> : (
          <><Table headers={['Name', 'Type', 'Transport', 'Sender', 'Throughput', 'Rates', 'Success', 'Receipt', 'Status', 'Actions']}>
            {page.rows.map(c => (
              <tr key={c.id}>
                <Td kind="text" clamp={2} style={{ maxWidth: '24ch' }} title={c.name}>{c.name}</Td>
                <Td kind="text" nowrap>{c.type}</Td>
                <Td kind="text" nowrap>
                  {c.transport}
                  <div className="c-sub">{c.protocol}</div>
                </Td>
                <Td kind="text" clamp={2} style={{ maxWidth: '24ch' }} title={c.sender}>{c.sender}</Td>
                <Td kind="num">{c.throughput}/s</Td>
                <Td kind="num">
                  {(() => {
                    /* Per destination, in the carrier's own currency. One
                       number here used to stand for all three markets and was
                       printed in the reporting currency by assumption. */
                    const mine = rates.filter(r => r.channel_id === c.id && !r.effective_to)
                    if (mine.length === 0) return <span style={{ color: 'var(--danger)' }}>not priced</span>
                    return mine.map(r => (
                      <div key={r.id}>
                        {r.destination === 'default' ? 'else' : r.destination} {money(r.unit_rate, r.currency)}
                      </div>
                    ))
                  })()}
                </Td>
                <Td kind="num">{c.success_rate > 0 ? `${c.success_rate}%` : '—'}</Td>
                <Td kind="status">{c.has_receipt ? 'Yes' : <span style={{ color: 'var(--warning)', fontWeight: 600 }}>No</span>}</Td>
                <Td kind="status">
                  <StatusPill status={c.enabled ? 'active' : 'paused'} />
                  {c.is_primary && (
                    <div style={{ color: 'var(--brand-navy)', fontWeight: 700, marginTop: '2px' }}>Primary</div>
                  )}
                </Td>
                <Td>
                  <RowActions label={c.name} actions={[
                    { id: 'edit', label: 'Edit', variant: 'secondary', srOnly: c.name, onClick: () => setEditModal(c) },
                    { id: 'toggle', label: c.enabled ? 'Disable' : 'Enable', variant: 'secondary', srOnly: c.name, onClick: () => handleToggle(c) },
                    { id: 'delete', label: 'Delete', variant: 'danger', srOnly: c.name, onClick: () => setDeleting(c) },
                  ]} />
                </Td>
              </tr>
            ))}
          </Table>
          <div style={{ padding: '0 18px 12px' }}><Pager page={page} noun="channels" /></div></>
        )}
      </SectionCard>

      <SectionCard title="Delivery Notes" subtitle="Push has no true delivery receipt — acceptance only, not that a handset displayed anything">
        <div style={{ padding: '20px' }}>
          <ul style={{ paddingLeft: '20px', display: 'flex', flexDirection: 'column', gap: '8px' }}>
            <li style={{ fontSize: 'var(--text-sm)', color: 'var(--text-secondary)' }}>Push success rate is <strong>not averaged</strong> into the platform-wide delivery figure.</li>
            <li style={{ fontSize: 'var(--text-sm)', color: 'var(--text-secondary)' }}>Hard rejections (invalid number, unsubscribed, blocked) are <strong>never retried</strong>.</li>
            <li style={{ fontSize: 'var(--text-sm)', color: 'var(--text-secondary)' }}>Failover is automatic after a defined number of attempts on the primary.</li>
            <li style={{ fontSize: 'var(--text-sm)', color: 'var(--text-secondary)' }}>Cost is <strong>per destination and per segment</strong>, in the currency the carrier bills in — a 300-character SMS is two segments and is billed as two.</li>
            <li style={{ fontSize: 'var(--text-sm)', color: 'var(--text-secondary)' }}>Rates, credentials, sender registration and failover are configured under <strong>Notifications → Channels</strong>, where a check can be run against them.</li>
          </ul>
        </div>
      </SectionCard>

      <ConfirmDialog open={deleting !== null} onClose={() => setDeleting(null)}
        onConfirm={() => { if (deleting) void handleDelete(deleting.id) }}
        title="Delete channel?"
        message={`${deleting?.name ?? 'This channel'} will be removed. This can't be undone.`}
        confirmLabel="Delete channel" danger />
      {(editModal || addModal) && <ChannelModal channel={editModal} onClose={() => { setEditModal(null); setAddModal(false) }} onSave={handleSave} />}
    </div>
  )
}

function ChannelModal({ channel, onClose, onSave }: { channel: OperatorChannel | null; onClose: () => void; onSave: (c: OperatorChannel) => void }) {
  const [form, setForm] = useState<OperatorChannel>(channel || {
    id: '', name: '', type: 'digital', transport: '', protocol: 'REST', sender: '', throughput: 100,
    success_rate: 0, region: 'global', has_receipt: true, is_primary: false, enabled: true, note: '', sort_order: 0,
  })
  useEffect(() => { if (channel) setForm(channel) }, [channel])

  const handleSave = () => {
    if (!form.name.trim()) { toast('Channel name is required', 'error'); return }
    if (!form.transport.trim()) { toast('Transport is required', 'error'); return }
    onSave(form)
  }

  return (
    <Modal open onClose={onClose} title={channel ? 'Edit Channel' : 'New Channel'}
      footer={<><Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn><Btn size="sm" onClick={handleSave}>Save</Btn></>}>
      <div style={{ display: 'flex', gap: '12px' }}>
        <div style={{ flex: 1 }}><FormField label="Name" required><TextInput value={form.name} onChange={(e) => setForm({ ...form, name: e.target.value })} /></FormField></div>
        <div style={{ flex: 1 }}><FormField label="Type"><Select value={form.type} onChange={(e) => setForm({ ...form, type: e.target.value })}><option value="digital">Digital</option><option value="telecom">Telecom</option></Select></FormField></div>
      </div>
      <div style={{ display: 'flex', gap: '12px' }}>
        <div style={{ flex: 1 }}><FormField label="Transport" required><TextInput value={form.transport} onChange={(e) => setForm({ ...form, transport: e.target.value })} placeholder="e.g. Route Mobile, AWS SES" /></FormField></div>
        <div style={{ flex: 1 }}><FormField label="Protocol"><TextInput value={form.protocol} onChange={(e) => setForm({ ...form, protocol: e.target.value })} placeholder="e.g. SMPP 3.4, REST, SMTP" /></FormField></div>
      </div>
      <FormField label="Sender identity"><TextInput value={form.sender} onChange={(e) => setForm({ ...form, sender: e.target.value })} placeholder="e.g. AVENTA, noreply@aventa.com" /></FormField>
      <div style={{ display: 'flex', gap: '12px' }}>
        <div style={{ flex: 1 }}><FormField label="Throughput (msg/s)"><TextInput type="number" value={form.throughput} onChange={(e) => setForm({ ...form, throughput: parseInt(e.target.value) || 0 })} /></FormField></div>
        <div style={{ flex: 1 }}><FormField label="Success rate %"><TextInput type="number" step="0.1" value={form.success_rate} onChange={(e) => setForm({ ...form, success_rate: parseFloat(e.target.value) || 0 })} /></FormField></div>
      </div>
      <FormField label="Region"><TextInput value={form.region} onChange={(e) => setForm({ ...form, region: e.target.value })} /></FormField>
      <FormField label="Note"><TextArea value={form.note || ''} onChange={(e) => setForm({ ...form, note: e.target.value })} /></FormField>
      <div style={{ display: 'flex', gap: '12px' }}>
        <label style={{ display: 'flex', alignItems: 'center', gap: '6px', fontSize: 'var(--text-sm)', cursor: 'pointer' }}><input type="checkbox" checked={form.has_receipt} onChange={(e) => setForm({ ...form, has_receipt: e.target.checked })} /> Has delivery receipt</label>
        <label style={{ display: 'flex', alignItems: 'center', gap: '6px', fontSize: 'var(--text-sm)', cursor: 'pointer' }}><input type="checkbox" checked={form.is_primary} onChange={(e) => setForm({ ...form, is_primary: e.target.checked })} /> Primary channel</label>
        <label style={{ display: 'flex', alignItems: 'center', gap: '6px', fontSize: 'var(--text-sm)', cursor: 'pointer' }}><input type="checkbox" checked={form.enabled} onChange={(e) => setForm({ ...form, enabled: e.target.checked })} /> Enabled</label>
      </div>
    </Modal>
  )
}
