import { useState, useEffect, useCallback, useId, Children, cloneElement, isValidElement } from 'react'
import { User, Bell, History, Users, RotateCcw, Check, Plus, CircleAlert as AlertCircle, Info, Shield, Wallet, Star, Phone, Mail, MapPin, CreditCard, Clock, ChevronRight, Lock, Trash2, FileText, LifeBuoy, MessageSquare, Send, Download, Globe, Eye, FolderOpen, KeyRound, ShieldCheck, Cake } from 'lucide-react'
import { supabase } from '../lib/supabase'
import { piiSource } from '../lib/piiRepo'
import { changePassword, currentEmail, SignInError } from '../lib/authRepo'
import { myLink } from '../lib/ssoRepo'
import { securityOptions } from '../lib/sso'
import { WalletCard } from './WalletCard'
import { checkNewPassword, strengthOf, isDemoAccount, MIN_LENGTH } from '../lib/password'
import { paymentSummary } from '../lib/payments'
import { LANGUAGES, TIME_ZONES, effectivePreferences, isAuditable } from '../lib/preferences'
import { PrivacyCard } from './PrivacyCard'
import { NotificationPreferencesView } from './NotificationPreferencesView'
import { AddressBookCard } from './AddressBookCard'
import { MyNumberCard } from './MyNumberCard'
import { validateDob, dobLine, sourceLine, ADULT } from '../lib/dob'
import type { DobSource } from '../lib/dob'
import { StockWatchCard } from './StockWatchCard'
import { CustomerDocuments } from './consumer/CustomerDocuments'
import type { Viewer } from '../lib/evidence'
import { MyReviewsCard } from './MyReviewsCard'
import type {
  ConsumerProfile, ConsumerAuditEntry,
  ConsumerHouseholdMember, ConsumerPaymentMethod,
  ConsumerBill, ConsumerTicket, TicketMessage,
} from '../types'
import { BillDocument } from './BillDocument'
import { loadClearanceFor } from '../lib/einvoiceRepo'
import { Pager, usePaging } from './Pager'
import { useMarket } from '../lib/MarketContext'
import { byCurrency, formatGroups, money } from '../lib/money'
import { templateForBill, sectionIds, factsFor, asText, fileNameFor } from '../lib/consumerBillDoc'
import { loadBillBook } from '../lib/consumerBillDocRepo'
import { billPdf, pdfNameFor, saveBlob } from '../lib/billPdf'
import type { BillBook } from '../lib/consumerBillDoc'
import { loadMyRefunds, requestRefund } from '../lib/refundRepo'
import { attachRefundEvidence, attachFile } from '../lib/attachmentRepo'
import { confirmResolved, reopenTicket } from '../lib/supportRepo'
import { AttachmentPicker } from './AttachmentPicker'
import type { RefundBook } from '../lib/refundRepo'
import { STATES, REASONS, REASON_LIST, sla, ownership, autoApproves, thresholdFor } from '../lib/refunds'
import type { RefundPolicy, RefundReason, RefundThreshold } from '../lib/refunds'
import { AccountPage } from './account/AccountPage'
import { AccountTabs } from './account/AccountTabs'
import { BentoCard, Dialog, StatusBadge } from './ui'
import { statusTone } from '../lib/consoleTone'
import { loadRequesterSla } from '../lib/ticketSlaRepo'
import type { RequesterSla } from '../lib/ticketSlaRepo'
import { TicketDueLines } from './TicketDueLines'

type Tab = 'profile' | 'security' | 'notifications' | 'activity' | 'household' | 'wallet' | 'refunds' | 'bills' | 'support'

function isTab(v: string): v is Tab {
  return ['profile', 'security', 'notifications', 'activity', 'household', 'wallet', 'refunds', 'bills', 'support'].includes(v)
}


/* Every figure on this screen now carries a currency: the profile has one, each
   refund has one, and an order has the one it was placed in. So there is no
   module-level formatter any more — a function that cannot see a currency can
   only guess at one, and the guess was a dollar sign over rupee data.
   Components call `fmtIn` from the market context with the currency the row
   itself names. */

function fmtPts(n: number): string {
  return Math.round(n).toLocaleString('en-US') + ' pts'
}

/* The grey was #6B7280, 4.48:1 on the --bg-alt chip it sits on — just under
   AA for small text. --text-secondary is the same grey family at 7:1. */
const SEV_COLORS: Record<string, string> = {
  info: 'var(--text-secondary)',
  warning: 'var(--warning)',
  high: 'var(--danger)',
  low: 'var(--text-secondary)',
  normal: 'var(--text-secondary)',
}

const REFUND_STATES: Record<string, { label: string; color: string; bg: string }> = {
  pending: { label: 'Pending', color: 'var(--warning)', bg: '#FEF3C7' },
  refunded: { label: 'Refunded', color: 'var(--success)', bg: '#DCFCE7' },
  partial: { label: 'Partial', color: 'var(--warning)', bg: '#FEF3C7' },
  declined: { label: 'Declined', color: 'var(--danger)', bg: '#FEE2E2' },
}

export function AccountView({ initialTab, onWatchesChanged }: {
  initialTab?: string
  /* Cancelling a restock alert here changes what a product tile says elsewhere. */
  onWatchesChanged?: () => void
}) {
  const [tab, setTab] = useState<Tab>(initialTab && isTab(initialTab) ? initialTab : 'profile')

  /* initialTab is read once at mount, so choosing a different item from the account
     menu while already on this screen would change nothing — the same "the link does
     not work" symptom, one layer down. */
  useEffect(() => {
    if (initialTab && isTab(initialTab)) setTab(initialTab)
  }, [initialTab])
  const [profile, setProfile] = useState<ConsumerProfile | null>(null)
  const [auditLog, setAuditLog] = useState<ConsumerAuditEntry[]>([])
  const [household, setHousehold] = useState<ConsumerHouseholdMember[]>([])
  const [refundBook, setRefundBook] = useState<RefundBook>({ refunds: [], policy: null, windows: [], thresholds: [] })
  const [bills, setBills] = useState<ConsumerBill[]>([])
  const [tickets, setTickets] = useState<ConsumerTicket[]>([])
  const [loading, setLoading] = useState(true)
  const [toast, setToast] = useState('')

  const loadData = useCallback(async () => {
    const [profileSrc, householdSrc, ticketsSrc] = await Promise.all([
      piiSource('consumer_profile'), piiSource('consumer_household'), piiSource('support_tickets'),
    ])
    const [pRes, aRes, hRes, bRes, tRes, refunds] = await Promise.all([
      /* RLS scopes this to the signed-in shopper. Filtering on the demo row's
         id meant a registered customer opened an empty account screen. */
      supabase.from(profileSrc).select('*').maybeSingle(),
      supabase.from('consumer_audit_log').select('*').order('when_date', { ascending: false }),
      supabase.from(householdSrc).select('*').order('joined'),
      supabase.from('consumer_bills').select('*').order('id', { ascending: false }),
      supabase.from(ticketsSrc).select('*').order('opened_at', { ascending: false }),
      loadMyRefunds(),
    ])
    if (pRes.data) setProfile(pRes.data as ConsumerProfile)
    if (aRes.data) setAuditLog(aRes.data as ConsumerAuditEntry[])
    if (hRes.data) setHousehold(hRes.data as ConsumerHouseholdMember[])
    setRefundBook(refunds)
    if (bRes.data) setBills(bRes.data as ConsumerBill[])
    if (tRes.data) setTickets(tRes.data as ConsumerTicket[])
    setLoading(false)
  }, [])

  useEffect(() => { loadData() }, [loadData])

  const showToast = (msg: string) => {
    setToast(msg)
    setTimeout(() => setToast(''), 3000)
  }

  if (loading || !profile) {
    return (
      <AccountPage title="My account">
        <div className="av-loading" role="status">Loading account…</div>
      </AccountPage>
    )
  }

  const tabs: { id: Tab; label: string; icon: typeof User }[] = [
    { id: 'profile', label: 'My details', icon: User },
    { id: 'security', label: 'Sign-in & security', icon: Shield },
    { id: 'notifications', label: 'Notifications', icon: Bell },
    { id: 'activity', label: 'Account activity', icon: History },
    { id: 'household', label: 'Household', icon: Users },
    { id: 'wallet', label: 'Wallet', icon: Wallet },
    { id: 'refunds', label: 'Refunds', icon: RotateCcw },
    { id: 'bills', label: 'Bills', icon: FileText },
    { id: 'support', label: 'Help & Support', icon: LifeBuoy },
  ]

  return (
    <AccountPage title="My account" subtitle={`${profile.name} · ${profile.customer_id} · ${profile.since}`}>
      {/* Tab bar.
          It used to wrap rather than scroll: ten tabs no longer fit a 1280px
          column, and a strip that scrolls sideways puts the last tab — Help &
          Support, and before it Documents — somewhere nobody will look for it.
          The tabs now run down the left at 1024px and wider, where all nine are
          in view at once. Below that they are chips that scroll sideways, which
          on a phone is the only shape nine of them fit. */}
      <AccountTabs
        idPrefix="account"
        tabs={tabs.map((t) => {
          const Icon = t.icon
          return { id: t.id, label: t.label, icon: <Icon size={18} /> }
        })}
        active={tab}
        onChange={(id) => { if (isTab(id)) setTab(id) }}
      >
        {/* Tab content */}
        {tab === 'profile' && <ProfileTab profile={profile} showToast={showToast} onWatchesChanged={onWatchesChanged} />}
        {tab === 'security' && (
          <div className="av-stack">
            <SecurityTab profile={profile} showToast={showToast} />
            <PrivacyCard profile={profile} showToast={showToast} />
          </div>
        )}
        {tab === 'notifications' && (
          <NotificationPreferencesView persona="consumer" onToast={(m) => showToast(m)} />
        )}
        {tab === 'activity' && <ActivityTab log={auditLog} />}
        {tab === 'household' && <HouseholdTab members={household} currency={profile.currency} showToast={showToast} />}
        {tab === 'wallet' && <WalletTab />}
        {tab === 'refunds' && <RefundsTab book={refundBook} onChanged={loadData} showToast={showToast} />}
        {tab === 'bills' && <BillsTab bills={bills} showToast={showToast} />}
        {tab === 'support' && <SupportTab tickets={tickets} showToast={showToast} />}
      </AccountTabs>

      {/* Toast. Inside a live region, so a screen reader hears it too. */}
      <div className="av-toast-region" role="status" aria-live="polite">
        {toast && <div className="av-toast">{toast}</div>}
      </div>
    </AccountPage>
  )
}

