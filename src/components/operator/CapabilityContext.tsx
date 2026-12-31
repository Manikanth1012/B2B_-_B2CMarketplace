/* What the signed-in operator's role may change, for every operator screen
 * (spec 38 part 5). The provider reads the role once; `useCan` answers with
 * the same ranks as has_capability. Until the role is known, or when it
 * cannot be read, everything is offered and the server answers: the database
 * is what refuses, this only says so before the button is pressed.
 */
import { createContext, useContext, useEffect, useState } from 'react'
import { can, needLine, SCREEN_NEEDS } from '../../lib/capability'
import type { Level } from '../../lib/capability'
import { loadMyRole } from '../../lib/capabilityRepo'
import type { MyRole } from '../../lib/capabilityRepo'
import type { OperatorView } from '../../types/view'
import { Callout } from '../OnboardingJourney'

const RoleContext = createContext<MyRole | null>(null)

export function CapabilityProvider({ children }: { children: React.ReactNode }) {
  const [role, setRole] = useState<MyRole | null>(null)
  useEffect(() => {
    let live = true
    void loadMyRole().then(r => { if (live) setRole(r) }).catch(() => { /* the server still decides */ })
    return () => { live = false }
  }, [])
  return <RoleContext.Provider value={role}>{children}</RoleContext.Provider>
}

/** The signed-in operator's role, or null while it is not known. */
export function useMyRole(): MyRole | null {
  return useContext(RoleContext)
}

/** Whether the role may act at this capability and level. True while the
    role is not known (the server decides). */
export function useCan(capability: string, level: Level = 'full'): boolean {
  const role = useMyRole()
  return role ? can(role.capabilities, capability, level) : true
}

/** The reason an action is disabled, for its title and the notice. */
export function refusalLine(roleName: string, capability: string, label: string, level: Level = 'full'): string {
  return `Your role (${roleName}) cannot change this. ${needLine({ capability, label, level })}`
}

/** Above a screen whose changes the role cannot make: says so once, in
    words, so disabled buttons are not a puzzle. Nothing for a screen that
    needs nothing, or a role that holds what it needs. */
export function ReadOnlyNotice({ view }: { view: OperatorView }) {
  const role = useMyRole()
  const need = SCREEN_NEEDS[view]
  if (!role || !need || can(role.capabilities, need.capability, need.level)) return null
  return (
    <div className="op-readonly" data-testid="op-readonly">
      <Callout tone="info" title="You can read this page">
        <p>{refusalLine(role.name, need.capability, need.label, need.level)} Ask an operator who holds Roles to change your role if you need to.</p>
      </Callout>
    </div>
  )
}
