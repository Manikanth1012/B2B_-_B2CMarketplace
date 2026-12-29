/* The adapters by id, as operator_channels.adapter names them. The sandbox
   is answered inside the database (notify_sandbox_run) and never over HTTP. */
import type { NotifyAdapter } from './adapter.ts'
import { routeMobileAdapter } from './route_mobile.ts'
import { twilioAdapter } from './twilio.ts'
import { sesAdapter } from './ses.ts'
import { sendgridAdapter } from './sendgrid.ts'
import { fcmAdapter } from './fcm.ts'
import { metaWhatsappAdapter } from './meta_whatsapp.ts'

export const ADAPTERS: Record<string, NotifyAdapter> = {
  route_mobile: routeMobileAdapter,
  twilio: twilioAdapter,
  ses: sesAdapter,
  sendgrid: sendgridAdapter,
  fcm: fcmAdapter,
  meta_whatsapp: metaWhatsappAdapter,
}

export function adapterFor(id: string | null | undefined): NotifyAdapter | null {
  return id ? ADAPTERS[id] ?? null : null
}

export * from './adapter.ts'
