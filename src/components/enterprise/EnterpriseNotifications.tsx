import { NotificationPreferencesView } from '../NotificationPreferencesView'
import { toast, PageHeader } from '../operator/shared'

/* The enterprise buyer's side of notifications. Scoped to the person signed in
 * rather than to the whole account: an approver and a requester on the same
 * account want different things, and a shared setting would mean one of them
 * either misses an approval or is interrupted by every one raised. */
export function EnterpriseNotifications() {
  return (
    <div style={{ display: 'flex', flexDirection: 'column', gap: '20px' }}>
      <PageHeader title="Notifications"
        description="What the marketplace tells you, where it reaches you, and what it has already sent." />
      <NotificationPreferencesView
        persona="enterprise"
        onToast={(msg, kind) => toast(msg, kind ?? 'success')}
      />
    </div>
  )
}
