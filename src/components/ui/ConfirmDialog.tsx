import { Dialog } from './Dialog'
import { Btn } from './Btn'

/* Ask before something is removed or sent. Name the thing in `message`.
   Shared by the operator and the shopper screens; operator/shared re-exports it. */
export function ConfirmDialog({ open, onClose, onConfirm, title, message, confirmLabel, danger }: {
  open: boolean
  onClose: () => void
  onConfirm: () => void
  title: string
  message: string
  confirmLabel?: string
  danger?: boolean
}) {
  return (
    <Dialog open={open} onClose={onClose} title={title} className="c-modal"
      footer={
        <>
          <Btn variant="secondary" size="sm" onClick={onClose}>Cancel</Btn>
          <Btn variant={danger ? 'danger' : 'primary'} size="sm" onClick={() => { onConfirm(); onClose() }}>{confirmLabel || 'Confirm'}</Btn>
        </>
      }
    >
      <p className="c-modal__message">{message}</p>
    </Dialog>
  )
}
