import type { ReactNode } from 'react'
import { ArrowRight } from 'lucide-react'
import type { Persona } from '../types/view'

/* The tour's four cards, one per persona (demo only, spec 38 part 9).
 *
 * Reached only through `loadDemo()`, so a build without `VITE_DEMO_LOGINS`
 * has no cards at all and the header's sign-in opens the real form. */
export interface PersonaCardMeta {
  label: string
  sub: string
  icon: ReactNode
  accentBg: string
  accentFg: string
}

export const PERSONA_CARD_ORDER: Persona[] = ['consumer', 'operator', 'partner', 'enterprise']

export function PersonaCards({ meta, onPick }: {
  meta: Record<Persona, PersonaCardMeta>
  onPick: (p: Persona) => void
}) {
  return (
    <>
      <div className="lg__welcome">
        <h1 className="lg__welcome-title">
          Welcome back
        </h1>
        <p className="lg__welcome-sub">
          Choose how you'd like to sign in
        </p>
      </div>

      <div className="lg__cards">
        {PERSONA_CARD_ORDER.map((p) => {
          const m = meta[p]
          return (
            <button
              key={p}
              onClick={() => onPick(p)}
              className="lg__card"
            >
              {/* The persona's own accent is data, so it stays a value. */}
              <div className="lg__card-icon" style={{ background: m.accentBg, color: m.accentFg }}>
                {m.icon}
              </div>
              <div className="lg__card-text">
                <div className="lg__card-label">{m.label}</div>
                <div className="lg__card-sub">
                  {m.sub}
                </div>
              </div>
              <span className="lg__card-go"><ArrowRight size={20} aria-hidden="true" /></span>
            </button>
          )
        })}
      </div>
    </>
  )
}
