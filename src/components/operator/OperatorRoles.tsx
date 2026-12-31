import { useState, useEffect } from 'react'
import { Pager, usePaging } from '../Pager'
import { supabase } from '../../lib/supabase'
import type { OperatorRole, OperatorUser } from '../../types'
import { SectionCard, Table, Td, StatusPill, EmptyState, fmtDateTime, Btn, Modal, FormField, TextInput, Select, TextArea, toast, ConfirmDialog, PageHeader, RowActions } from './shared'
import { Tabs } from '../ui/Tabs'
import { useCan } from './CapabilityContext'
import { StatusBadge } from '../ui/StatusBadge'
import {
  byArea, matching, levelOf, summarise, validateRole, emptyCapabilities, fillGaps,
} from '../../lib/operatorAccess'
import type { CapabilityDef, AuditCategoryDef, CapabilityLevel } from '../../lib/operatorAccess'

export function OperatorRoles() {
  /* Spec 38 part 5: the guards on roles and users ask for these. */
  const mayRoles = useCan('roles')
  const mayAccess = useCan('access')
  const [roles, setRoles] = useState<OperatorRole[]>([])
  const [users, setUsers] = useState<OperatorUser[]>([])
  const [loading, setLoading] = useState(true)
  const [tab, setTab] = useState<'roles' | 'users'>('roles')
  const [editRole, setEditRole] = useState<OperatorRole | null>(null)
  const [addRoleModal, setAddRoleModal] = useState(false)
  const [deletingRole, setDeletingRole] = useState<OperatorRole | null>(null)
  const [removingUser, setRemovingUser] = useState<OperatorUser | null>(null)
  const [addUserModal, setAddUserModal] = useState(false)
  const [editUser, setEditUser] = useState<OperatorUser | null>(null)
  /* Linking a person's row to their login, by the login's email: the row's
     own email unless the login uses another. */
  const [linking, setLinking] = useState<{ user: OperatorUser; email: string } | null>(null)
  const [linkProblem, setLinkProblem] = useState<string | null>(null)
  /* What the console actually has. The form used to ask an operator to type
     these from memory into a comma-separated box, with nothing offering the
     values and nothing checking them. */
  const [caps, setCaps] = useState<CapabilityDef[]>([])
  const [cats, setCats] = useState<AuditCategoryDef[]>([])

  useEffect(() => {
    Promise.all([
      supabase.from('operator_roles').select('*').order('sort_order'),
      supabase.from('operator_users').select('*').order('sort_order'),
      supabase.from('operator_capabilities').select('*').order('sort_order'),
      supabase.from('operator_audit_categories').select('*').order('sort_order'),
    ]).then(([r, u, c, a]) => {
      if (r.data) setRoles(r.data as OperatorRole[])
      if (u.data) setUsers(u.data as OperatorUser[])
      if (c.data) setCaps(c.data as CapabilityDef[])
      if (a.data) setCats(a.data as AuditCategoryDef[])
      setLoading(false)
    })
  }, [])

  /* Above the loading guard: `usePaging` is a hook, and a hook after an
     early return runs on some renders and not others. */
  const rolesPage = usePaging(roles)
  const usersPage = usePaging(users)

  if (loading) return <div className="gov-loading"><div className="spinner" /></div>

  const refreshRoles = async () => {
    const { data } = await supabase.from('operator_roles').select('*').order('sort_order')
    if (data) setRoles(data as OperatorRole[])
  }
  const refreshUsers = async () => {
    const { data } = await supabase.from('operator_users').select('*').order('sort_order')
    if (data) setUsers(data as OperatorUser[])
  }

  const handleDeleteRole = async (id: string) => {
    const role = roles.find(r => r.id === id)
    if (role?.is_builtin) { toast('Built-in roles cannot be deleted', 'error'); return }
    if ((role?.assigned_count ?? 0) > 0) { toast('Cannot delete a role with users assigned — reassign them first', 'error'); return }
    /* The database refuses a change the signed-in operator's role may not make
       (spec 25: roles need Roles, people need Access, pii.* needs pii.view_pii,
       and nobody moves their own row); say so rather than claim it happened. */
    const { error } = await supabase.from('operator_roles').delete().eq('id', id)
    if (error) { toast(error.message, 'error'); return }
    toast('Role deleted')
    await refreshRoles()
  }

  const handleLinkUser = async () => {
    if (!linking) return
    const email = linking.email.trim()
    if (!email.includes('@')) { setLinkProblem('Enter the email the login signs in with.'); return }
    setLinkProblem(null)
    const { error } = await supabase.rpc('link_operator_login', { p_operator_user: linking.user.id, p_email: email })
    if (error) { setLinkProblem(error.message); return }
    toast(`${linking.user.name} is linked to the login for ${email}`)
    setLinking(null)
    await refreshUsers()
  }

  const handleDeleteUser = async (id: string) => {
    const { error } = await supabase.from('operator_users').delete().eq('id', id)
    if (error) { toast(error.message, 'error'); return }
    toast('User removed')
    await refreshUsers()
  }

  const handleSaveRole = async (r: OperatorRole) => {
    if (r.id) {
      const { error } = await supabase.from('operator_roles').update(r).eq('id', r.id)
      if (error) { toast(error.message, 'error'); return }
      toast('Role updated')
    } else {
      const id = `role-${Date.now()}`
      const sortOrder = roles.length > 0 ? Math.max(...roles.map(x => x.sort_order)) + 1 : 0
      const { error } = await supabase.from('operator_roles').insert({ ...r, id, sort_order: sortOrder, is_builtin: false, assigned_count: 0 })
      if (error) { toast(error.message, 'error'); return }
      toast('Role created')
    }
    await refreshRoles()
    setEditRole(null)
    setAddRoleModal(false)
  }

  const handleSaveUser = async (u: OperatorUser) => {
    if (u.id) {
      const { error } = await supabase.from('operator_users').update(u).eq('id', u.id)
      if (error) { toast(error.message, 'error'); return }
      toast('User updated')
    } else {
      const id = `ou-${Date.now()}`
      const sortOrder = users.length > 0 ? Math.max(...users.map(x => x.sort_order)) + 1 : 0
      const { error } = await supabase.from('operator_users').insert({ ...u, id, sort_order: sortOrder, status: 'active', joined_at: new Date().toISOString(), last_active: null })
      if (error) { toast(error.message, 'error'); return }
      toast('User invited')
    }
    await refreshUsers()
    setEditUser(null)
    setAddUserModal(false)
  }

  return (
    <div className="gov-page">
      <PageHeader title="Roles & Users"
        description={`${roles.length} roles · ${users.length} users · Capability matrix`}
        actions={<Btn disabled={tab === 'roles' ? !mayRoles : !mayAccess}
          title={(tab === 'roles' ? mayRoles : mayAccess) ? undefined : tab === 'roles' ? 'Creating a role needs Roles in full.' : 'Inviting an operator needs Access in full.'}
          onClick={() => tab === 'roles' ? setAddRoleModal(true) : setAddUserModal(true)}>{tab === 'roles' ? 'New role' : 'Invite user'}</Btn>} />

      <Tabs ariaLabel="Roles and users" panelIdPrefix="roles-panel-" value={tab}
        onChange={id => setTab(id as typeof tab)}
        tabs={[{ id: 'roles', label: 'Roles' }, { id: 'users', label: 'Users' }]} />

      {tab === 'roles' && (
        <div role="tabpanel" id="roles-panel-roles" aria-labelledby="roles-panel-roles-tab">
        <SectionCard title="Role Matrix"
          subtitle="Built-ins can be edited but not deleted. Changing a role needs Roles; nobody changes the role they hold, so the role holding Roles is changed only by another holder of Roles, or by a migration.">
          {roles.length === 0 ? <EmptyState message="No roles defined" /> : (
            <><Table headers={['Role', 'Description', 'Assigned', 'Audit Scope', 'Capabilities', 'Actions']}>
              {rolesPage.rows.map(r => {
                /* The same summary the editor shows. This counted `full` and
                   `scoped` only, so the Read-Only Analyst's three read-only
                   grants read as "0 full · 0 scoped" — a role that looked empty
                   on the one screen that lists them all. */
                const held = summarise(r.capabilities, caps)
                return (
                  <tr key={r.id}>
                    <Td kind="text">{r.name}{r.is_builtin && <span className="c-sub"> built-in</span>}</Td>
                    <Td kind="text" clamp={2} title={r.description}>{r.description}</Td>
                    <Td kind="num">{r.assigned_count}</Td>
                    <Td kind="text" nowrap>{r.audit_categories.length} {r.audit_categories.length === 1 ? 'category' : 'categories'}</Td>
                    <Td kind="text" clamp={2} title={held.text}>{held.text}</Td>
                    <Td>
                      <RowActions label={r.name} actions={[
                        { id: 'edit', label: 'Edit', variant: 'secondary', srOnly: r.name, onClick: () => setEditRole(r) },
                        { id: 'delete', label: 'Delete', variant: 'danger', srOnly: r.name, onClick: () => setDeletingRole(r) },
                      ]} />
                    </Td>
                  </tr>
                )
              })}
            </Table>
            <div className="gov-pager"><Pager page={rolesPage} noun="roles" /></div></>
          )}
        </SectionCard>
        </div>
      )}

      {tab === 'users' && (
        <div role="tabpanel" id="roles-panel-users" aria-labelledby="roles-panel-users-tab">
        <SectionCard title="User Directory" subtitle="All operator staff">
          {users.length === 0 ? <EmptyState message="No users" /> : (
            <><Table headers={['Name', 'Email', 'Role', 'MFA', 'Status', 'Last Active', 'Actions']}>
              {usersPage.rows.map(u => (
                <tr key={u.id}>
                  <Td kind="text" clamp={2} title={u.name}>{u.name}</Td>
                  <Td kind="text" clamp={2} title={u.email}>
                    {u.email}
                    {u.user_id === null && <div><StatusBadge tone="warning">No login linked</StatusBadge></div>}
                  </Td>
                  <Td kind="text" nowrap>{u.role_name}</Td>
                  <Td kind="status">{u.mfa_enabled ? <StatusBadge tone="success">Enabled</StatusBadge> : <StatusBadge tone="neutral">Off</StatusBadge>}</Td>
                  <Td kind="status"><StatusPill status={u.status} /></Td>
                  <Td kind="date">{fmtDateTime(u.last_active)}</Td>
                  <Td>
                    <RowActions label={u.name} actions={[
                      { id: 'edit', label: 'Edit', variant: 'secondary', srOnly: u.name, onClick: () => setEditUser(u) },
                      /* Access follows the login this row is linked to, never
                         the email (spec 25): a row with no link holds no role. */
                      u.user_id === null && { id: 'link', label: 'Link login', srOnly: u.name, onClick: () => { setLinkProblem(null); setLinking({ user: u, email: u.email }) } },
                      { id: 'remove', label: 'Remove', variant: 'danger', srOnly: u.name, onClick: () => setRemovingUser(u) },
                    ]} />
                  </Td>
                </tr>
              ))}
            </Table>
            <div className="gov-pager"><Pager page={usersPage} noun="users" /></div></>
          )}
        </SectionCard>
        </div>
      )}

      <ConfirmDialog open={deletingRole !== null} onClose={() => setDeletingRole(null)}
        onConfirm={() => { if (deletingRole) void handleDeleteRole(deletingRole.id) }}
        title="Delete role?"
        message={`${deletingRole?.name ?? 'This role'} will be removed. This can't be undone.`}
        confirmLabel="Delete role" danger />
      <ConfirmDialog open={removingUser !== null} onClose={() => setRemovingUser(null)}
        onConfirm={() => { if (removingUser) void handleDeleteUser(removingUser.id) }}
        title="Remove user?"
        message={`${removingUser?.name ?? 'This user'} will be removed from the operator team. This can't be undone.`}
        confirmLabel="Remove user" danger />
      {(editRole || addRoleModal) && <RoleModal role={editRole} caps={caps} cats={cats} onClose={() => { setEditRole(null); setAddRoleModal(false) }} onSave={handleSaveRole} />}
      <Modal open={linking !== null} onClose={() => setLinking(null)} title={`Link ${linking?.user.name ?? ''} to a login`}
        footer={<>
          <Btn variant="secondary" size="sm" onClick={() => setLinking(null)}>Cancel</Btn>
          <Btn size="sm" onClick={() => { void handleLinkUser() }}>Link login</Btn>
        </>}>
        <FormField label="Login email" required
          hint="The email the person signs in with. It must be one confirmed operator login; access then follows that login, not this email.">
          <TextInput aria-label="Login email" type="email" value={linking?.email ?? ''}
            onChange={e => setLinking(l => (l ? { ...l, email: e.target.value } : l))} />
        </FormField>
        {linkProblem && <p role="alert" className="c-masked__problem">{linkProblem}</p>}
      </Modal>
      {(editUser || addUserModal) && <UserModal user={editUser} roles={roles} onClose={() => { setEditUser(null); setAddUserModal(false) }} onSave={handleSaveUser} />}
    </div>
  )
}