/* ============================== PROFILE TAB ============================== */
function ProfileTab({ profile, showToast, onWatchesChanged }: {
  profile: ConsumerProfile
  showToast: (m: string) => void
  onWatchesChanged?: () => void
}) {
  const { fmtIn } = useMarket()
  const [name, setName] = useState(profile.name)
  const [email, setEmail] = useState(profile.email)
  const [phone, setPhone] = useState(profile.msisdn)
  const [city, setCity] = useState(profile.city)
  /* Date of birth. Not decoration — a mobile number cannot be issued to
     somebody under 18 in their own name, and the allocation refuses on it. */
  const [dob, setDob] = useState(profile.dob ?? '')
  const [saving, setSaving] = useState(false)
  const [modal, setModal] = useState<null | 'password' | 'mfa' | 'payments' | 'sessions'>(null)
  /* Counted from the table rather than written into the markup. This row said
     "3 saved (1 expired)" whatever was actually stored, which is why the whole
     section read as decoration — adding a card changed nothing on the screen
     behind it. */
  const [cards, setCards] = useState<ConsumerPaymentMethod[]>([])
  /* Tier and balance come from `loyalty_members`, where `rebalance_member`
     computes them. `consumer_profile` used to carry a copy of both, maintained
     by nothing — Priya's was reconciled by hand once and the second customer
     arrived with 0 against a ledger of 760. */
  const [rewards, setRewards] = useState<{ tier: string; balance: number } | null>(null)
  const prefs = effectivePreferences(profile)
  const [language, setLanguage] = useState(prefs.language)
  const [timeZone, setTimeZone] = useState(prefs.timeZone)

  const loadCards = useCallback(async () => {
    const { data } = await supabase.from(await piiSource('consumer_payment_methods')).select('*')
    if (data) setCards(data as ConsumerPaymentMethod[])
  }, [])

  useEffect(() => {
    void supabase.from('loyalty_members').select('tier,balance').eq('kind', 'consumer').maybeSingle()
      .then(({ data }) => {
        if (data) setRewards({ tier: String(data.tier), balance: Number(data.balance) })
      })
  }, [])

  useEffect(() => { loadCards() }, [loadCards])

  const save = async () => {
    setSaving(true)
    /* Checked here so the refusal reads in the customer's words, and again by
       a trigger so it cannot be skipped by talking to the API directly. */
    const check = validateDob(dob)
    if (!check.ok) { setSaving(false); showToast(check.reason); return }

    await supabase.from('consumer_profile').update({
      name, email, msisdn: phone, city,
      dob: dob || null,
      /* Typed in here means self-declared. Only a KYC check may claim more,
         and this screen is not one. */
      ...(dob && dob !== profile.dob ? { dob_source: 'self' } : {}),
    }).eq('user_id', profile.user_id)
    setSaving(false)
    showToast(check.note ?? 'Your details have been saved')
  }

  /* Preferences save on change rather than behind the button — a picker that needs a
     separate Save is the commonest way a setting silently fails to stick. */
  const savePreference = async (
    field: 'language' | 'timeZone',
    value: string,
    label: string,
  ) => {
    const column = field === 'language' ? 'preferred_language' : 'time_zone'
    await supabase.from('consumer_profile').update({ [column]: value }).eq('user_id', profile.user_id)

    /* Language and time zone change what the customer is sent and when, so an agent
       looking at a "why did I get this in English" complaint needs the date. */
    if (isAuditable(field)) {
      const now = new Date()
      await supabase.from('consumer_audit_log').insert({
        id: 'AUD-CU-' + Date.now(),
        when_date: now.toLocaleDateString('en-GB', { day: '2-digit', month: 'short', year: 'numeric' }) + ' ' +
                   now.toLocaleTimeString('en-GB', { hour: '2-digit', minute: '2-digit' }),
        action: field === 'language' ? 'preference.language' : 'preference.timezone',
        label: `${label} changed`, category: 'Preferences', severity: 'info',
        detail: `Set to ${value}`,
      })
    }
    showToast(`${label} updated`)
  }

  return (
    <>
      {/* Two columns from 1200px, one below (account-view.css). */}
      <div className="av-grid">
        {/* Profile card */}
        <BentoCard className="av-card" headingLevel={2} title={<CardTitle icon={<User size={18} />}>Personal details</CardTitle>}>
          <div style={{ display: 'flex', flexDirection: 'column', gap: '16px' }}>
            <Field label="Full name" icon={<User size={14} />}>
              <input style={inputStyle} value={name} onChange={(e) => setName(e.target.value)} />
            </Field>
            <Field label="Email" icon={<Mail size={14} />}>
              <input style={inputStyle} value={email} onChange={(e) => setEmail(e.target.value)} />
            </Field>
            <Field label="Phone" icon={<Phone size={14} />}>
              <input style={inputStyle} value={phone} onChange={(e) => setPhone(e.target.value)} />
            </Field>
            <Field label="City" icon={<MapPin size={14} />}>
              <input style={inputStyle} value={city} onChange={(e) => setCity(e.target.value)} />
            </Field>
            <Field label="Date of birth" icon={<Cake size={14} />}>
              <input style={inputStyle} type="date" value={dob}
                     max={new Date().toISOString().slice(0, 10)}
                     onChange={(e) => setDob(e.target.value)} />
              <p style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', marginTop: '4px' }}>
                {dob
                  ? `${dobLine(dob)} · ${sourceLine((profile.dob_source ?? 'self') as DobSource)}`
                  : `Optional. We ask because a mobile number cannot be issued in your own name until you are ${ADULT}.`}
              </p>
            </Field>
            <button
              onClick={save}
              disabled={saving}
              style={{
                ...btnPrimary,
                cursor: saving ? 'not-allowed' : 'pointer',
                alignSelf: 'flex-start',
              }}
            >
              {saving ? 'Saving…' : 'Save changes'}
            </button>
          </div>
        </BentoCard>

        {/* Preferences — the prototype's three-up grid. Language decides what the
            marketplace writes to this customer in; the marketplace serves India, UAE
            and Kenya, so the options are those regions'. */}
        <BentoCard className="av-card" headingLevel={2} title={<CardTitle icon={<Globe size={18} />}>Preferences</CardTitle>} text="How we talk to you">
          <div style={{ display: 'flex', flexDirection: 'column', gap: '16px' }}>
            <Field label="Preferred language" icon={<Globe size={14} />}>
              <select
                style={inputStyle}
                value={language}
                onChange={(e) => { setLanguage(e.target.value as typeof language); savePreference('language', e.target.value, 'Preferred language') }}
              >
                {LANGUAGES.map(l => <option key={l.value} value={l.value}>{l.label}</option>)}
              </select>
            </Field>
            <Field label="Time zone" icon={<Clock size={14} />}>
              <select
                style={inputStyle}
                value={timeZone}
                onChange={(e) => { setTimeZone(e.target.value); savePreference('timeZone', e.target.value, 'Time zone') }}
              >
                {TIME_ZONES.map(t => <option key={t} value={t}>{t}</option>)}
              </select>
            </Field>
            <p style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', margin: 0, lineHeight: 1.5 }}>
              Bills, order updates and support replies follow your language. Changes save straight away.
            </p>
          </div>
        </BentoCard>

        {/* The MSISDN above this card has been a display string since the
            screen was written. This is the allocation behind it — the SIM it
            is paired with, the plan, and how far an eSIM profile has got. */}
        <MyNumberCard userId={profile.user_id ?? null} />

        <AddressBookCard showToast={showToast} />

        <StockWatchCard showToast={showToast} onChanged={onWatchesChanged} />

        <MyReviewsCard showToast={showToast} />

        {/* Account summary */}
        <BentoCard className="av-card" headingLevel={2} title={<CardTitle icon={<Star size={18} />}>Account summary</CardTitle>}>
          <div style={{ display: 'flex', flexDirection: 'column', gap: '12px' }}>
            <SummaryRow label="Customer ID" value={profile.customer_id} />
            <SummaryRow label="Member since" value={profile.since} />
            <SummaryRow label="Tier"
              value={rewards ? rewards.tier.charAt(0).toUpperCase() + rewards.tier.slice(1) : '—'} />
            <SummaryRow label="Wallet balance" value={fmtIn(profile.wallet, profile.currency)} />
            <SummaryRow label="Reward points" value={rewards ? fmtPts(rewards.balance) : '—'} />
            <SummaryRow label="Payment method" value={profile.payment_method} />
          </div>
        </BentoCard>

        {/* Documents.
            Across both columns rather than in one: the cards above are two
            columns of fields, and this is a table with a date, a description
            and a link. In a 320px column it wraps into something nobody would
            read.
            It was its own tab, which put a customer's own agreement and mandate a
            navigation step away from the page about who they are — and the tab
            strip had grown to ten. It belongs with the details it documents. */}
        <BentoCard className="av-card av-grid__full" headingLevel={2} title={<CardTitle icon={<FolderOpen size={18} />}>Documents</CardTitle>}>
          {/* The customer's own id is the folder their documents are filed
              under, so the viewer has to carry it. */}
          <CustomerDocuments viewer={{ persona: 'consumer', customerId: profile.customer_id } as Viewer} />
        </BentoCard>
      </div>
    </>
  )
}


/* Sign-in and security, its own tab. It used to be one card at the bottom of My
   details, which had grown to eight cards — and the account menu's "Sign-in &
   security" had nowhere to point at. */
/* `verified_at` is a date column and arrives as 2024-02-03. Every other date a
   customer sees on these screens reads "03 Feb 2024" — `pwd_changed` and
   `since` are both stored that way — so the one machine-formatted date on the
   card was the one that looked out of place. */
function asDay(iso: string): string {
  const d = new Date(iso)
  return isNaN(d.getTime()) ? iso
    : d.toLocaleDateString('en-GB', { day: '2-digit', month: 'short', year: 'numeric' })
}

function SecurityTab({ profile, showToast }: { profile: ConsumerProfile; showToast: (m: string) => void }) {
  const [modal, setModal] = useState<null | 'password' | 'mfa' | 'payments' | 'sessions'>(null)
  const [cards, setCards] = useState<ConsumerPaymentMethod[]>([])
  /* Whether this account is bound to an Aventa ID, and to which subscriber.
     Read here rather than assumed from `identity_source`: an account opened
     here and linked afterwards is 'self' and still signs in either way. */
  const [link, setLink] = useState<Awaited<ReturnType<typeof myLink>>>(null)

  const loadCards = useCallback(async () => {
    const { data } = await supabase.from(await piiSource('consumer_payment_methods')).select('*')
    if (data) setCards(data as ConsumerPaymentMethod[])
  }, [])
  useEffect(() => { loadCards() }, [loadCards])
  useEffect(() => { void myLink().then(setLink) }, [])

  /* What this account may actually be offered. An account opened with an
     Aventa ID never had a marketplace password to choose, so "Change" would
     offer to change something that does not exist. */
  const security = securityOptions(profile.identity_source ?? 'self', !!link)

  return (
    <>
        {/* A settings list: one row per setting, its action on the right. */}
        <BentoCard className="av-card" headingLevel={2} title={<CardTitle icon={<Shield size={18} />}>Sign-in & security</CardTitle>}>
          <ul className="av-settings">
            <SecurityRow
              icon={<KeyRound size={16} />}
              label="Aventa ID"
              positive={!!link}
              value={link
                ? `Linked ${link.how === 'provisioned' ? 'when this account was opened' : 'after signing in to confirm it was yours'} · ${link.msisdn} · ${link.plan}`
                : 'Not linked. If you have an Aventa account, choose Continue with Aventa ID next time you sign in and we will ask you to confirm this account is yours.'}
              action={null}
            />
            {/* Provenance, and what it is worth. A name the telco checked
                against an identity document is a different thing from a name
                somebody typed into a form, and the account should say which
                one it is holding. */}
            {profile.verified_by && (
              <SecurityRow
                icon={<ShieldCheck size={16} />}
                label="Identity verification"
                positive
                value={`Verified by ${profile.verified_by}${profile.verified_at ? ` on ${asDay(profile.verified_at)}` : ''}`}
                action={null}
              />
            )}
            <SecurityRow
              icon={<Lock size={16} />}
              label="Password"
              value={security.canChangePassword
                ? `Last changed ${profile.pwd_changed} · ${security.note}`
                : security.note}
              action={security.canChangePassword ? 'Change' : null}
              onClick={security.canChangePassword ? () => setModal('password') : undefined}
            />
            <SecurityRow
              icon={<Shield size={16} />}
              label="Two-factor auth"
              value={profile.mfa_enabled ? 'Enabled' : 'Not enabled'}
              action={profile.mfa_enabled ? 'Manage' : 'Enable'}
              positive={profile.mfa_enabled}
              onClick={() => setModal('mfa')}
            />
            <SecurityRow
              icon={<CreditCard size={16} />}
              label="Payment methods"
              value={paymentSummary(cards)}
              action="Manage"
              onClick={() => setModal('payments')}
            />
            <SecurityRow
              icon={<Clock size={16} />}
              label="Active sessions"
              value={`${profile.active_sessions} ${profile.active_sessions === 1 ? 'device' : 'devices'}`}
              action="Sign out all"
              onClick={() => setModal('sessions')}
            />
          </ul>
        </BentoCard>
      {modal === 'password' && <PasswordModal profile={profile} onClose={() => setModal(null)} showToast={showToast} />}
      {modal === 'mfa' && <MfaModal profile={profile} onClose={() => setModal(null)} showToast={showToast} />}
      {modal === 'payments' && <PaymentsModal onClose={() => { setModal(null); loadCards() }} showToast={showToast} />}
      {modal === 'sessions' && <SessionsModal profile={profile} onClose={() => setModal(null)} showToast={showToast} />}
    </>
  )
}

/* ============================ SECURITY MODALS ============================
   Every window on this screen is the shared Dialog: named as a dialog, labelled
   by its title, focus kept inside while it is open and handed back to the
   button that opened it, Escape closes it. The local Modal it replaces did
   none of those — Tab walked out of it into the page behind. */

