import { useState, useEffect, useRef } from 'react'
import { ChevronDown } from 'lucide-react'

/* The avatar menu, once, for the three consoles.
 *
 * It existed three times — operator, seller, business — as a `ProfileItem` that
 * drew a bare label and, for six of the nine items across the three, called
 * nothing but `setProfileOpen(false)`. Clicking "Sign-in & security" closed the
 * menu and did precisely that.
 *
 * Two things were wrong and only one of them was visible. The visible one is
 * that the consumer header has an icon against every item and these did not, so
 * the same product looked like two products. The other is that the items were
 * dead, which nobody had reported because a menu that closes when you click it
 * looks like a menu that worked.
 *
 * Written once here so the fourth persona cannot drift from the other three
 * again. The consumer's own header keeps its own copy for now — it is a
 * different shell with a different palette — but the row is the same row.
 */

export interface AccountMenuItem {
  icon: React.ReactNode
  label: string
  onClick: () => void
}

export function AccountMenu({ initials, name, role, org, colour, items, onSignOut, signOutIcon }: {
  initials: string
  name: string
  role: string
  /* The company or marketplace this person is acting for. A name on its own
     does not say which account you are signed into. */
  org?: string
  colour: string
  items: AccountMenuItem[]
  onSignOut: () => void
  signOutIcon: React.ReactNode
}) {
  const [open, setOpen] = useState(false)
  const box = useRef<HTMLDivElement>(null)

  /* Closed by a click anywhere else, and by Escape. The three copies of this
     listened for the click and none of them listened for the key, so a menu
     opened by keyboard could only be closed by mouse. */
  useEffect(() => {
    if (!open) return
    const away = (e: MouseEvent) => {
      if (!box.current?.contains(e.target as Node)) setOpen(false)
    }
    const key = (e: KeyboardEvent) => { if (e.key === 'Escape') setOpen(false) }
    window.addEventListener('mousedown', away)
    window.addEventListener('keydown', key)
    return () => {
      window.removeEventListener('mousedown', away)
      window.removeEventListener('keydown', key)
    }
  }, [open])

  return (
    <div className="acm" ref={box}>
      <button
        type="button"
        onClick={() => setOpen(o => !o)}
        aria-haspopup="menu"
        aria-expanded={open}
        className="acm__trigger"
      >
        {/* The one colour that is data: the persona's own. */}
        <div className="acm__avatar" style={{ background: colour }}>{initials}</div>
        <div className="hide-mobile acm__who">
          <div className="acm__name">{name}</div>
          <div className="acm__role">{role}</div>
        </div>
        <span className="acm__chev"><ChevronDown size={14} aria-hidden="true" /></span>
      </button>

      {open && (
        <div role="menu" className="acm__menu">
          <div className="acm__head">
            <div className="acm__head-name">{name}</div>
            <div className="acm__role">
              {role}{org ? ` · ${org}` : ''}
            </div>
          </div>
          <div className="acm__group">
            {items.map(item => (
              <AcctRow key={item.label} icon={item.icon} label={item.label}
                       onClick={() => { setOpen(false); item.onClick() }} />
            ))}
          </div>
          <div className="acm__group acm__group--last">
            <AcctRow icon={signOutIcon} label="Sign out" onClick={() => { setOpen(false); onSignOut() }} />
          </div>
        </div>
      )}
    </div>
  )
}

/* The same row the consumer header draws, down to the gap and the ink the icon
   wears — recessive, so the label leads and the icon locates. */
function AcctRow({ icon, label, onClick }: { icon: React.ReactNode; label: string; onClick: () => void }) {
  return (
    <button type="button" role="menuitem" onClick={onClick} className="acm__row">
      <span className="acm__row-icon" aria-hidden="true">{icon}</span>
      {label}
    </button>
  )
}