/* The three settings, as a segmented control rather than a dropdown. Twenty-
   eight dropdowns is twenty-eight clicks before you can even read the state;
   three buttons show the current one and set any other in a single click. */
const LEVEL_LABEL: Record<CapabilityLevel, string> = {
  none: 'None', read: 'Read', scoped: 'Scoped', full: 'Full',
}
function LevelPicker({ value, scopable, onChange }: {
  value: CapabilityLevel; scopable: boolean; onChange: (l: CapabilityLevel) => void
}) {
  /* A capability that cannot be scoped drops that one button rather than
     showing it greyed — a disabled control invites the question of what it
     would have meant. `read` is always offered: nothing here can only be looked
     at in full or not at all. */
  const options: CapabilityLevel[] = scopable
    ? ['none', 'read', 'scoped', 'full']
    : ['none', 'read', 'full']
  return (
    <div role="group" className="gov-level">
      {options.map(l => (
        <button key={l} type="button" onClick={() => onChange(l)} aria-pressed={value === l}
          className={`gov-level__opt gov-level__opt--${l}`}>{LEVEL_LABEL[l]}</button>
      ))}
    </div>
  )
}

function RoleModal({ role, caps, cats, onClose, onSave }: {
  role: OperatorRole | null
  caps: CapabilityDef[]
  cats: AuditCategoryDef[]
  onClose: () => void
  onSave: (r: OperatorRole) => void
}) {
  const [form, setForm] = useState<OperatorRole>(role || {
    id: '', name: '', description: '', is_builtin: false, assigned_count: 0, audit_categories: [], capabilities: {}, sort_order: 0,
  })
  const [filter, setFilter] = useState('')
  useEffect(() => { if (role) setForm(role) }, [role])

  /* Every capability the console has, at whatever level this role holds it.
     The form used to list only the keys already on the role, so a capability
     added since it was made was invisible — and the only way to grant it was to
     type its name correctly from memory. */
  useEffect(() => {
    if (!caps.length) return
    setForm(f => ({ ...f, capabilities: role ? fillGaps(f.capabilities, caps) : emptyCapabilities(caps) }))
  }, [caps, role])

  const setLevel = (id: string, level: CapabilityLevel) =>
    setForm(f => ({ ...f, capabilities: { ...f.capabilities, [id]: level } }))

  const toggleCategory = (id: string) => setForm(f => ({
    ...f,
    audit_categories: f.audit_categories.includes(id)
      ? f.audit_categories.filter(c => c !== id)
      : [...f.audit_categories, id],
  }))

  const setArea = (area: string, level: CapabilityLevel) => setForm(f => ({
    ...f,
    capabilities: {
      ...f.capabilities,
      ...Object.fromEntries(caps.filter(c => c.area === area)
        .map(c => [c.id, level === 'scoped' && !c.scopable ? 'full' : level])),
    },
  }))

  const handleSave = () => {
    const check = validateRole(form, { categories: cats, capabilities: caps })
    if (!check.ok) { toast(check.reason, 'error'); return }
    onSave(form)
  }

  const shown = matching(caps, filter)
  const total = summarise(form.capabilities, caps)

  return (
    <Modal open onClose={onClose} title={role ? 'Edit Role' : 'New Role'}
      footer={<>
        <span className="gov-modal-sum">
          {total.text}{form.audit_categories.length > 0
            ? ` · ${form.audit_categories.length} audit ${form.audit_categories.length === 1 ? 'category' : 'categories'}`
            : ''}
        </span>
        <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
        <Btn size="sm" onClick={handleSave}>Save</Btn>
      </>}>
      <FormField label="Role name" required><TextInput value={form.name} onChange={(e) => setForm({ ...form, name: e.target.value })} /></FormField>
      <FormField label="Description"><TextArea value={form.description} onChange={(e) => setForm({ ...form, description: e.target.value })} /></FormField>

      {/* Was a comma-separated box. Nobody remembers thirteen category names,
          and a typo saved cleanly as a role scoped to nothing. */}
      <FormField label="Audit categories"
        hint="Which parts of the audit trail this role may read. Leave empty for none.">
        <div className="gov-chips">
          {cats.map(c => {
            const on = form.audit_categories.includes(c.id)
            return (
              <button key={c.id} type="button" onClick={() => toggleCategory(c.id)} title={c.covers}
                aria-pressed={on} className="gov-chipbtn">{c.label}</button>
            )
          })}
        </div>
      </FormField>

      <div className="gov-caps">
        <div className="gov-caps__head">
          <h4 className="gov-caps__title">Capabilities</h4>
          <span className="c-sub">{total.text}</span>
        </div>
        <p className="c-sub gov-caps__intro">
          Everything this console can do. Read is look but do not change; Scoped is act, but only within the seller,
          market or queue the holder is assigned. A few cannot be scoped.
        </p>

        <TextInput value={filter} onChange={(e) => setFilter(e.target.value)}
          placeholder="Filter — name, area, or what it covers (try “webhooks”)" aria-label="Filter capabilities" className="gov-caps__filter" />

        {shown.length === 0
          ? <EmptyState message={`Nothing matches “${filter}”. The console has ${caps.length} capabilities.`} />
          : byArea(shown).map(group => (
            <div key={group.area} className="gov-caps__area">
              <div className="gov-caps__area-head">
                <h5 className="gov-caps__area-title">{group.area}</h5>
                {/* Granting a whole area at once. Eight areas beats twenty-eight
                    rows when the intent is "everything in support". */}
                <div className="gov-caps__area-actions">
                  <button type="button" onClick={() => setArea(group.area, 'full')} className="gov-linkbtn gov-linkbtn--accent">All</button>
                  <button type="button" onClick={() => setArea(group.area, 'none')} className="gov-linkbtn">None</button>
                </div>
              </div>
              <div className="gov-caps__list">
                {group.caps.map(c => {
                  const level = levelOf(form.capabilities, c.id)
                  return (
                    <div key={c.id} className={`gov-cap${level === 'none' ? '' : ' gov-cap--on'}`}>
                      <div className="gov-cap__text">
                        <div className="gov-cap__label">{c.label}</div>
                        {/* The sentence that stops anybody having to go and look
                            it up. `mor` is the reason this line exists. */}
                        <div className="c-sub">{c.covers}</div>
                      </div>
                      <LevelPicker value={level} scopable={c.scopable}
                        onChange={(l) => setLevel(c.id, l)} />
                    </div>
                  )
                })}
              </div>
            </div>
          ))}
      </div>
    </Modal>
  )
}