function PasswordModal({ profile, onClose, showToast }: { profile: ConsumerProfile; onClose: () => void; showToast: (m: string) => void }) {
  const [cur, setCur] = useState('')
  const [nw, setNw] = useState('')
  const [confirm, setConfirm] = useState('')
  const [err, setErr] = useState('')
  const [saving, setSaving] = useState(false)
  /* Keyed on the address the session is authenticated as, not profile.email.
     The two are equal now — `20260806090000` brought the profile into line with
     the sign-in, because the profile address is what gets printed on the bill
     and the customer had never seen it — but the session is still what to ask.
     `profile.email` is editable on the tab above; a password modal keyed on a
     field somebody can type into is a password modal keyed on nothing. */
  const [authEmail, setAuthEmail] = useState<string | null>(null)
  useEffect(() => { currentEmail().then(setAuthEmail) }, [])
  const demo = authEmail !== null && isDemoAccount(authEmail)
  const strength = strengthOf(nw)

  const submit = async () => {
    setErr('')
    const check = checkNewPassword(cur, nw, confirm)
    if (!check.ok) { setErr(check.reason!); return }

    setSaving(true)
    try {
      /* This used to stamp pwd_changed and write an audit row without ever calling
         Supabase Auth — it reported success and the password did not change. It now
         actually changes, which means the current password is genuinely checked. */
      await changePassword(cur, nw)
    } catch (e) {
      setSaving(false)
      setErr(e instanceof SignInError ? e.message : 'We could not change your password just now.')
      return
    }

    const today = new Date().toLocaleDateString('en-GB', { day: '2-digit', month: 'short', year: 'numeric' })
    await supabase.from('consumer_profile').update({ pwd_changed: today }).eq('user_id', profile.user_id)
    await supabase.from('consumer_audit_log').insert({
      id: 'AUD-CU-' + Date.now(), when_date: today + ' ' + new Date().toLocaleTimeString('en-GB', { hour: '2-digit', minute: '2-digit' }),
      action: 'password.changed', label: 'Password changed', category: 'Security', severity: 'warning',
      detail: 'Changed by the account holder',
    })
    setSaving(false)
    showToast('Your password has been changed')
    onClose()
  }

  return (
    <Dialog open title="Change password" onClose={onClose}>
      <div style={{ display: 'flex', flexDirection: 'column', gap: '16px' }}>
        <Field label="Current password" icon={<Lock size={14} />}>
          <input type="password" style={inputStyle} value={cur} onChange={(e) => setCur(e.target.value)} placeholder="Enter current password" />
        </Field>
        <Field label="New password" icon={<Lock size={14} />}>
          <input type="password" style={inputStyle} value={nw} onChange={(e) => setNw(e.target.value)} placeholder="At least 12 characters" />
        </Field>
        <Field label="Confirm new password" icon={<Lock size={14} />}>
          <input type="password" style={inputStyle} value={confirm} onChange={(e) => setConfirm(e.target.value)} placeholder="Re-enter new password" />
        </Field>
        {nw.length > 0 && (
          <div style={{ display: 'flex', alignItems: 'center', gap: '8px' }}>
            <div style={{ flex: 1, height: '4px', borderRadius: '2px', background: 'var(--border)', overflow: 'hidden' }}>
              <div style={{
                width: `${(strength.level / 3) * 100}%`, height: '100%',
                background: strength.level >= 3 ? 'var(--success)' : strength.level === 2 ? 'var(--warning)' : 'var(--danger)',
                transition: 'width 150ms ease',
              }} />
            </div>
            <span style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', minWidth: '64px' }}>{strength.label}</span>
          </div>
        )}
        <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>
          At least {MIN_LENGTH} characters. A long passphrase is stronger than a short one with symbols in it.
        </div>
        {/* The demo personas are shared — one visitor changing Priya's password would
            lock out everybody else, and the credentials are printed on the sign-in
            cards. Said plainly rather than failing at the server. */}
        {demo && (
          <div style={{ fontSize: 'var(--text-xs)', color: 'var(--warning)', background: '#FEF3C7', padding: '10px 12px', borderRadius: 'var(--radius)', lineHeight: 1.5 }}>
            This is a shared demonstration account, so its password is fixed — the
            credentials on the sign-in cards have to keep working. Everything else on
            this form is live: your current password is checked for real.
          </div>
        )}
        {err && <div style={{ fontSize: 'var(--text-sm)', color: 'var(--danger)', fontWeight: 600 }}>{err}</div>}
        <div style={{ display: 'flex', gap: '12px', justifyContent: 'flex-end' }}>
          <button onClick={onClose} style={btnSecondary}>Cancel</button>
          <button onClick={submit} disabled={saving || demo} style={{ ...btnPrimary, opacity: demo ? 0.5 : 1, cursor: demo ? 'not-allowed' : 'pointer' }}>
            {saving ? 'Saving…' : 'Change password'}
          </button>
        </div>
      </div>
    </Dialog>
  )
}

function MfaModal({ profile, onClose, showToast }: { profile: ConsumerProfile; onClose: () => void; showToast: (m: string) => void }) {
  const [enabled, setEnabled] = useState(profile.mfa_enabled)
  const [code, setCode] = useState('')
  const [step, setStep] = useState<'manage' | 'verify'>(profile.mfa_enabled ? 'manage' : 'verify')
  const [saving, setSaving] = useState(false)

  const toggle = async () => {
    setSaving(true)
    const newState = !enabled
    await supabase.from('consumer_profile').update({ mfa_enabled: newState }).eq('user_id', profile.user_id)
    const today = new Date().toLocaleDateString('en-GB', { day: '2-digit', month: 'short', year: 'numeric' })
    await supabase.from('consumer_audit_log').insert({
      id: 'AUD-CU-' + Date.now(), when_date: today + ' ' + new Date().toLocaleTimeString('en-GB', { hour: '2-digit', minute: '2-digit' }),
      action: newState ? 'mfa.enabled' : 'mfa.disabled',
      label: newState ? 'Two-factor auth enabled' : 'Two-factor auth disabled',
      category: 'Security', severity: 'warning',
      detail: 'Changed by the account holder',
    })
    setEnabled(newState)
    setSaving(false)
    showToast(newState ? 'Two-factor auth is now on' : 'Two-factor auth is now off')
    if (newState) onClose()
  }

  const verify = async () => {
    if (code.length !== 6) { showToast('Enter the 6-digit code from your authenticator app'); return }
    await toggle()
  }

  return (
    <Dialog open title="Two-factor authentication" onClose={onClose}>
      {step === 'manage' ? (
        <div style={{ display: 'flex', flexDirection: 'column', gap: '16px' }}>
          <div style={{ display: 'flex', alignItems: 'center', gap: '12px', padding: '16px', background: '#DCFCE7', borderRadius: 'var(--radius)' }}>
            <Shield size={24} style={{ color: 'var(--success)' }} />
            <div>
              <div style={{ fontWeight: 700, fontSize: 'var(--text-sm)' }}>Two-factor auth is on</div>
              <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-secondary)' }}>
                You need a code from your authenticator app to sign in.
              </div>
            </div>
          </div>
          <div style={{ fontSize: 'var(--text-sm)', color: 'var(--text-secondary)' }}>
            Turning it off means anyone with your password can sign in. We recommend keeping it on.
          </div>
          <div style={{ display: 'flex', gap: '12px', justifyContent: 'flex-end' }}>
            <button onClick={onClose} style={btnSecondary}>Close</button>
            <button onClick={toggle} disabled={saving} style={{ ...btnPrimary, background: 'var(--danger)' }}>
              {saving ? 'Working…' : 'Turn off 2FA'}
            </button>
          </div>
        </div>
      ) : (
        <div style={{ display: 'flex', flexDirection: 'column', gap: '16px' }}>
          <div style={{ fontSize: 'var(--text-sm)', color: 'var(--text-secondary)' }}>
            Scan the QR code in your authenticator app (Google Authenticator, Authy, etc.) and enter the 6-digit code it shows.
          </div>
          <div style={{
            display: 'flex', alignItems: 'center', justifyContent: 'center',
            padding: '24px', background: 'var(--bg-alt)', borderRadius: 'var(--radius)',
            border: '2px dashed var(--border)',
          }}>
            <Shield size={48} style={{ color: 'var(--brand-accent-dark)' }} />
          </div>
          <Field label="6-digit code" icon={<Lock size={14} />}>
            <input style={inputStyle} value={code} onChange={(e) => setCode(e.target.value.replace(/\D/g, '').slice(0, 6))} placeholder="000000" maxLength={6} />
          </Field>
          <div style={{ display: 'flex', gap: '12px', justifyContent: 'flex-end' }}>
            <button onClick={onClose} style={btnSecondary}>Cancel</button>
            <button onClick={verify} disabled={saving} style={btnPrimary}>{saving ? 'Verifying…' : 'Verify and enable'}</button>
          </div>
        </div>
      )}
    </Dialog>
  )
}

function PaymentsModal({ onClose, showToast }: { onClose: () => void; showToast: (m: string) => void }) {
  const [payments, setPayments] = useState<ConsumerPaymentMethod[]>([])
  const [loading, setLoading] = useState(true)
  const [adding, setAdding] = useState(false)
  const [newKind, setNewKind] = useState('Visa')
  const [newDetail, setNewDetail] = useState('')
  const [newHolder, setNewHolder] = useState('')
  const [newExp, setNewExp] = useState('')

  const load = useCallback(async () => {
    const { data } = await supabase.from(await piiSource('consumer_payment_methods')).select('*').order('added')
    if (data) setPayments(data as ConsumerPaymentMethod[])
    setLoading(false)
  }, [])

  useEffect(() => { load() }, [load])

  const setPrimary = async (id: string) => {
    await supabase.from('consumer_payment_methods').update({ is_primary: false }).neq('id', '')
    await supabase.from('consumer_payment_methods').update({ is_primary: true }).eq('id', id)
    load()
    showToast('Primary payment method updated')
  }

  const remove = async (id: string) => {
    await supabase.from('consumer_payment_methods').delete().eq('id', id)
    load()
    showToast('Payment method removed')
  }

  const add = async () => {
    if (!newDetail || !newHolder) { showToast('Card number and cardholder name are required'); return }
    const id = 'PM-' + Date.now()
    const today = new Date().toLocaleDateString('en-GB', { day: '2-digit', month: 'short', year: 'numeric' })
    await supabase.from('consumer_payment_methods').insert({
      id, kind: newKind, detail: '•••• ' + newDetail.slice(-4), holder: newHolder,
      expires: newExp || null, is_primary: false, status: 'active', added: today,
    })
    setNewDetail(''); setNewHolder(''); setNewExp('')
    setAdding(false)
    load()
    showToast('Payment method added')
  }

  return (
    <Dialog open title="Payment methods" onClose={onClose}>
      {loading ? (
        <div style={{ textAlign: 'center', padding: '24px', color: 'var(--text-secondary)' }}>Loading…</div>
      ) : (
        <div style={{ display: 'flex', flexDirection: 'column', gap: '12px' }}>
          {payments.map((p) => (
            <div key={p.id} style={{
              display: 'flex', gap: '12px', alignItems: 'center', padding: '14px',
              border: '1px solid var(--border)', borderRadius: 'var(--radius)',
            }}>
              <CreditCard size={20} style={{ color: 'var(--text-tertiary)' }} />
              <div style={{ flex: 1 }}>
                <div style={{ fontWeight: 700, fontSize: 'var(--text-sm)' }}>
                  {p.kind} {p.detail}
                  {p.is_primary && <span style={{ marginLeft: '8px', fontSize: 'var(--text-xs)', color: 'var(--brand-accent-dark)' }}>Primary</span>}
                </div>
                <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>
                  {p.holder}{p.expires ? ` · expires ${p.expires}` : ''} · added {p.added}
                </div>
                {p.status === 'expired' && <span style={{ fontSize: 'var(--text-xs)', color: 'var(--danger)', fontWeight: 600 }}>Expired</span>}
              </div>
              {!p.is_primary && p.status === 'active' && (
                <button onClick={() => setPrimary(p.id)} style={btnSmall}>Make primary</button>
              )}
              <button onClick={() => remove(p.id)} style={{ ...btnSmall, color: 'var(--danger)', borderColor: '#FCA5A5' }}>
                <Trash2 size={14} />
              </button>
            </div>
          ))}

          {adding ? (
            <div style={{ display: 'flex', flexDirection: 'column', gap: '12px', padding: '16px', border: '1px solid var(--border)', borderRadius: 'var(--radius)' }}>
              <div style={{ fontWeight: 700, fontSize: 'var(--text-sm)' }}>Add a payment method</div>
              <select style={inputStyle} value={newKind} onChange={(e) => setNewKind(e.target.value)}>
                <option>Visa</option><option>Mastercard</option><option>Amex</option><option>Bill to mobile</option>
              </select>
              <input style={inputStyle} value={newDetail} onChange={(e) => setNewDetail(e.target.value)} placeholder="Card number" />
              <input style={inputStyle} value={newHolder} onChange={(e) => setNewHolder(e.target.value)} placeholder="Cardholder name" />
              <input style={inputStyle} value={newExp} onChange={(e) => setNewExp(e.target.value)} placeholder="MM/YYYY" />
              <div style={{ display: 'flex', gap: '12px', justifyContent: 'flex-end' }}>
                <button onClick={() => setAdding(false)} style={btnSecondary}>Cancel</button>
                <button onClick={add} style={btnPrimary}>Add</button>
              </div>
            </div>
          ) : (
            <button onClick={() => setAdding(true)} style={{
              display: 'inline-flex', alignItems: 'center', gap: '8px', alignSelf: 'flex-start',
              minHeight: '44px', padding: '10px 20px', borderRadius: 'var(--radius)', border: '1px solid var(--brand-accent-dark)',
              background: 'white', color: 'var(--brand-accent-dark)', fontWeight: 600,
              fontSize: 'var(--text-sm)', cursor: 'pointer',
            }}>
              <Plus size={16} /> Add payment method
            </button>
          )}
          <div style={{ display: 'flex', justifyContent: 'flex-end', marginTop: '8px' }}>
            <button onClick={onClose} style={btnSecondary}>Done</button>
          </div>
        </div>
      )}
    </Dialog>
  )
}

