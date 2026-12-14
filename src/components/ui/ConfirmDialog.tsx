import { Dialog } from './Dialog'
import { Btn } from './Btn'

/* Ask before something is removed or sent. Name the thing in `message`.
   Shared by the operator and the shopper screens; operator/shared re-exports it. */
export function ConfirmDialog({ open, onClose, onConfirm, title, message, confirmLabel, cancelLabel, danger }: {
  open: boolean
  onClose: () => void
  onConfirm: () => void
  title: string
  message: string
  confirmLabel?: string
  /* Words for the button that backs out, where "Cancel" would be read as cancelling the thing itself. */
  cancelLabel?: string
  danger?: boolean
}) {
  return (
    <Dialog open={open} onClose={onClose} title={title} className="c-modal"
      footer={
        <>
          <Btn variant="secondary" size="sm" onClick={onClose}>{cancelLabel || 'Cancel'}</Btn>
          <Btn variant={danger ? 'danger' : 'primary'} size="sm" onClick={() => { onConfirm(); onClose() }}>{confirmLabel || 'Confirm'}</Btn>
        </>
      }
    >
      <p className="c-modal__message">{message}</p>
    </Dialog>
  )
}