function UserModal({ user, roles, onClose, onSave }: { user: OperatorUser | null; roles: OperatorRole[]; onClose: () => void; onSave: (u: OperatorUser) => void }) {
  const [form, setForm] = useState<OperatorUser>(user || {
    id: '', name: '', email: '', role_id: '', role_name: '', status: 'active', last_active: null, mfa_enabled: false, joined_at: new Date().toISOString(), sort_order: 0,
  })
  useEffect(() => { if (user) setForm(user) }, [user])

  const handleSave = () => {
    if (!form.name.trim()) { toast('Name is required', 'error'); return }
    if (!form.email.trim()) { toast('Email is required', 'error'); return }
    if (!form.role_id) { toast('Role is required', 'error'); return }
    const role = roles.find(r => r.id === form.role_id)
    if (role) setForm(f => ({ ...f, role_name: role.name }))
    onSave({ ...form, role_name: role?.name || form.role_name })
  }

  return (
    <Modal open onClose={onClose} title={user ? 'Edit User' : 'Invite User'}
      footer={<><Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn><Btn size="sm" onClick={handleSave}>{user ? 'Save' : 'Send invite'}</Btn></>}>
      <FormField label="Full name" required><TextInput value={form.name} onChange={(e) => setForm({ ...form, name: e.target.value })} /></FormField>
      <FormField label="Email" required><TextInput type="email" value={form.email} onChange={(e) => setForm({ ...form, email: e.target.value })} /></FormField>
      <FormField label="Role" required>
        <Select value={form.role_id} onChange={(e) => { const r = roles.find(x => x.id === e.target.value); setForm({ ...form, role_id: e.target.value, role_name: r?.name || '' }) }}>
          <option value="">Select a role...</option>
          {roles.map(r => <option key={r.id} value={r.id}>{r.name}</option>)}
        </Select>
      </FormField>
      <FormField label="MFA enabled">
        <label className="gov-check gov-check--md"><input type="checkbox" checked={form.mfa_enabled} onChange={(e) => setForm({ ...form, mfa_enabled: e.target.checked })} /> Require MFA for this user</label>
      </FormField>
    </Modal>
  )
}