function SessionsModal({ profile, onClose, showToast }: { profile: ConsumerProfile; onClose: () => void; showToast: (m: string) => void }) {
  const [count, setCount] = useState(profile.active_sessions)
  const [saving, setSaving] = useState(false)

  const signOutAll = async () => {
    setSaving(true)
    await supabase.from('consumer_profile').update({ active_sessions: 0 }).eq('user_id', profile.user_id)
    const today = new Date().toLocaleDateString('en-GB', { day: '2-digit', month: 'short', year: 'numeric' })
    await supabase.from('consumer_audit_log').insert({
      id: 'AUD-CU-' + Date.now(), when_date: today + ' ' + new Date().toLocaleTimeString('en-GB', { hour: '2-digit', minute: '2-digit' }),
      action: 'sessions.revoked', label: 'All sessions signed out', category: 'Security', severity: 'warning',
      detail: 'All devices signed out by the account holder',
    })
    setCount(0)
    setSaving(false)
    showToast('All devices have been signed out')
    onClose()
  }

  return (
    <Dialog open title="Active sessions" onClose={onClose}>
      <div style={{ display: 'flex', flexDirection: 'column', gap: '16px' }}>
        <div style={{
          display: 'flex', alignItems: 'center', gap: '12px', padding: '16px',
          background: 'var(--bg-alt)', borderRadius: 'var(--radius)',
        }}>
          <Clock size={24} style={{ color: 'var(--brand-accent-dark)' }} />
          <div>
            <div style={{ fontWeight: 700, fontSize: 'var(--text-sm)' }}>
              {count} {count === 1 ? 'device' : 'devices'} currently signed in
            </div>
            <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>
              This includes this browser and any other devices where you are signed in.
            </div>
          </div>
        </div>
        <div style={{ fontSize: 'var(--text-sm)', color: 'var(--text-secondary)' }}>
          Signing out all devices means you will need to enter your password again on every device, including this one.
        </div>
        <div style={{ display: 'flex', gap: '12px', justifyContent: 'flex-end' }}>
          <button onClick={onClose} style={btnSecondary}>Cancel</button>
          <button onClick={signOutAll} disabled={saving || count === 0} style={{ ...btnPrimary, background: 'var(--danger)' }}>
            {saving ? 'Signing out…' : 'Sign out all devices'}
          </button>
        </div>
      </div>
    </Dialog>
  )
}

/* ============================ NOTIFICATIONS TAB ============================
   The whole subject moved to `notification_rules` / `notification_preferences`,
   which the marketplace configures and every persona reads the same way. This
   tab is now the shared screen with a customer's persona passed to it — the
   eight hard-coded toggles that used to live here could not be configured, had
   no wording behind them and no record of what was actually sent. */

