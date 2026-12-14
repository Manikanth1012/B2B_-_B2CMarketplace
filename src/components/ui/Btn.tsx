import React from 'react'
import { Spinner } from './Spinner'

export function Btn({ variant = 'primary', size = 'md', loading, icon, children, className, disabled, ...props }: {
  /* `accent` is the cyan call to action: one per screen, for its main step. */
  variant?: 'primary' | 'secondary' | 'tertiary' | 'danger' | 'success' | 'accent'
  size?: 'sm' | 'md'
  /* Shows a spinner beside the label, sets aria-busy and disables the button. */
  loading?: boolean
  /* A square icon-only button; give it an aria-label. */
  icon?: boolean
  children: React.ReactNode
} & React.ButtonHTMLAttributes<HTMLButtonElement>) {
  /* A small button is the one that appears four-at-a-time in a table cell,
     where 12px each side is 96px of whitespace across the group — enough on
     its own to push the last column off the edge. 10px (in .c-btn--sm) still
     reads as a button and gives the columns beside it room.

     `white-space: nowrap` and the inline-flex layout (in .c-btn) are why a
     label is one thing to press: in a narrow table cell "Duplicate" was coming
     out as "Duplica / te", which reads as two words and makes the button two
     rows tall. Icon and text are laid out there too, rather than by each caller
     wrapping them in a flex. */
  const classes = ['c-btn', `c-btn--${variant}`, size === 'sm' && 'c-btn--sm', icon && 'c-btn--icon', className].filter(Boolean).join(' ')
  return (
    <button {...props} className={classes} disabled={disabled || loading} aria-busy={loading || undefined}>
      {loading && <Spinner size={size === 'sm' ? 12 : 14} />}
      {children}
    </button>
  )
}
