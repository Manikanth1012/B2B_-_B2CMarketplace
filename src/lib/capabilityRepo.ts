/* The signed-in operator's role, for the screens to show what it may change
 * (spec 38 part 5). Reads current_operator_role_id() (spec 25) and the role's
 * row, which every operator may read. The server decides every write; this
 * only lets a screen say so before the button is pressed.
 */
import { supabase } from './supabase'
import type { Capabilities } from './operatorAccess'

export interface MyRole { id: string; name: string; capabilities: Capabilities }

/** The role, or null when it cannot be told (not an operator, no role
    linked, or the read failed): the screens then offer everything and the
    server answers. */
export async function loadMyRole(): Promise<MyRole | null> {
  const id = await supabase.rpc('current_operator_role_id')
  if (id.error || typeof id.data !== 'string' || !id.data) return null
  const r = await supabase.from('operator_roles').select('id, name, capabilities').eq('id', id.data).maybeSingle()
  if (r.error || !r.data) return null
  const row = r.data as { id: string; name: string; capabilities: Capabilities | null }
  return { id: row.id, name: row.name, capabilities: row.capabilities ?? {} }
}