/* ============================== ACTIVITY TAB ============================== */
function ActivityTab({ log }: { log: ConsumerAuditEntry[] }) {
  return (
    <div className="av-stack">
      <div className="av-note">
        <Info size={20} className="av-note__icon" aria-hidden="true" />
        <div className="av-note__text">
          <strong>Everything that has happened on this account.</strong> Who bought what, who changed a spend cap, when a password was changed. As the account owner you see all of it; everyone else on the account sees only their own orders. Nothing here can be deleted, including by you — which is the point of it.
        </div>
      </div>

      <BentoCard className="av-card" headingLevel={2} title={<CardTitle icon={<History size={18} />}>Account activity log</CardTitle>} text={`${log.length} entries on record`}>
        {/* A table on desktop; below 768px each row becomes a stacked card of
            label/value pairs, the labels coming from data-label
            (account-view.css). */}
        <div className="av-table-wrap">
          <table role="table" className="av-table">
            <thead role="rowgroup">
              <tr role="row">
                <th role="columnheader" scope="col">When</th>
                <th role="columnheader" scope="col">What</th>
                <th role="columnheader" scope="col">Category</th>
                <th role="columnheader" scope="col">Detail</th>
              </tr>
            </thead>
            <tbody role="rowgroup">
              {log.map((e) => (
                <tr role="row" key={e.id}>
                  <td role="cell" data-label="When" className="av-nowrap">{e.when_date}</td>
                  <td role="cell" data-label="What">
                    <div style={{ fontWeight: 600 }}>{e.label}</div>
                    <div className="av-muted">{e.action}</div>
                  </td>
                  <td role="cell" data-label="Category">
                    <span style={{
                      padding: '2px 8px', borderRadius: 'var(--radius-full)',
                      fontSize: 'var(--text-xs)', fontWeight: 600,
                      background: 'var(--bg-alt)', color: SEV_COLORS[e.severity] || 'var(--text-secondary)',
                    }}>
                      {e.category}
                    </span>
                  </td>
                  <td role="cell" data-label="Detail" style={{ color: 'var(--text-secondary)' }}>{e.detail || '—'}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      </BentoCard>
    </div>
  )
}

/* ============================== HOUSEHOLD TAB ============================== */
const ROLE_OPTIONS = [
  { value: 'Adult member', label: 'Adult member — can buy within a monthly cap' },
  { value: 'Young person', label: 'Young person — requests need your approval' },
  { value: 'View only', label: 'View only — sees the bill, cannot buy' },
]

function HouseholdTab({ members: initialMembers, currency, showToast }: {
  members: ConsumerHouseholdMember[]
  /* The household spends the account holder's money. One currency for the whole
     card, taken from the profile rather than from the market the storefront
     happens to be set to. */
  currency: string
  showToast: (m: string) => void
}) {
  const { fmtIn, book } = useMarket()
  const mark = book.currencies.find(c => c.code === currency)?.symbol ?? currency
  const [members, setMembers] = useState<ConsumerHouseholdMember[]>(initialMembers)
  const [showAdd, setShowAdd] = useState(false)
  const [editingId, setEditingId] = useState<string | null>(null)
  const [addName, setAddName] = useState('')
  const [addEmail, setAddEmail] = useState('')
  const [addRole, setAddRole] = useState('Adult member')
  /* A starting figure in the household's own money. '40' was a dollar default,
     and left alone it becomes a forty-rupee monthly allowance — about the price
     of nothing. Taken from what the other members are actually capped at, which
     is the only figure on this screen that is already in the right currency. */
  const capSuggestion = members
    .map(m => Number(m.cap ?? 0)).filter(c => c > 0).sort((a, b) => a - b)[0] ?? 0
  const capStep = capSuggestion >= 500 ? 100 : 5
  const [addCap, setAddCap] = useState(capSuggestion ? String(capSuggestion) : '')
  const [saving, setSaving] = useState(false)

  // Per-member edit state
  const [editRole, setEditRole] = useState('')
  const [editCap, setEditCap] = useState('')

  const active = members.filter((m) => m.status === 'active')
  const capped = members.filter((m) => m.cap !== null && m.cap !== undefined && m.cap > 0)

  const openEdit = (m: ConsumerHouseholdMember) => {
    setEditingId(m.id)
    setEditRole(m.role_name)
    setEditCap(m.cap !== null && m.cap !== undefined ? String(m.cap) : '')
  }

  const saveEdit = async (m: ConsumerHouseholdMember) => {
    setSaving(true)
    const newCap = editCap === '' ? null : parseFloat(editCap)
    await supabase.from('consumer_household').update({
      role_name: editRole,
      cap: newCap,
    }).eq('id', m.id)
    setMembers((prev) => prev.map((x) => x.id === m.id ? { ...x, role_name: editRole, cap: newCap } : x))
    setEditingId(null)
    setSaving(false)
    showToast(`${m.name} updated`)
  }

  const removeMember = async (m: ConsumerHouseholdMember) => {
    if (!confirm(`Remove ${m.name} from the account?`)) return
    await supabase.from('consumer_household').delete().eq('id', m.id)
    setMembers((prev) => prev.filter((x) => x.id !== m.id))
    showToast(`${m.name} removed from the account`)
  }

  const resendInvite = (m: ConsumerHouseholdMember) => {
    showToast(`Invite resent to ${m.email} — link valid for 7 days`)
  }

  const addMember = async () => {
    if (!addName.trim() || !addEmail.trim()) { showToast('Name and email are required'); return }
    setSaving(true)
    const id = 'HH-' + Math.random().toString(36).slice(2, 8).toUpperCase()
    const initials = addName.trim().split(' ').map((w: string) => w[0]).join('').slice(0, 2).toUpperCase()
    const newMember: ConsumerHouseholdMember = {
      id, name: addName.trim(), email: addEmail.trim(),
      role_id: 'CO-ADULT', role_name: addRole, status: 'invited',
      joined: 'Just now', last_active: 'Never',
      mfa: false, is_you: false,
      cap: addRole === 'View only' ? null : parseFloat(addCap) || capSuggestion,
      spent: 0,
    }
    await supabase.from('consumer_household').insert({
      ...newMember,
      initials,
    })
    setMembers((prev) => [...prev, newMember])
    setAddName(''); setAddEmail(''); setAddRole('Adult member'); setAddCap('40')
    setShowAdd(false)
    setSaving(false)
    showToast(`Invite sent to ${newMember.email} — link valid for 7 days`)
  }

  return (
    <div className="av-stack">
      <div className="av-note">
        <Users size={20} className="av-note__icon" aria-hidden="true" />
        <div className="av-note__text">
          Everyone here shares one bill and one basket history, but each person only sees their own orders.
          {' '}
          <strong>{capped.length} {capped.length === 1 ? 'person has' : 'people have'}</strong> a monthly spend cap; anything above it comes to you to approve.
        </div>
      </div>

      <BentoCard className="av-card" headingLevel={2} title={<CardTitle icon={<Users size={18} />}>People on this account</CardTitle>} text={`${active.length} active · ${members.length - active.length} invited`}>
        <div style={{ display: 'flex', flexDirection: 'column', gap: '0' }}>
          {members.map((m) => (
            <div key={m.id}>
              {/* Wraps on a phone: the cap, status and actions drop under the
                  name rather than squeezing it to one word a line. */}
              <div className="av-member" style={{
                borderBottom: editingId === m.id ? 'none' : '1px solid var(--border-light)',
              }}>
                {/* Avatar */}
                <div style={{
                  width: '44px', height: '44px', borderRadius: '50%',
                  background: m.is_you ? 'var(--brand-accent-dark)' : 'var(--bg-alt)',
                  color: m.is_you ? 'white' : 'var(--text-secondary)',
                  display: 'flex', alignItems: 'center', justifyContent: 'center',
                  fontWeight: 700, fontSize: 'var(--text-sm)', flexShrink: 0,
                }}>
                  {m.name.split(' ').map((w) => w[0]).join('').slice(0, 2)}
                </div>

                <div className="av-member__who">
                  <div style={{ fontWeight: 700, fontSize: 'var(--text-sm)' }}>
                    {m.name}
                    {m.is_you && <span style={{ marginLeft: '8px', fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>(you)</span>}
                  </div>
                  <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>{m.email}</div>
                  <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', marginTop: '2px' }}>
                    {m.role_name} · Joined {m.joined} · Last active {m.last_active || 'Never'}
                  </div>
                </div>

                {/* MFA badge */}
                <div style={{
                  display: 'flex', alignItems: 'center', gap: '4px',
                  fontSize: 'var(--text-xs)', fontWeight: 600,
                  color: m.mfa ? 'var(--success)' : 'var(--warning)',
                }}>
                  <Shield size={14} />
                  {m.mfa ? '2FA on' : 'No 2FA'}
                </div>

                {/* Cap */}
                {m.cap !== null && m.cap !== undefined && m.cap > 0 && (
                  <div style={{ textAlign: 'right', flexShrink: 0 }}>
                    <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>Monthly cap</div>
                    <div style={{ fontWeight: 700, fontSize: 'var(--text-sm)' }}>{fmtIn(m.cap, currency)}</div>
                    <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>
                      {fmtIn(m.spent ?? 0, currency)} spent
                    </div>
                  </div>
                )}

                {/* Status */}
                <StatusBadge tone={statusTone(m.status)}>{m.status}</StatusBadge>

                {/* Actions — not shown for yourself */}
                {!m.is_you && (
                  <div style={{ display: 'flex', flexWrap: 'wrap', gap: '6px', flexShrink: 0 }}>
                    {m.status === 'invited' && (
                      <button onClick={() => resendInvite(m)} style={btnSecondarySmall}>
                        Resend invite
                      </button>
                    )}
                    <button
                      onClick={() => editingId === m.id ? setEditingId(null) : openEdit(m)}
                      style={btnSecondarySmall}
                    >
                      {editingId === m.id ? 'Cancel' : 'Manage'}
                    </button>
                    <button
                      onClick={() => removeMember(m)}
                      style={{ ...btnSecondarySmall, color: 'var(--danger)', borderColor: 'var(--danger)' }}
                    >
                      Remove
                    </button>
                  </div>
                )}
              </div>

              {/* Inline edit panel */}
              {editingId === m.id && (
                <div style={{
                  padding: '16px 20px', marginBottom: '8px',
                  background: 'var(--bg-alt)', borderRadius: 'var(--radius)',
                  border: '1px solid var(--border)', borderTop: 'none',
                  display: 'flex', flexDirection: 'column', gap: '14px',
                }}>
                  <div style={{ fontWeight: 600, fontSize: 'var(--text-sm)' }}>Edit {m.name}</div>
                  <div className="av-two">
                    <Field label="Role" icon={<Users size={14} />}>
                      <select style={inputStyle} value={editRole} onChange={(e) => setEditRole(e.target.value)}>
                        {ROLE_OPTIONS.map((r) => <option key={r.value} value={r.value}>{r.label}</option>)}
                      </select>
                    </Field>
                    {editRole !== 'View only' && (
                      <Field label={`Monthly spend cap (${mark})`} icon={<Wallet size={14} />}>
                        <input
                          style={inputStyle} type="number" min="0" step={capStep}
                          value={editCap} onChange={(e) => setEditCap(e.target.value)}
                          placeholder={`e.g. ${capSuggestion || capStep} — leave blank for no cap`}
                        />
                      </Field>
                    )}
                  </div>
                  <div style={{ display: 'flex', gap: '10px', justifyContent: 'flex-end' }}>
                    <button onClick={() => setEditingId(null)} style={btnSecondary}>Cancel</button>
                    <button onClick={() => saveEdit(m)} disabled={saving} style={btnPrimary}>
                      {saving ? 'Saving…' : 'Save changes'}
                    </button>
                  </div>
                </div>
              )}
            </div>
          ))}
        </div>

        {/* Add someone */}
        {!showAdd ? (
          <button
            onClick={() => setShowAdd(true)}
            style={{
              marginTop: '16px', display: 'inline-flex', alignItems: 'center', gap: '8px',
              minHeight: '44px', padding: '10px 20px', borderRadius: 'var(--radius)', border: '1px solid var(--brand-accent-dark)',
              background: 'white', color: 'var(--brand-accent-dark)', fontWeight: 600,
              fontSize: 'var(--text-sm)', cursor: 'pointer',
            }}
          >
            <Plus size={16} /> Add someone
          </button>
        ) : (
          <div style={{
            marginTop: '16px', padding: '20px',
            border: '1px solid var(--border)', borderRadius: 'var(--radius)',
            display: 'flex', flexDirection: 'column', gap: '14px',
          }}>
            <div style={{ fontWeight: 700, fontSize: 'var(--text-sm)' }}>Invite someone to your account</div>
            <div className="av-two">
              <Field label="Full name" icon={<User size={14} />}>
                <input style={inputStyle} value={addName} onChange={(e) => setAddName(e.target.value)} placeholder="e.g. Ananya Raman" />
              </Field>
              <Field label="Email address" icon={<Mail size={14} />}>
                <input style={inputStyle} type="email" value={addEmail} onChange={(e) => setAddEmail(e.target.value)} placeholder="e.g. ananya@gmail.com" />
              </Field>
            </div>
            <div className="av-two">
              <Field label="Role" icon={<Users size={14} />}>
                <select style={inputStyle} value={addRole} onChange={(e) => setAddRole(e.target.value)}>
                  {ROLE_OPTIONS.map((r) => <option key={r.value} value={r.value}>{r.label}</option>)}
                </select>
              </Field>
              {addRole !== 'View only' && (
                <Field label={`Monthly spend cap (${mark})`} icon={<Wallet size={14} />}>
                  <input
                    style={inputStyle} type="number" min="0" step={capStep}
                    value={addCap} onChange={(e) => setAddCap(e.target.value)}
                    placeholder={`e.g. ${capSuggestion || capStep} — leave blank for no cap`}
                  />
                </Field>
              )}
            </div>
            <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>
              They will receive an email invite with a link to set up their account. The link is valid for 7 days.
            </div>
            <div style={{ display: 'flex', gap: '10px', justifyContent: 'flex-end' }}>
              <button onClick={() => setShowAdd(false)} style={btnSecondary}>Cancel</button>
              <button onClick={addMember} disabled={saving} style={btnPrimary}>
                {saving ? 'Sending…' : 'Send invite'}
              </button>
            </div>
          </div>
        )}
      </BentoCard>
    </div>
  )
}

const btnSecondarySmall: React.CSSProperties = {
  minHeight: '44px',
  padding: '5px 12px', borderRadius: 'var(--radius)', border: '1px solid var(--border-strong)',
  background: 'white', color: 'var(--text-secondary)', fontWeight: 600,
  fontSize: 'var(--text-xs)', cursor: 'pointer',
}

/* ============================== REFUNDS TAB ============================== */
/* The customer's side of the same record the seller and the marketplace read.
   It used to be a list in a table only this page could see, so nobody who could
   act on a refund could see one. What changed here is the two things a customer
   actually wants: who is deciding and by when, and a way to ask in the first
   place. */
function RefundsTab({ book, onChanged, showToast }: {
  book: RefundBook; onChanged: () => Promise<void> | void; showToast: (m: string) => void
}) {
  const { fmtIn } = useMarket()
  const [asking, setAsking] = useState(false)
  const now = new Date()
  /* Grouped rather than added up. A customer's refunds are normally all in one
     currency, but "normally" is not a rule the code can rely on — somebody who
     bought while abroad has two, and one added total of them would be a number
     in no currency at all. */
  const back = byCurrency(book.refunds
    .filter((r) => r.state === 'refunded' || r.state === 'partial')
    .map((r) => money(Number(r.refunded ?? 0), r.currency)))
  const waiting = book.refunds.filter((r) => !STATES[r.state].final)

  return (
    <div className="av-stack">
      <div className="av-stats">
        <StatBox icon={<RotateCcw size={20} />} label="Money back"
                 value={back.length === 0
                   ? fmtIn(0, book.refunds[0]?.currency ?? 'USD')
                   : back.map((b) => fmtIn(b.total.amount, b.currency)).join(' · ')} />
        <StatBox icon={<Clock size={20} />} label="Still waiting" value={String(waiting.length)} />
        <StatBox icon={<Check size={20} />} label="Requests made" value={String(book.refunds.length)} />
      </div>

      <BentoCard className="av-card" headingLevel={2} title={<CardTitle icon={<RotateCcw size={18} />}>Your refunds</CardTitle>} text={`${book.refunds.length} on record`}>
        <div className="av-card__actions">
          <button onClick={() => setAsking(true)} style={btnPrimary}>Ask for a refund</button>
        </div>
        {book.refunds.length === 0 ? (
          <div style={{ fontSize: 'var(--text-sm)', color: 'var(--text-tertiary)', padding: '8px 0' }}>
            Nothing yet. If something never arrived, arrived broken or was charged twice, ask here and
            whoever sold it has two days to answer.
          </div>
        ) : (
          /* A table on desktop, stacked label/value cards below 768px. */
          <div className="av-table-wrap">
            <table role="table" className="av-table">
              <thead role="rowgroup">
                <tr role="row">
                  <th role="columnheader" scope="col">Refund</th>
                  <th role="columnheader" scope="col" className="av-num">Amount</th>
                  <th role="columnheader" scope="col">Status</th>
                </tr>
              </thead>
              <tbody role="rowgroup">
            {book.refunds.map((r) => {
              const spec = STATES[r.state]
              const clock = book.policy ? sla(r, book.policy, now) : null
              const own = ownership(r)
              /* statusTone reads `escalated` as red, which suits a console
                 alarm. Here it means the marketplace has taken the decision
                 over and the customer is still waiting, so it stays amber as it
                 always was. `approved` stays amber too: it is still waiting on
                 the payment run, and green would say the wait is over. */
              const tone = r.state === 'escalated' || r.state === 'approved' ? 'warning' : statusTone(r.state)
              return (
                <tr role="row" key={r.id}>
                  <td role="cell" data-label="Refund" className="av-table__main">
                    <div style={{ fontWeight: 700, fontSize: 'var(--text-sm)', marginBottom: '2px' }}>{r.item}</div>
                    <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', marginBottom: '4px' }}>
                      {r.id} · Order {r.order_ref} · {r.seller}
                    </div>
                    <div style={{ fontSize: 'var(--text-sm)', color: 'var(--text-secondary)' }}>
                      {REASONS[r.reason].label}
                    </div>
                    {/* Who is deciding and by when. It is the question a customer
                        is actually asking when they open this page — but only
                        while somebody is still deciding. An agreed refund is
                        waiting on the payment run, not on a person, and saying
                        "the seller is deciding this" underneath "Approved" is
                        the page contradicting itself. */}
                    {(r.state === 'requested' || r.state === 'escalated') && (
                      <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-secondary)', marginTop: '5px', lineHeight: 1.5 }}>
                        <strong>{own.owner === 'marketplace' ? 'The marketplace' : r.seller} is deciding this.</strong>
                        {clock && clock.level !== 'settled' ? ` ${clock.text}` : ''}
                      </div>
                    )}
                    {r.decision_note && (
                      <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', marginTop: '5px', lineHeight: 1.5 }}>
                        {r.decided_on ? `Decided ${r.decided_on} by ${r.decided_by} — ` : ''}{r.decision_note}
                      </div>
                    )}
                    {r.escalated_why && (
                      <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', marginTop: '5px', lineHeight: 1.5 }}>
                        Taken over by the marketplace: {r.escalated_why}
                      </div>
                    )}
                  </td>
                  <td role="cell" data-label="Amount" className="av-num">
                    <div style={{ fontWeight: 800, fontSize: 'var(--text-lg)' }}>
                      {fmtIn(Number(r.refunded ?? r.amount), r.currency)}
                    </div>
                    {r.state === 'partial' && (
                      <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>
                        of {fmtIn(Number(r.amount), r.currency)} asked for
                      </div>
                    )}
                  </td>
                  <td role="cell" data-label="Status">
                    <StatusBadge tone={tone}>{spec.label}</StatusBadge>
                  </td>
                </tr>
              )
            })}
              </tbody>
            </table>
          </div>
        )}
      </BentoCard>

      {book.policy && (
        <BentoCard className="av-card" headingLevel={2} title={<CardTitle icon={<Clock size={18} />}>What you are entitled to</CardTitle>} text="The rules everybody here plays by">
          <div style={{ display: 'flex', flexDirection: 'column', gap: '10px', fontSize: 'var(--text-sm)', lineHeight: 1.6 }}>
            <div>{book.policy.escalation_rule}</div>
            <div>{book.policy.store_credit}</div>
            {book.windows.length > 0 && (
              <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>
                {book.windows.map((w) => `${w.category_id}: ${w.days} days`).join(' · ')}
              </div>
            )}
          </div>
        </BentoCard>
      )}

      {asking && book.policy && (
        <AskForRefund policy={book.policy} thresholds={book.thresholds} onClose={() => setAsking(false)}
                      onDone={async () => { setAsking(false); await onChanged() }} showToast={showToast} />
      )}
    </div>
  )
}

interface RefundableOrder {
  order_ref: string; product_id: string; item: string; category_id: string | null
  partner_id: string | null; seller: string; first_party: boolean
  /* Carried from the order rather than from the shopper's current market: the
     refund is of that transaction, and the guard trigger refuses one raised in
     anything else. */
  customer: string; amount: number; currency: string; placed: string
}

/* Raising one. The order picker is the point: a refund against an order that
   does not exist is a support ticket, not a refund, and typing an order number
   by hand is how you get one. */
function AskForRefund({ policy, thresholds, onClose, onDone, showToast }: {
  policy: RefundPolicy
  thresholds: RefundThreshold[]
  onClose: () => void
  onDone: () => Promise<void>
  showToast: (m: string) => void
}) {
  const { fmtIn } = useMarket()
  const [orders, setOrders] = useState<RefundableOrder[] | null>(null)
  const [pick, setPick] = useState('')
  const [reason, setReason] = useState<RefundReason>('faulty')
  const [detail, setDetail] = useState('')
  const [evidence, setEvidence] = useState('')
  const [files, setFiles] = useState<File[]>([])
  const [err, setErr] = useState('')
  const [saving, setSaving] = useState(false)

  useEffect(() => {
    void (async () => {
      const ordersSrc = await piiSource('orders')
      const [oRes, iRes, pRes, existing] = await Promise.all([
        supabase.from(ordersSrc).select('id,order_ref,buyer_name,placed_date,total,currency'),
        supabase.from('order_items').select('order_id,product_id,product_name,price,quantity'),
        supabase.from('products').select('id,category_id,partner_id,seller'),
        supabase.from('refunds').select('order_ref,product_id'),
      ])
      const products = (pRes.data ?? []) as { id: string; category_id: string | null; partner_id: string | null; seller: string }[]
      const claimed = new Set(((existing.data ?? []) as { order_ref: string; product_id: string }[])
        .map((r) => `${r.order_ref}::${r.product_id}`))
      const rows: RefundableOrder[] = []
      for (const o of (oRes.data ?? []) as { id: string; order_ref: string; buyer_name: string; placed_date: string; total: number; currency: string }[]) {
        for (const i of (iRes.data ?? []) as { order_id: string; product_id: string; product_name: string; price: number; quantity: number }[]) {
          if (i.order_id !== o.id) continue
          if (claimed.has(`${o.order_ref}::${i.product_id}`)) continue
          const p = products.find((x) => x.id === i.product_id)
          rows.push({
            order_ref: o.order_ref, product_id: i.product_id, item: i.product_name,
            category_id: p?.category_id ?? null, partner_id: p?.partner_id ?? null,
            seller: p?.seller ?? 'Aventa Telecom', first_party: !p?.partner_id,
            customer: o.buyer_name, amount: Number(i.price) * Number(i.quantity),
            currency: o.currency, placed: o.placed_date,
          })
        }
      }
      setOrders(rows)
      if (rows.length > 0) setPick(`${rows[0].order_ref}::${rows[0].product_id}`)
    })()
  }, [])

  const chosen = orders?.find((o) => `${o.order_ref}::${o.product_id}` === pick) ?? null
  /* The threshold that applies to this order's money, quoted in it. */
  const auto = chosen
    ? autoApproves(reason, chosen.amount, policy,
        thresholdFor(thresholds, chosen.currency, policy),
        (n) => fmtIn(n, chosen.currency))
    : null

  return (
    <Dialog open title="Ask for a refund" onClose={onClose}>
      <div style={{ display: 'flex', flexDirection: 'column', gap: '16px' }}>
        {orders === null ? (
          <div style={{ fontSize: 'var(--text-sm)', color: 'var(--text-tertiary)' }}>Loading your orders…</div>
        ) : orders.length === 0 ? (
          <div style={{ fontSize: 'var(--text-sm)', color: 'var(--text-tertiary)', lineHeight: 1.6 }}>
            Every item on your orders already has a refund request against it. To raise a second one on the
            same item, contact support — a duplicate request would only sit behind the first.
          </div>
        ) : (
          <>
            <Field label="Which order" icon={<RotateCcw size={14} />}>
              <select style={inputStyle} value={pick} onChange={(e) => setPick(e.target.value)}>
                {orders.map((o) => (
                  <option key={`${o.order_ref}::${o.product_id}`} value={`${o.order_ref}::${o.product_id}`}>
                    {o.item} — {fmtIn(o.amount, o.currency)} · {o.order_ref} · {o.placed}
                  </option>
                ))}
              </select>
            </Field>

            <Field label="What went wrong" icon={<AlertCircle size={14} />}>
              <select style={inputStyle} value={reason} onChange={(e) => setReason(e.target.value as RefundReason)}>
                {REASON_LIST.map((x) => <option key={x.id} value={x.id}>{x.label}</option>)}
              </select>
            </Field>

            <Field label="In your own words" icon={<MessageSquare size={14} />}>
              <textarea style={{ ...inputStyle, minHeight: '80px', resize: 'vertical' }}
                        value={detail} onChange={(e) => setDetail(e.target.value)}
                        placeholder="A line or two on what happened. The seller reads this." />
            </Field>

            <Field label="Anything that backs it up" icon={<FileText size={14} />}>
              <input style={inputStyle} value={evidence} onChange={(e) => setEvidence(e.target.value)}
                     placeholder={REASONS[reason].evidence} />
            </Field>

            {/* The field above asks for a photograph and takes a sentence. This
                takes the photograph. Both are kept: the line says what the file
                is, and the seller deciding it gets to see the thing itself. */}
            <AttachmentPicker
              files={files}
              onChange={setFiles}
              disabled={saving}
              label="Attach the photo or document"
              onError={setErr}
            />

            {chosen && auto && (
              <div style={{
                fontSize: 'var(--text-xs)', lineHeight: 1.6, padding: '10px 12px',
                borderRadius: 'var(--radius)',
                background: auto.yes ? '#DCFCE7' : 'var(--bg-alt)',
                color: auto.yes ? 'var(--success)' : 'var(--text-secondary)',
              }}>
                {auto.yes
                  ? `This one is agreed on the spot — ${auto.because.charAt(0).toLowerCase()}${auto.because.slice(1)}`
                  : `${chosen.first_party ? 'The marketplace' : chosen.seller} has ${policy.seller_sla_hours} hours to answer. If none comes, the marketplace decides it — you do not have to chase anybody.`}
              </div>
            )}
            {err && <div style={{ fontSize: 'var(--text-sm)', color: 'var(--danger)', fontWeight: 600 }}>{err}</div>}
            <div style={{ display: 'flex', gap: '12px', justifyContent: 'flex-end' }}>
              <button onClick={onClose} style={btnSecondary}>Cancel</button>
              <button
                disabled={saving || !chosen}
                onClick={async () => {
                  if (!chosen) return
                  setSaving(true); setErr('')
                  const r = await requestRefund({ order: chosen, policy, thresholds, reason, detail, evidence })
                  if (!r.ok) { setSaving(false); setErr(r.reason); return }

                  /* The request first, then what backs it up — a file has
                     nothing to hang off until the refund has an id. A failed
                     upload does not unwind the request; it names the file so
                     it can be sent again. */
                  const failed: string[] = []
                  for (const f of files) {
                    const up = await attachRefundEvidence({ refundId: r.refund_id, file: f })
                    if (!up.ok) failed.push(f.name)
                  }
                  setSaving(false)
                  showToast(failed.length
                    ? `${r.note ?? 'Refund requested'} ${failed.length} file${failed.length === 1 ? '' : 's'} did not upload.`
                    : r.note ?? 'Refund requested')
                  await onDone()
                }}
                style={{ ...btnPrimary, opacity: saving || !chosen ? 0.5 : 1 }}
              >
                {saving ? 'Sending…' : 'Ask for it back'}
              </button>
            </div>
          </>
        )}
      </div>
    </Dialog>
  )
}

/* ============================== BILLS TAB ============================== */
function BillsTab({ bills, showToast }: { bills: ConsumerBill[]; showToast: (m: string) => void }) {
  const { fmtIn } = useMarket()
  const openBills = bills.filter((b) => b.status === 'open')

  /* These two used to be `reduce((a, b) => a + b.total, 0)`, which was right
     while every bill was in one currency and became wrong the moment they were
     not — it added rupees to dirhams and printed the result behind a dollar
     sign. Grouped instead, so a customer who has moved market sees each
     currency's total separately rather than a number that is not any of them. */
  /* Presented at the bill's own date. Converting last month's bill at today's
     rate would show a figure that was never charged and never quoted. */
  const billMoney = (b: ConsumerBill | undefined) =>
    b ? fmtIn(b.total, b.currency ?? 'USD', { asOf: b.fx_as_of ?? b.issued }) : '—'
  /**
   * A total per currency, each in its own money.
   *
   * Two things were wrong with the previous line, and the comment directly
   * above says both of them about the row below it.
   *
   * It converted. `fmtIn` restates a foreign figure in the account's currency
   * at a date, and with no date it uses today's — so Wanjiru Kamau's July
   * dollar bill appeared here as KSh 3,164.11 at the August rate while the
   * table two inches below printed KSh 3,145.74 at the bill's own. One bill,
   * two conversions, on one screen. A group total has no honest date to
   * convert at anyway: it spans several documents struck on different days.
   * So `bare` — each group in the currency it is actually owed in.
   *
   * And it joined the groups with a plus. `byCurrency` exists to stop
   * shillings being added to dollars, and then the join invited the reader to
   * do it by hand: "KSh 7,645.01 + $24.49" reads as one sum and is two debts.
   * `formatGroups` is the codebase's own answer and separates them.
   */
  const totalsFor = (rows: ConsumerBill[]) =>
    formatGroups(
      byCurrency(rows.map(b => money(b.total, b.currency ?? 'USD'))),
      (amount: number, currency: string) => fmtIn(amount, currency, { bare: true }),
    )

  const due = totalsFor(openBills)
  const paid = totalsFor(bills.filter((b) => b.status === 'paid'))
  const newest = bills[0]

  /* The template these bills are issued on, loaded once for the tab. Viewing
     and downloading are the same document, so they read the same record. */
  const [book, setBook] = useState<BillBook | null>(null)
  const [viewing, setViewing] = useState<ConsumerBill | null>(null)
  const billsPage = usePaging(bills, { initialSize: 5 })
  /* Keyed on the bill ids: each bill asks for its own advert (spec 20). */
  const billKey = bills.map(b => b.id).join(',')
  useEffect(() => { void loadBillBook(bills).then(setBook) }, [billKey]) // eslint-disable-line react-hooks/exhaustive-deps

  /* The statutory registration on the bill being read. Fetched per document
     rather than for the whole list: it is only ever shown on the one open in
     front of somebody, and in India it is the difference between a tax invoice
     and a piece of paper. */
  const [stamp, setStamp] = useState<Awaited<ReturnType<typeof loadClearanceFor>> | null>(null)
  useEffect(() => {
    if (!viewing) { setStamp(null); return }
    let live = true
    void loadClearanceFor('consumer_bill', viewing.id).then(r => { if (live) setStamp(r) })
    return () => { live = false }
  }, [viewing])

  const template = book ? templateForBill(book) : null
  const ids = book ? sectionIds(book, template) : []

  /* A PDF, on the template the operator assigned. It used to be a .txt, which
     is a document nobody can file, print or forward to their accounts
     department. The plain-text rendition is still there behind "Plain text"
     for anybody who wants to read it in a terminal or paste it into a ticket. */
  const downloadBill = (bill: ConsumerBill, as: 'pdf' | 'txt' = 'pdf') => {
    if (!book || !template) { showToast('The bill format is still loading — try again in a moment'); return }
    const facts = factsFor(bill, book)
    if (as === 'pdf') {
      saveBlob(billPdf(facts, template, ids, book.sections), pdfNameFor(facts))
      showToast(`${bill.id} downloaded as a PDF`)
      return
    }
    saveBlob(new Blob([asText(facts, template, ids, book.sections)], { type: 'text/plain' }), fileNameFor(bill))
    showToast(`${bill.id} downloaded as plain text`)
  }

  return (
    <div className="av-stack">
      <div className="av-stats">
        <StatBox icon={<FileText size={20} />} label="Outstanding" value={due} />
        <StatBox icon={<Clock size={20} />} label="Open bills" value={String(openBills.length)} />
        <StatBox icon={<Check size={20} />} label="Paid (last 6 mo)" value={paid} />
      </div>

      <BentoCard className="av-card" headingLevel={2} title={<CardTitle icon={<FileText size={18} />}>Bill history</CardTitle>} text={`${bills.length} bills on record`}>
        {/* A table on desktop, stacked label/value cards below 768px. */}
        <div className="av-table-wrap">
          <table role="table" className="av-table">
            <thead role="rowgroup">
              <tr role="row">
                <th role="columnheader" scope="col">Bill ID</th>
                <th role="columnheader" scope="col">Period</th>
                <th role="columnheader" scope="col">Issued</th>
                <th role="columnheader" scope="col">Due</th>
                <th role="columnheader" scope="col" className="av-num">Total</th>
                <th role="columnheader" scope="col">Status</th>
                <th role="columnheader" scope="col" className="av-num">Bill</th>
              </tr>
            </thead>
            <tbody role="rowgroup">
              {billsPage.rows.map((b) => (
                <tr role="row" key={b.id}>
                  <td role="cell" data-label="Bill ID">{b.id}</td>
                  <td role="cell" data-label="Period">{b.period}</td>
                  <td role="cell" data-label="Issued">{b.issued}</td>
                  <td role="cell" data-label="Due">{b.due}</td>
                  <td role="cell" data-label="Total" className="av-num" style={{ fontWeight: 700 }}>{billMoney(b)}</td>
                  <td role="cell" data-label="Status">
                    <StatusBadge tone={statusTone(b.status)}>{b.status}</StatusBadge>
                  </td>
                  <td role="cell" data-label="Bill" className="av-num">
                    <div style={{ display: 'inline-flex', flexWrap: 'wrap', gap: '6px' }}>
                      <button onClick={() => setViewing(b)} disabled={!book} aria-label={`View bill ${b.id}`} style={{
                        ...billBtn, opacity: book ? 1 : 0.5,
                      }}>
                        <Eye size={12} aria-hidden="true" /> View
                      </button>
                      <button onClick={() => downloadBill(b)} disabled={!book} aria-label={`PDF of bill ${b.id}`} style={{
                        ...billBtn, opacity: book ? 1 : 0.5,
                      }}>
                        <Download size={12} aria-hidden="true" /> PDF
                      </button>
                    </div>
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
        <div className="av-pager"><Pager page={billsPage} noun="bills" /></div>
        <div style={{ marginTop: '16px', fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>
          Your bill includes your Aventa mobile plan, all subscriptions, and any one-off purchases made during the billing period. The total shown is what was charged to your mobile account.
        </div>
      </BentoCard>

      {viewing && book && template && (
        <Dialog open title={`${template.doc_title} — ${viewing.period}`} onClose={() => setViewing(null)} wide>
          <BillDocument template={template} ids={ids} facts={factsFor(viewing, book)}
            sections={book.sections} clearance={stamp ?? undefined} />
          <div style={{ display: 'flex', justifyContent: 'flex-end', gap: '8px', marginTop: '20px' }}>
            <button onClick={() => setViewing(null)} style={billBtn}>Close</button>
            <button onClick={() => downloadBill(viewing, 'txt')} style={billBtn}>Plain text</button>
            <button onClick={() => downloadBill(viewing)} style={{ ...billBtn, borderColor: 'var(--brand-navy)', background: 'var(--brand-navy)', color: 'white' }}>
              <Download size={12} /> Download PDF
            </button>
          </div>
        </Dialog>
      )}
    </div>
  )
}

const billBtn: React.CSSProperties = {
  display: 'inline-flex', alignItems: 'center', justifyContent: 'center', gap: '4px',
  minHeight: '44px',
  padding: '4px 12px', borderRadius: 'var(--radius)',
  border: '1px solid var(--border-strong)', background: 'white',
  color: 'var(--text-secondary)', fontWeight: 600,
  fontSize: 'var(--text-xs)', cursor: 'pointer',
}

/* When a ticket was raised, from the column the table actually has.
   `ConsumerTicket.opened` was read here for a long time and is not a column, so
   every row on this list said "opened  ·" with a gap where the date goes. */
function openedOn(t: ConsumerTicket): string {
  const raw = t.opened_at ?? t.opened
  if (!raw) return 'recently'
  const d = new Date(raw)
  return Number.isNaN(d.getTime())
    ? raw
    : d.toLocaleDateString('en-GB', { day: '2-digit', month: 'short', year: 'numeric' })
}

/* ============================ SUPPORT TAB ============================ */
function SupportTab({ tickets: initialTickets, showToast }: { tickets: ConsumerTicket[]; showToast: (m: string) => void }) {
  const [tickets, setTickets] = useState<ConsumerTicket[]>(initialTickets)
  const [showNew, setShowNew] = useState(false)
  const [selectedTicket, setSelectedTicket] = useState<ConsumerTicket | null>(null)
  const [subject, setSubject] = useState('')
  const [category, setCategory] = useState('General')
  const [message, setMessage] = useState('')
  const [severity, setSeverity] = useState('P3')
  const [files, setFiles] = useState<File[]>([])
  const [submitting, setSubmitting] = useState(false)
  const ticketsPage = usePaging(tickets, { initialSize: 10 })
  /* Reply-by and resolve-by times from the SLA the desk works to (spec 24);
     none before the migration, and the list reads as it always did. */
  const [due, setDue] = useState<Record<string, RequesterSla>>({})
  useEffect(() => { void loadRequesterSla().then(setDue).catch(() => setDue({})) }, [])

  const createTicket = async () => {
    if (!subject || !message) { showToast('Subject and message are required'); return }
    setSubmitting(true)
    const id = 'TCK-' + Math.floor(59200 + Math.random() * 1000)
    const now = new Date().toLocaleDateString('en-GB', { day: '2-digit', month: 'short' }) + ' ' +
      new Date().toLocaleTimeString('en-GB', { hour: '2-digit', minute: '2-digit' })
    const newTicket: ConsumerTicket = {
      id, subject, category, severity, status: 'new', opened: 'Just now',
      opened_by: 'Priya Raman', channel: 'Self-care portal', owner: null,
      sla_mins: severity === 'P1' ? 240 : severity === 'P2' ? 480 : severity === 'P3' ? 1440 : 4320,
      resolution_mins: null, breached: false, escalated: false,
      messages: [{ who: 'Priya Raman', when: now, text: message }],
    }
    /* The shared queue speaks one vocabulary: `priority` rather than
       `severity`, `ref` rather than `order_ref`, and a persona on every row so
       the support desk can see a ticket a customer raised. `guard_ticket`
       overwrites the SLA fields from the policy, so what is sent here for them
       is a starting point rather than a promise. */
    const { data: session } = await supabase.auth.getUser()
    await supabase.from('support_tickets').insert({
      id, subject, category, priority: severity, status: 'new',
      persona: 'consumer', org: 'Consumer', opened_by: 'Priya Raman',
      channel: 'Self-care portal', owner: null,
      sla_mins: newTicket.sla_mins, breached: false, escalated: false,
      user_id: session.user?.id ?? null,
      messages: newTicket.messages,
    })

    /* The row first, then the files: an attachment is anchored to a ticket id,
       so there is nothing to hang one off until the insert has happened. A
       failed upload leaves the ticket standing and names the file — losing the
       ticket to save the photograph would be the worse trade. */
    const failed: string[] = []
    for (const f of files) {
      const up = await attachFile({ ticketId: id, file: f })
      if (!up.ok) failed.push(f.name)
    }

    setTickets((prev) => [newTicket, ...prev])
    setSubject(''); setMessage(''); setCategory('General'); setSeverity('P3'); setFiles([])
    setShowNew(false)
    setSubmitting(false)
    showToast(failed.length
      ? `Ticket ${id} created, but ${failed.length} file${failed.length === 1 ? '' : 's'} did not upload — reply on the ticket to send ${failed.length === 1 ? 'it' : 'them'} again.`
      : `Ticket ${id} created — we will respond within the SLA`)
  }

  /* 'resolved' is not done — it is the desk's answer waiting on this customer.
     Counting it as resolved was the screen agreeing on their behalf. */
  const openCount = tickets.filter((t) => t.status !== 'resolved' && t.status !== 'closed').length
  const awaitingCount = tickets.filter((t) => t.status === 'resolved').length
  const resolvedCount = tickets.filter((t) => t.status === 'closed').length

  return (
    <div className="av-stack">
      <div className="av-stats">
        <StatBox icon={<LifeBuoy size={20} />} label="Open tickets" value={String(openCount)} />
        <StatBox icon={<Check size={20} />} label="Waiting on you" value={String(awaitingCount)} />
        <StatBox icon={<Check size={20} />} label="Closed" value={String(resolvedCount)} />
        <StatBox icon={<MessageSquare size={20} />} label="Total" value={String(tickets.length)} />
      </div>

      <BentoCard className="av-card" headingLevel={2} title={<CardTitle icon={<LifeBuoy size={18} />}>Help & Support</CardTitle>} text="Track your support requests and raise a new one">
        {!showNew ? (
          <button onClick={() => setShowNew(true)} style={{
            display: 'inline-flex', alignItems: 'center', gap: '8px',
            minHeight: '44px', padding: '10px 20px', borderRadius: 'var(--radius)',
            border: '1px solid var(--brand-accent-dark)', background: 'white',
            color: 'var(--brand-accent-dark)', fontWeight: 600,
            fontSize: 'var(--text-sm)', cursor: 'pointer', marginBottom: '16px',
          }}>
            <Plus size={16} /> Raise a ticket
          </button>
        ) : (
          <div style={{
            display: 'flex', flexDirection: 'column', gap: '14px',
            padding: '20px', border: '1px solid var(--border)',
            borderRadius: 'var(--radius)', marginBottom: '16px',
          }}>
            <div style={{ fontWeight: 700, fontSize: 'var(--text-sm)' }}>New support ticket</div>
            <Field label="Subject" icon={<MessageSquare size={14} />}>
              <input style={inputStyle} value={subject} onChange={(e) => setSubject(e.target.value)} placeholder="Briefly describe the issue" />
            </Field>
            <div className="av-two">
              <Field label="Category" icon={<Info size={14} />}>
                <select style={inputStyle} value={category} onChange={(e) => setCategory(e.target.value)}>
                  <option>General</option><option>Delivery</option><option>Product</option>
                  <option>Technical</option><option>Billing</option><option>Account</option>
                </select>
              </Field>
              <Field label="Priority" icon={<AlertCircle size={14} />}>
                <select style={inputStyle} value={severity} onChange={(e) => setSeverity(e.target.value)}>
                  <option value="P1">P1 — Urgent</option>
                  <option value="P2">P2 — High</option>
                  <option value="P3">P3 — Normal</option>
                  <option value="P4">P4 — Low</option>
                </select>
              </Field>
            </div>
            <Field label="Message" icon={<MessageSquare size={14} />}>
              <textarea
                style={{ ...inputStyle, minHeight: '80px', resize: 'vertical' }}
                value={message} onChange={(e) => setMessage(e.target.value)}
                placeholder="Describe the issue in detail"
              />
            </Field>

            <AttachmentPicker
              files={files}
              onChange={setFiles}
              disabled={submitting}
              hint="A photo of the fault, a screenshot or a receipt. The first person to read this has only what you send."
              onError={reason => reason && showToast(reason)}
            />

            <div style={{ display: 'flex', gap: '12px', justifyContent: 'flex-end' }}>
              <button onClick={() => setShowNew(false)} style={btnSecondary}>Cancel</button>
              <button onClick={createTicket} disabled={submitting} style={btnPrimary}>
                {submitting ? 'Creating…' : 'Create ticket'}
              </button>
            </div>
          </div>
        )}

        {/* A table on desktop, stacked label/value cards below 768px. The
            subject is a real button, so a ticket opens from the keyboard too —
            the row used to be a clickable div that Tab never reached. A click
            anywhere on the row still opens it. */}
        <div className="av-table-wrap">
          <table role="table" className="av-table av-table--clickable">
            <thead role="rowgroup">
              <tr role="row">
                <th role="columnheader" scope="col">Ticket</th>
                <th role="columnheader" scope="col">Priority</th>
                <th role="columnheader" scope="col">Status</th>
              </tr>
            </thead>
            <tbody role="rowgroup">
              {ticketsPage.rows.map((t) => (
                <tr role="row" key={t.id} onClick={() => setSelectedTicket(t)}>
                  <td role="cell" data-label="Ticket" className="av-table__main">
                    <button type="button" className="av-linkbtn"
                      onClick={(e) => { e.stopPropagation(); setSelectedTicket(t) }}>
                      <span>{t.subject}</span>
                      <ChevronRight size={16} aria-hidden="true" />
                    </button>
                    <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>
                      {t.id} · {t.category} · opened {openedOn(t)} · {t.channel}
                    </div>
                    {t.status !== 'resolved' && t.status !== 'closed' && <TicketDueLines sla={due[t.id]} />}
                    {t.owner && (
                      <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>
                        Owner: {t.owner}
                      </div>
                    )}
                  </td>
                  <td role="cell" data-label="Priority">
                    <StatusBadge tone={statusTone(t.severity)} icon={null}>{t.severity}</StatusBadge>
                  </td>
                  <td role="cell" data-label="Status">
                    <TicketStatus status={t.status} resolvedLabel="confirm?" />
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
        <div className="av-pager"><Pager page={ticketsPage} noun="tickets" /></div>
      </BentoCard>

      {selectedTicket && (
        <TicketDetailModal ticket={selectedTicket} onClose={() => setSelectedTicket(null)} showToast={showToast} />
      )}
    </div>
  )
}

function TicketDetailModal({ ticket, onClose, showToast }: { ticket: ConsumerTicket; onClose: () => void; showToast: (m: string) => void }) {
  const [reply, setReply] = useState('')
  const [messages, setMessages] = useState<TicketMessage[]>(ticket.messages || [])
  const [sending, setSending] = useState(false)
  const [saying, setSaying] = useState(false)

  const sendReply = async () => {
    if (!reply.trim()) return
    setSending(true)
    const now = new Date().toLocaleDateString('en-GB', { day: '2-digit', month: 'short' }) + ' ' +
      new Date().toLocaleTimeString('en-GB', { hour: '2-digit', minute: '2-digit' })
    const newMsg: TicketMessage = { who: 'Priya Raman', when: now, text: reply }
    const updated = [...messages, newMsg]
    await supabase.from('support_tickets').update({
      messages: updated,
    }).eq('id', ticket.id)
    setMessages(updated)
    setReply('')
    setSending(false)
    showToast('Reply sent')
  }

  /* This customer's word, which is the only thing that closes the ticket. The
     trigger refuses it from anybody else, and records the name against it. */
  const agree = async () => {
    setSending(true)
    const res = await confirmResolved(ticket, ticket.opened_by)
    setSending(false)
    showToast(res.ok ? res.note ?? 'Closed' : res.reason)
    if (res.ok) onClose()
  }

  /* It was not fixed. Back to the desk with the reason on the thread, and the
     bounce counted — a ticket sent back twice was cleared, not answered. */
  const sendBack = async () => {
    if (!reply.trim()) return
    setSending(true)
    const res = await reopenTicket({ id: ticket.id, messages }, reply, ticket.opened_by)
    setSending(false)
    showToast(res.ok ? res.note ?? 'Reopened' : res.reason)
    if (res.ok) { setReply(''); setSaying(false); onClose() }
  }

  const due = ticket.confirm_due ? Date.parse(ticket.confirm_due) : NaN
  const consentText = Number.isNaN(due)
    ? 'Tell us whether this is fixed. Saying so closes it; saying it is not sends it back to the desk.'
    : due <= Date.now()
      ? 'The window to answer has run out, so this closes itself shortly. You can still say it is not fixed.'
      : `If we do not hear from you by ${new Date(due).toLocaleDateString('en-GB', { day: 'numeric', month: 'short' })} it closes on its own, counted as unanswered rather than as agreed.`

  return (
    /* The subject is part of the title, so the dialog is announced as the
       ticket it is rather than as a bare reference number. */
    <Dialog open onClose={onClose}
      title={<>{ticket.id}<span className="av-dialog-sub">{ticket.subject}</span></>}>
        <div style={{ display: 'flex', flexWrap: 'wrap', gap: '8px', marginBottom: '20px' }}>
          <TicketStatus status={ticket.status} resolvedLabel="waiting on you" />
          <StatusBadge tone={statusTone(ticket.severity)} icon={null}>{ticket.severity}</StatusBadge>
          <StatusBadge tone="neutral">{ticket.category}</StatusBadge>
        </div>

        <div style={{ display: 'flex', flexDirection: 'column', gap: '12px', marginBottom: '20px' }}>
          {messages.map((m, i) => {
            const isMe = m.who === 'Priya Raman'
            return (
              <div key={i} style={{
                display: 'flex', flexDirection: 'column',
                alignItems: isMe ? 'flex-end' : 'flex-start',
              }}>
                <div style={{
                  maxWidth: '80%', padding: '12px 16px',
                  borderRadius: 'var(--radius-lg)',
                  background: isMe ? 'var(--brand-accent-dark)' : 'var(--bg-alt)',
                  color: isMe ? 'white' : 'var(--text)',
                  fontSize: 'var(--text-sm)',
                }}>
                  {m.text}
                </div>
                <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', marginTop: '4px' }}>
                  {m.who} · {m.when}
                </div>
              </div>
            )
          })}
        </div>

        {ticket.resolution_note && (
          <div style={{
            padding: '12px 14px', borderRadius: 'var(--radius)', marginBottom: '16px',
            background: '#DCFCE7', fontSize: 'var(--text-sm)', lineHeight: 1.6,
          }}>
            <strong style={{ display: 'block', marginBottom: '2px' }}>What they say fixed it</strong>
            {ticket.resolution_note}
          </div>
        )}

        {/* The rung this screen never had. The desk has answered; nothing is
            over until this customer says whether that answer worked. */}
        {ticket.status === 'resolved' && (
          <div style={{ borderTop: '1px solid var(--border-light)', paddingTop: '16px' }}>
            <div style={{ fontSize: 'var(--text-sm)', fontWeight: 700, marginBottom: '4px' }}>
              Is this actually resolved?
            </div>
            <div style={{ fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)', lineHeight: 1.6, marginBottom: '12px' }}>
              {consentText}
            </div>
            {saying ? (
              <>
                <textarea
                  style={{ ...inputStyle, minHeight: '60px', resize: 'vertical', marginBottom: '12px' }}
                  value={reply} onChange={(e) => setReply(e.target.value)}
                  placeholder="What is still wrong? This goes back to the desk with the ticket."
                  aria-label="What is still wrong"
                />
                <div style={{ display: 'flex', gap: '10px', justifyContent: 'flex-end' }}>
                  <button onClick={() => setSaying(false)} style={btnSecondary}>Cancel</button>
                  <button onClick={sendBack} disabled={sending || !reply.trim()}
                          style={{ ...btnPrimary, background: 'var(--danger)' }}>
                    {sending ? 'Sending…' : 'Send it back'}
                  </button>
                </div>
              </>
            ) : (
              <div style={{ display: 'flex', gap: '10px', justifyContent: 'flex-end' }}>
                <button onClick={() => setSaying(true)} style={btnSecondary}>No, it is not fixed</button>
                <button onClick={agree} disabled={sending}
                        style={{ ...btnPrimary, background: 'var(--success)' }}>
                  {sending ? 'Saving…' : 'Yes, this is resolved'}
                </button>
              </div>
            )}
          </div>
        )}

        {ticket.status === 'closed' && (
          <div style={{ borderTop: '1px solid var(--border-light)', paddingTop: '16px', fontSize: 'var(--text-xs)', color: 'var(--text-tertiary)' }}>
            {ticket.closed_how === 'confirmed'
              ? `${ticket.confirmed_by ?? 'You'} confirmed this was resolved.`
              : ticket.closed_how === 'offline'
                ? `${ticket.confirmed_by} agreed this was resolved, recorded by the desk.`
                : 'Closed automatically — the window to answer ran out with no reply.'}
            {' '}Something still wrong? Raise a new ticket, so the dates on it are its own.
          </div>
        )}

        {ticket.status !== 'resolved' && ticket.status !== 'closed' && (
          <div style={{ borderTop: '1px solid var(--border-light)', paddingTop: '16px' }}>
            <textarea
              style={{ ...inputStyle, minHeight: '60px', resize: 'vertical', marginBottom: '12px' }}
              value={reply} onChange={(e) => setReply(e.target.value)}
              placeholder="Type a reply…"
              aria-label="Your reply"
            />
            <div style={{ display: 'flex', justifyContent: 'flex-end' }}>
              <button onClick={sendReply} disabled={sending || !reply.trim()} style={btnPrimary}>
                <Send size={14} style={{ display: 'inline', marginRight: '4px' }} />
                {sending ? 'Sending…' : 'Send reply'}
              </button>
            </div>
          </div>
        )}
    </Dialog>
  )
}

/* A ticket's status as a badge. `resolved` is the desk's answer waiting on
   this customer, not a finished ticket, so it is shown in the info tone with
   the screen's own words for it rather than statusTone's success. */
function TicketStatus({ status, resolvedLabel }: { status: string; resolvedLabel: string }) {
  if (status === 'resolved') return <StatusBadge tone="info">{resolvedLabel}</StatusBadge>
  // Escalated is still open with the desk, so it stays amber as it was, not statusTone's red.
  if (status === 'escalated') return <StatusBadge tone="warning">{status}</StatusBadge>
  return <StatusBadge tone={statusTone(status)}>{status}</StatusBadge>
}

/* ============================== SHARED UI ============================== */
/* Controls are 44px tall and edged in --border-strong (3:1 against white, WCAG
   1.4.11). The inputs no longer set `outline: none`: inline, it beat the global
   :focus-visible ring, so a keyboard user could not see which field they were
   in. */
const inputStyle: React.CSSProperties = {
  width: '100%',
  minHeight: '44px',
  padding: '10px 14px',
  borderRadius: 'var(--radius)',
  border: '1px solid var(--border-strong)',
  background: 'white',
  fontSize: 'var(--text-sm)',
  transition: 'border-color 200ms ease',
}

const btnPrimary: React.CSSProperties = {
  minHeight: '44px',
  padding: '10px 24px', borderRadius: 'var(--radius)', border: 'none',
  background: 'var(--brand-accent-dark)', color: 'white', fontWeight: 600,
  fontSize: 'var(--text-sm)', cursor: 'pointer',
  display: 'inline-flex', alignItems: 'center', justifyContent: 'center', gap: '6px',
}

const btnSecondary: React.CSSProperties = {
  minHeight: '44px',
  padding: '10px 24px', borderRadius: 'var(--radius)', border: '1px solid var(--border-strong)',
  background: 'white', color: 'var(--text-secondary)', fontWeight: 600,
  fontSize: 'var(--text-sm)', cursor: 'pointer',
  display: 'inline-flex', alignItems: 'center', justifyContent: 'center', gap: '6px',
}

const btnSmall: React.CSSProperties = {
  minHeight: '44px', minWidth: '44px',
  padding: '6px 12px', borderRadius: 'var(--radius)', border: '1px solid var(--border-strong)',
  background: 'white', color: 'var(--text-secondary)', fontWeight: 600,
  fontSize: 'var(--text-xs)', cursor: 'pointer',
  display: 'inline-flex', alignItems: 'center', justifyContent: 'center', gap: '4px',
}

/* Table header and cell styles live in account-view.css (.av-table) now, so
   the same cells can turn into stacked label/value rows on a phone. */

/* A card title with its icon beside it. The cards themselves are the shared
   BentoCard (an h2, since they sit directly under the page's h1); this is only
   what goes inside the heading. The icon is decorative — the words name the
   card. */
function CardTitle({ icon, children }: { icon: React.ReactNode; children: React.ReactNode }) {
  return (
    <>
      <span className="av-card__icon" aria-hidden="true">{icon}</span>
      <span>{children}</span>
    </>
  )
}

function Field({ label, icon, children }: { label: string; icon: React.ReactNode; children: React.ReactNode }) {
  const id = useId()
  /* The first form control among the children takes the id the label points at. */
  let tied = false
  const controls = Children.map(children, (child) => {
    if (!tied && isValidElement<{ id?: string }>(child) && typeof child.type === 'string' && /^(input|select|textarea)$/.test(child.type)) {
      tied = true
      return cloneElement(child, { id: child.props.id ?? id })
    }
    return child
  })
  const controlId = Children.toArray(children).map((c) => (isValidElement<{ id?: string }>(c) ? c.props.id : undefined)).find(Boolean) ?? id
  return (
    <div>
      <label htmlFor={controlId} style={{
        display: 'flex', alignItems: 'center', gap: '6px',
        fontSize: 'var(--text-sm)', fontWeight: 600, marginBottom: '6px',
        color: 'var(--text-secondary)',
      }}>
        <span aria-hidden="true" style={{ display: 'inline-flex' }}>{icon}</span> {label}
      </label>
      {controls}
    </div>
  )
}

function SummaryRow({ label, value }: { label: string; value: string }) {
  return (
    <div style={{
      display: 'flex', justifyContent: 'space-between', alignItems: 'center',
      padding: '10px 0', borderBottom: '1px solid var(--border-light)',
    }}>
      <span style={{ fontSize: 'var(--text-sm)', color: 'var(--text-secondary)' }}>{label}</span>
      <span style={{ fontWeight: 600, fontSize: 'var(--text-sm)' }}>{value}</span>
    </div>
  )
}

/**
 * A row on the security card.
 *
 * `action` is optional. A row with nothing to do shows no button rather than a
 * disabled one — offering "Change" on a password that does not exist invites
 * the question of what pressing it would have done.
 */
function SecurityRow({ icon, label, value, action, positive, onClick }: { icon: React.ReactNode; label: string; value: string; action?: string | null; positive?: boolean; onClick?: () => void }) {
  /* One row of the settings list. The action sits on the right at 44px and
     drops below the text on a phone (account-view.css); its hover is CSS now
     rather than two mouse handlers, so it also shows on keyboard focus. */
  return (
    <li className={positive ? 'av-setting av-setting--positive' : 'av-setting'}>
      <span className="av-setting__icon" aria-hidden="true">{icon}</span>
      <div className="av-setting__text">
        <div className="av-setting__label">{label}</div>
        <div className="av-setting__value">{value}</div>
      </div>
      {action && <button type="button" className="av-btn av-btn--secondary av-setting__action" onClick={onClick}
        aria-label={`${action}: ${label}`}>
        {action}
      </button>}
    </li>
  )
}

function StatBox({ icon, label, value }: { icon: React.ReactNode; label: string; value: string }) {
  return (
    /* A white card like the others on the page (account-view.css), so the
       figures sit on the same surface as the table they summarise. */
    <div className="av-stat">
      <div className="av-stat__head">
        <span className="av-stat__icon" aria-hidden="true">{icon}</span>
        <span className="av-stat__label">{label}</span>
      </div>
      <div className="av-stat__value">{value}</div>
    </div>
  )
}

/* The wallet, on the customer's own side. Payment methods come with it so the
   closing copy can name the card the money would actually go back to rather
   than saying "your default payment method" and hoping there is one. */
function WalletTab() {
  const [cards, setCards] = useState<ConsumerPaymentMethod[]>([])

  useEffect(() => {
    void piiSource('consumer_payment_methods')
      .then(src => supabase.from(src).select('*').order('is_primary', { ascending: false }))
      .then(({ data }) => { if (data) setCards(data as ConsumerPaymentMethod[]) })
  }, [])

  /* Passed whole rather than trimmed to a label: the top-up needs the kind and
     the expiry too, so it can offer a saved card for a card payment and leave
     out one that has expired. */
  return <WalletCard paymentMethods={cards} />
}
