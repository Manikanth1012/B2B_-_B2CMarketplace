/* Card entry (spec 38, SEC-13): how a card reaches the payment provider
   without passing through this page.

   The live implementation is the provider's hosted fields (an iframe the
   provider serves) or a redirect to its hosted page, chosen with the PSP.
   Either way the card number, expiry and CVV are typed into the provider's
   document, never into ours, which is what keeps the marketplace at PCI DSS
   SAQ A. `confirm()` says only that the shopper submitted, was sent to the
   provider or cancelled; whether the payment succeeded is the provider's
   answer, which reaches the server by a signed webhook. The page waits for
   it (`waitForOutcome`) and never decides it.

   The sandbox has no card form here: `SandboxCardForm` is a labelled stand-in
   that sends nothing it is given, and asks `payment_sandbox_simulate`. */

export type CardEntryPurpose = 'payment' | 'save_card'

export interface CardEntryOptions {
  /* The attempt being paid (`payment`), or null when saving a card. */
  attempt: { id: string; reference: string; amount: number; currency: string } | null
  purpose: CardEntryPurpose
  onReady: () => void
  onError: (message: string) => void
}

export interface CardEntryResult {
  /* Never an outcome: the provider decides, and says so to the server. */
  status: 'submitted' | 'redirected' | 'cancelled'
}

export interface CardEntry {
  /** Puts the provider's hosted fields in `el` (or prepares the redirect). */
  mount(el: HTMLElement, options: CardEntryOptions): void
  /** Submits what the shopper typed into the provider's fields. */
  confirm(): Promise<CardEntryResult>
  /** Takes the provider's fields down again. */
  unmount(): void
}

/** A provider the page may hand over to: `payment_providers`, as read. */
export interface PaymentProvider {
  psp: string
  label: string
  hosted_origin: string | null
  allowed_hosts: string[]
  signature_scheme: string
  verified_at: string | null
}

export const NO_PROVIDER = 'No payment provider is connected yet, so a card cannot be taken here.'

/**
 * The live card entry for a provider.
 *
 * No PSP has been chosen (spec 38, "Recorded by the controller"), so there is
 * no adapter yet: the entry says so through `onError` and confirms nothing.
 * A provider's adapter replaces this when it is chosen, with its origin in
 * `payment_providers.hosted_origin` and the CSP.
 */
export function liveCardEntry(provider: PaymentProvider | null): CardEntry {
  let opts: CardEntryOptions | null = null
  return {
    mount(_el, options) {
      opts = options
      options.onError(provider?.hosted_origin ? `${provider.label} is not wired to this page yet.` : NO_PROVIDER)
    },
    async confirm() {
      opts?.onError(NO_PROVIDER)
      return { status: 'cancelled' }
    },
    unmount() { opts = null },
  }
}
