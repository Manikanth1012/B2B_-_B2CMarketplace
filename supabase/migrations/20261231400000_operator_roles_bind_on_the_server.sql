/*
 * Operator roles bind on the server (spec 38 part 5, security hardening).
 *
 * Spec: docs/superpowers/specs/2026-12-29-security-hardening-design.md,
 * section 7 and "Part 5" under "Migration". Finding SEC-10 of
 * docs/security/2026-12-29-security-assessment.md.
 *
 * 20261231400000 (the spec names 20261229500000; this file must sort after
 * the applied parts 4, 6 and 8, the last of which is 20261231300000). It
 * needs part 1 (has_capability, the default privileges) and part 6
 * (server_actor, the latest run_settlements).
 *
 *   1. operator_write_capability: one row per table an operator writes
 *      under a policy, naming the capability and the level the write needs
 *      (or `waived`, with its reason). RLS on, read by operators, written by
 *      nobody through the API.
 *   2. Every operator INSERT, UPDATE, DELETE and ALL policy on a mapped table
 *      is recreated, read from pg_policy at apply time, with its other
 *      conditions as they were and
 *        ((select current_persona()) is distinct from 'operator'
 *          or (select has_capability('<capability>', '<level>')))
 *      added to USING and WITH CHECK. For a policy that only an operator
 *      passes this is `and has_capability(...)`; written this way a policy
 *      that also admits a seller or a buyer keeps admitting them.
 *        - An ALL policy becomes four: the SELECT part keeps the policy's
 *          name, roles and USING exactly (reads do not change), and
 *          <name>_insert, <name>_update and <name>_delete carry the gate.
 *        - A write policy that applied to PUBLIC or anon is recreated for
 *          authenticated: has_capability is not executable by anon (part 1),
 *          and anon was never an operator. Only a policy whose condition is
 *          the operator test alone is narrowed this way; any other raises.
 *   3. Definer functions (latest copies, only these changes):
 *        - financing_is_operator(): has_capability('integrations', 'full');
 *        - tax_authority_writer(): the scheduler, the service role, or
 *          has_capability('tax', 'full');
 *        - run_settlements: the scheduler or settlement at full.
 *   4. Self-check, rolled back with ZZ999: every operator write policy on a
 *      mapped table carries has_capability; none is left on a table outside
 *      the map; reads are as they were; "Read-Only Analyst" is refused a
 *      write that "Operator Admin" makes; a shopper and anon are refused.
 *
 * Mapped: 179 tables (all at full). Unmapped and waived: none. Every operator
 * write policy the migrations create was found offline and mapped; one found
 * live that is not in the map stops the migration (self-check 2), so none is
 * left silent.
 *
 * Not changed: SELECT policies (spec 25's job); policies of sellers, buyers
 * and shoppers; definer functions other than the three above (they run as
 * their owner; those that check only the persona are listed in the spec's
 * Part 5 entry); guard_operator_user_write and guard_operator_role_write.
 *
 * Idempotent (a policy that already carries has_capability is left alone),
 * one transaction, self-check last.
 */

begin;

/* ===================================================== 0. preflight === */

do $$
<<pre>>
begin
  if to_regprocedure('public.has_capability(text,text)') is null
     or to_regprocedure('public.require_capability(text,text)') is null then
    raise exception 'Spec 38 part 5: apply 20261229100000 (spec 38 part 1, has_capability) first.';
  end if;
  if to_regprocedure('public.server_actor(text)') is null
     or to_regprocedure('public.run_settlements(date,text,text,text)') is null
     or to_regprocedure('public.run_settlements_core(date,text,text,text)') is null then
    raise exception 'Spec 38 part 5: apply 20261231200000 (spec 38 part 6, the audit log is written by the server) first.';
  end if;
  if to_regprocedure('public.financing_is_operator()') is null then
    raise exception 'Spec 38 part 5: apply 20261220200000 (device financing) first.';
  end if;
  if to_regprocedure('public.tax_authority_writer()') is null then
    raise exception 'Spec 38 part 5: apply 20261214300000 (tax authorities) first.';
  end if;
  if to_regclass('public.operator_capabilities') is null or to_regclass('public.operator_roles') is null then
    raise exception 'Spec 38 part 5: apply 20260806160000 (the console knows its own capabilities) first.';
  end if;
  if to_regprocedure('public.is_scheduler()') is null then
    raise exception 'Spec 38 part 5: apply 20261112600000 (is_scheduler) first.';
  end if;
  if not exists (select 1 from public.operator_roles r where r.name = 'Operator Admin')
     or not exists (select 1 from public.operator_roles r where r.name = 'Read-Only Analyst') then
    raise notice 'Spec 38 part 5: the seeded roles "Operator Admin" and "Read-Only Analyst" are not both there; the self-check will skip the role cases.';
  end if;
end pre $$;

/* ============================================ 1. the map, and its rows === */

/* One row per table. `capability` names an operator_capabilities row and is
   null only on a waived row, which says why in `reason`. */
create table if not exists public.operator_write_capability (
  table_name text primary key,
  capability text references public.operator_capabilities(id),
  level      text not null default 'full' check (level in ('read', 'scoped', 'full')),
  waived     boolean not null default false,
  reason     text not null check (length(trim(reason)) > 0),
  added_at   timestamptz not null default now(),
  constraint operator_write_capability_waived_or_mapped
    check ((waived and capability is null) or (not waived and capability is not null))
);

comment on table public.operator_write_capability is
  'Spec 38 part 5: the capability (and level) an operator''s role needs to write each table under a policy, or a waiver with its reason.';

alter table public.operator_write_capability enable row level security;
revoke all on table public.operator_write_capability from public, anon, authenticated;
grant select on table public.operator_write_capability to authenticated, service_role;

drop policy if exists operator_reads_write_capability on public.operator_write_capability;
create policy operator_reads_write_capability on public.operator_write_capability
  for select to authenticated using ((select public.current_persona()) = 'operator');

insert into public.operator_write_capability (table_name, capability, level, waived, reason) values
  ('note_reason', 'settlement', 'full', false, 'Money: statements, payout runs, notes and the seller-side terms behind them.'),
  ('partner_bank', 'settlement', 'full', false, 'Money: statements, payout runs, notes and the seller-side terms behind them.'),
  ('partner_charge', 'settlement', 'full', false, 'Money: statements, payout runs, notes and the seller-side terms behind them.'),
  ('partner_charge_recovery', 'settlement', 'full', false, 'Money: statements, payout runs, notes and the seller-side terms behind them.'),
  ('partner_disputes', 'settlement', 'full', false, 'Money: statements, payout runs, notes and the seller-side terms behind them.'),
  ('partner_purchase', 'settlement', 'full', false, 'Money: statements, payout runs, notes and the seller-side terms behind them.'),
  ('partner_reserve_tranche', 'settlement', 'full', false, 'Money: statements, payout runs, notes and the seller-side terms behind them.'),
  ('partner_security', 'settlement', 'full', false, 'Money: statements, payout runs, notes and the seller-side terms behind them.'),
  ('partner_settlement_terms', 'settlement', 'full', false, 'Money: statements, payout runs, notes and the seller-side terms behind them.'),
  ('settlement_lines', 'settlement', 'full', false, 'Money: statements, payout runs, notes and the seller-side terms behind them.'),
  ('settlement_note', 'settlement', 'full', false, 'Money: statements, payout runs, notes and the seller-side terms behind them.'),
  ('settlement_run', 'settlement', 'full', false, 'Money: statements, payout runs, notes and the seller-side terms behind them.'),
  ('settlement_statements', 'settlement', 'full', false, 'Money: statements, payout runs, notes and the seller-side terms behind them.'),
  ('credit_assessment', 'billing', 'full', false, 'Money: customer invoices, refunds, credits, disputes and what a customer is charged.'),
  ('disputes', 'billing', 'full', false, 'Money: customer invoices, refunds, credits, disputes and what a customer is charged.'),
  ('enterprise_billing', 'billing', 'full', false, 'Money: customer invoices, refunds, credits, disputes and what a customer is charged.'),
  ('enterprise_contract', 'billing', 'full', false, 'Money: customer invoices, refunds, credits, disputes and what a customer is charged.'),
  ('enterprise_contract_amendment', 'billing', 'full', false, 'Money: customer invoices, refunds, credits, disputes and what a customer is charged.'),
  ('enterprise_invoice_lines', 'billing', 'full', false, 'Money: customer invoices, refunds, credits, disputes and what a customer is charged.'),
  ('enterprise_invoices', 'billing', 'full', false, 'Money: customer invoices, refunds, credits, disputes and what a customer is charged.'),
  ('enterprise_subscriptions', 'billing', 'full', false, 'Money: customer invoices, refunds, credits, disputes and what a customer is charged.'),
  ('invoice_sections', 'billing', 'full', false, 'Money: customer invoices, refunds, credits, disputes and what a customer is charged.'),
  ('invoice_template_assignments', 'billing', 'full', false, 'Money: customer invoices, refunds, credits, disputes and what a customer is charged.'),
  ('invoice_template_sections', 'billing', 'full', false, 'Money: customer invoices, refunds, credits, disputes and what a customer is charged.'),
  ('invoice_templates', 'billing', 'full', false, 'Money: customer invoices, refunds, credits, disputes and what a customer is charged.'),
  ('payment_method_markets', 'billing', 'full', false, 'Money: customer invoices, refunds, credits, disputes and what a customer is charged.'),
  ('payment_methods', 'billing', 'full', false, 'Money: customer invoices, refunds, credits, disputes and what a customer is charged.'),
  ('refund_policy', 'billing', 'full', false, 'Money: customer invoices, refunds, credits, disputes and what a customer is charged.'),
  ('refund_windows', 'billing', 'full', false, 'Money: customer invoices, refunds, credits, disputes and what a customer is charged.'),
  ('refunds', 'billing', 'full', false, 'Money: customer invoices, refunds, credits, disputes and what a customer is charged.'),
  ('subscription_charge', 'billing', 'full', false, 'Money: customer invoices, refunds, credits, disputes and what a customer is charged.'),
  ('wallet_limits', 'billing', 'full', false, 'Money: customer invoices, refunds, credits, disputes and what a customer is charged.'),
  ('fx_rates', 'ledger', 'full', false, 'Money: the general ledger, its periods and the rates it books at.'),
  ('gl_accounts', 'ledger', 'full', false, 'Money: the general ledger, its periods and the rates it books at.'),
  ('gl_charges', 'ledger', 'full', false, 'Money: the general ledger, its periods and the rates it books at.'),
  ('gl_mapping', 'ledger', 'full', false, 'Money: the general ledger, its periods and the rates it books at.'),
  ('gl_periods', 'ledger', 'full', false, 'Money: the general ledger, its periods and the rates it books at.'),
  ('gl_postings', 'ledger', 'full', false, 'Money: the general ledger, its periods and the rates it books at.'),
  ('einvoice_clearance', 'tax', 'full', false, 'Money: tax clearance and withholding.'),
  ('withholding_certificate', 'tax', 'full', false, 'Money: tax clearance and withholding.'),
  ('withholding_rule', 'tax', 'full', false, 'Money: tax clearance and withholding.'),
  ('currencies', 'mor', 'full', false, 'Which entity contracts with the buyer in each market, in which money.'),
  ('invoice_issuer', 'mor', 'full', false, 'Which entity contracts with the buyer in each market, in which money.'),
  ('market_currencies', 'mor', 'full', false, 'Which entity contracts with the buyer in each market, in which money.'),
  ('markets', 'mor', 'full', false, 'Which entity contracts with the buyer in each market, in which money.'),
  ('dunning_ladders', 'dunning', 'full', false, 'Money: what happens, and when, to an unpaid bill.'),
  ('dunning_steps', 'dunning', 'full', false, 'Money: what happens, and when, to an unpaid bill.'),
  ('operator_dunning_cases', 'dunning', 'full', false, 'Money: what happens, and when, to an unpaid bill.'),
  ('account_preferences', 'catalogue', 'full', false, 'Catalogue and pricing: products, prices, bundles and account price books.'),
  ('account_prices', 'catalogue', 'full', false, 'Catalogue and pricing: products, prices, bundles and account price books.'),
  ('basket_settings', 'catalogue', 'full', false, 'Catalogue and pricing: products, prices, bundles and account price books.'),
  ('bundle_options', 'catalogue', 'full', false, 'Catalogue and pricing: products, prices, bundles and account price books.'),
  ('bundle_rules', 'catalogue', 'full', false, 'Catalogue and pricing: products, prices, bundles and account price books.'),
  ('bundle_selections', 'catalogue', 'full', false, 'Catalogue and pricing: products, prices, bundles and account price books.'),
  ('bundle_slots', 'catalogue', 'full', false, 'Catalogue and pricing: products, prices, bundles and account price books.'),
  ('bundle_templates', 'catalogue', 'full', false, 'Catalogue and pricing: products, prices, bundles and account price books.'),
  ('categories', 'catalogue', 'full', false, 'Catalogue and pricing: products, prices, bundles and account price books.'),
  ('enterprise_buying_rules', 'catalogue', 'full', false, 'Catalogue and pricing: products, prices, bundles and account price books.'),
  ('product_components', 'catalogue', 'full', false, 'Catalogue and pricing: products, prices, bundles and account price books.'),
  ('product_copy', 'catalogue', 'full', false, 'Catalogue and pricing: products, prices, bundles and account price books.'),
  ('product_markets', 'catalogue', 'full', false, 'Catalogue and pricing: products, prices, bundles and account price books.'),
  ('product_media', 'catalogue', 'full', false, 'Catalogue and pricing: products, prices, bundles and account price books.'),
  ('product_prices', 'catalogue', 'full', false, 'Catalogue and pricing: products, prices, bundles and account price books.'),
  ('product_reviews', 'catalogue', 'full', false, 'Catalogue and pricing: products, prices, bundles and account price books.'),
  ('product_rules', 'catalogue', 'full', false, 'Catalogue and pricing: products, prices, bundles and account price books.'),
  ('product_telco_components', 'catalogue', 'full', false, 'Catalogue and pricing: products, prices, bundles and account price books.'),
  ('product_versions', 'catalogue', 'full', false, 'Catalogue and pricing: products, prices, bundles and account price books.'),
  ('products', 'catalogue', 'full', false, 'Catalogue and pricing: products, prices, bundles and account price books.'),
  ('telco_catalogue', 'catalogue', 'full', false, 'Catalogue and pricing: products, prices, bundles and account price books.'),
  ('category_policy', 'listings', 'full', false, 'Catalogue: the listing review queue and the shelf rules a listing must meet.'),
  ('category_policy_rules', 'listings', 'full', false, 'Catalogue: the listing review queue and the shelf rules a listing must meet.'),
  ('listing_queries', 'listings', 'full', false, 'Catalogue: the listing review queue and the shelf rules a listing must meet.'),
  ('operator_listings', 'listings', 'full', false, 'Catalogue: the listing review queue and the shelf rules a listing must meet.'),
  ('policy_rules', 'listings', 'full', false, 'Catalogue: the listing review queue and the shelf rules a listing must meet.'),
  ('enterprise_redemptions', 'promotions', 'full', false, 'Offers, rewards and campaign rules.'),
  ('enterprise_reward_policy', 'promotions', 'full', false, 'Offers, rewards and campaign rules.'),
  ('loyalty_earn_rules', 'promotions', 'full', false, 'Offers, rewards and campaign rules.'),
  ('loyalty_point_rates', 'promotions', 'full', false, 'Offers, rewards and campaign rules.'),
  ('loyalty_programme', 'promotions', 'full', false, 'Offers, rewards and campaign rules.'),
  ('loyalty_redeem_options', 'promotions', 'full', false, 'Offers, rewards and campaign rules.'),
  ('loyalty_tier_thresholds', 'promotions', 'full', false, 'Offers, rewards and campaign rules.'),
  ('loyalty_tiers', 'promotions', 'full', false, 'Offers, rewards and campaign rules.'),
  ('operator_promotions', 'promotions', 'full', false, 'Offers, rewards and campaign rules.'),
  ('banner_slots', 'banners', 'full', false, 'What the storefront and bills advertise.'),
  ('bill_adverts', 'banners', 'full', false, 'What the storefront and bills advertise.'),
  ('operator_banners', 'banners', 'full', false, 'What the storefront and bills advertise.'),
  ('esim_profile', 'inventory', 'full', false, 'Stock, serials, numbers and SIM profiles.'),
  ('number_range', 'inventory', 'full', false, 'Stock, serials, numbers and SIM profiles.'),
  ('number_resource', 'inventory', 'full', false, 'Stock, serials, numbers and SIM profiles.'),
  ('operator_inventory', 'inventory', 'full', false, 'Stock, serials, numbers and SIM profiles.'),
  ('resource_system', 'inventory', 'full', false, 'Stock, serials, numbers and SIM profiles.'),
  ('stock_unit', 'inventory', 'full', false, 'Stock, serials, numbers and SIM profiles.'),
  ('stock_unit_event', 'inventory', 'full', false, 'Stock, serials, numbers and SIM profiles.'),
  ('stock_watch', 'inventory', 'full', false, 'Stock, serials, numbers and SIM profiles.'),
  ('operator_warehouses', 'warehouses', 'full', false, 'Fulfilment locations.'),
  ('enterprise_accounts', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('enterprise_approval_policy', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('enterprise_cost_centres', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('enterprise_onboarding', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('enterprise_unit_rules', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('enterprise_units', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('onboarding_documents', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('onboarding_followups', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('onboarding_gates', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('onboarding_requirement_documents', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('onboarding_requirement_sets', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('onboarding_requirement_steps', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('onboarding_requirement_templates', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('onboarding_requirement_versions', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('onboarding_submissions', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('onboarding_tasks', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('partner_application_answers', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('partner_application_documents', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('partner_application_fields', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('partner_applications', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('partner_categories', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('partner_contacts', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('partner_golive', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('partner_lifecycle_events', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('partner_markets', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('partner_tiers', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('partners', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('consumer_documents', 'compliance', 'full', false, 'Evidence and identity documents.'),
  ('partner_category_evidence', 'compliance', 'full', false, 'Evidence and identity documents.'),
  ('content_feedback', 'support', 'full', false, 'The service desk: orders moved along on request, enquiries, the knowledge base and feedback (there is no orders capability).'),
  ('enquiries', 'support', 'full', false, 'The service desk: orders moved along on request, enquiries, the knowledge base and feedback (there is no orders capability).'),
  ('enquiry_lines', 'support', 'full', false, 'The service desk: orders moved along on request, enquiries, the knowledge base and feedback (there is no orders capability).'),
  ('enquiry_messages', 'support', 'full', false, 'The service desk: orders moved along on request, enquiries, the knowledge base and feedback (there is no orders capability).'),
  ('enquiry_slots', 'support', 'full', false, 'The service desk: orders moved along on request, enquiries, the knowledge base and feedback (there is no orders capability).'),
  ('enterprise_requisition_lines', 'support', 'full', false, 'The service desk: orders moved along on request, enquiries, the knowledge base and feedback (there is no orders capability).'),
  ('enterprise_requisitions', 'support', 'full', false, 'The service desk: orders moved along on request, enquiries, the knowledge base and feedback (there is no orders capability).'),
  ('kb_articles', 'support', 'full', false, 'The service desk: orders moved along on request, enquiries, the knowledge base and feedback (there is no orders capability).'),
  ('kb_assets', 'support', 'full', false, 'The service desk: orders moved along on request, enquiries, the knowledge base and feedback (there is no orders capability).'),
  ('kb_faqs', 'support', 'full', false, 'The service desk: orders moved along on request, enquiries, the knowledge base and feedback (there is no orders capability).'),
  ('kb_tours', 'support', 'full', false, 'The service desk: orders moved along on request, enquiries, the knowledge base and feedback (there is no orders capability).'),
  ('notification_preferences', 'support', 'full', false, 'The service desk: orders moved along on request, enquiries, the knowledge base and feedback (there is no orders capability).'),
  ('order_part', 'support', 'full', false, 'The service desk: orders moved along on request, enquiries, the knowledge base and feedback (there is no orders capability).'),
  ('orders', 'support', 'full', false, 'The service desk: orders moved along on request, enquiries, the knowledge base and feedback (there is no orders capability).'),
  ('partner_messages', 'support', 'full', false, 'The service desk: orders moved along on request, enquiries, the knowledge base and feedback (there is no orders capability).'),
  ('operator_tickets', 'tickets', 'full', false, 'Replying to, reassigning and closing tickets.'),
  ('support_attachments', 'tickets', 'full', false, 'Replying to, reassigning and closing tickets.'),
  ('support_tickets', 'tickets', 'full', false, 'Replying to, reassigning and closing tickets.'),
  ('notification_rule_steps', 'routing', 'full', false, 'Who is told, and when: the notification rules and their steps.'),
  ('notification_rules', 'routing', 'full', false, 'Who is told, and when: the notification rules and their steps.'),
  ('channel_integration', 'integrations', 'full', false, 'Credentials and integrations: delivery channels, order managers and notification plumbing.'),
  ('channel_rate', 'integrations', 'full', false, 'Credentials and integrations: delivery channels, order managers and notification plumbing.'),
  ('channel_rule', 'integrations', 'full', false, 'Credentials and integrations: delivery channels, order managers and notification plumbing.'),
  ('channel_test', 'integrations', 'full', false, 'Credentials and integrations: delivery channels, order managers and notification plumbing.'),
  ('com_event', 'integrations', 'full', false, 'Credentials and integrations: delivery channels, order managers and notification plumbing.'),
  ('com_mapping', 'integrations', 'full', false, 'Credentials and integrations: delivery channels, order managers and notification plumbing.'),
  ('com_order', 'integrations', 'full', false, 'Credentials and integrations: delivery channels, order managers and notification plumbing.'),
  ('com_system', 'integrations', 'full', false, 'Credentials and integrations: delivery channels, order managers and notification plumbing.'),
  ('notification_events', 'integrations', 'full', false, 'Credentials and integrations: delivery channels, order managers and notification plumbing.'),
  ('notification_kinds', 'integrations', 'full', false, 'Credentials and integrations: delivery channels, order managers and notification plumbing.'),
  ('notification_step_templates', 'integrations', 'full', false, 'Credentials and integrations: delivery channels, order managers and notification plumbing.'),
  ('notification_templates', 'integrations', 'full', false, 'Credentials and integrations: delivery channels, order managers and notification plumbing.'),
  ('operator_channels', 'integrations', 'full', false, 'Credentials and integrations: delivery channels, order managers and notification plumbing.'),
  ('api_applications', 'developer_portal', 'full', false, 'Credentials and integrations: API applications, keys, specs, webhooks and the sandbox.'),
  ('api_call_log', 'developer_portal', 'full', false, 'Credentials and integrations: API applications, keys, specs, webhooks and the sandbox.'),
  ('api_credentials', 'developer_portal', 'full', false, 'Credentials and integrations: API applications, keys, specs, webhooks and the sandbox.'),
  ('api_endpoints', 'developer_portal', 'full', false, 'Credentials and integrations: API applications, keys, specs, webhooks and the sandbox.'),
  ('api_specs', 'developer_portal', 'full', false, 'Credentials and integrations: API applications, keys, specs, webhooks and the sandbox.'),
  ('api_versions', 'developer_portal', 'full', false, 'Credentials and integrations: API applications, keys, specs, webhooks and the sandbox.'),
  ('endpoint_test_calls', 'developer_portal', 'full', false, 'Credentials and integrations: API applications, keys, specs, webhooks and the sandbox.'),
  ('event_deliveries', 'developer_portal', 'full', false, 'Credentials and integrations: API applications, keys, specs, webhooks and the sandbox.'),
  ('event_topics', 'developer_portal', 'full', false, 'Credentials and integrations: API applications, keys, specs, webhooks and the sandbox.'),
  ('operator_api_subscriptions', 'developer_portal', 'full', false, 'Credentials and integrations: API applications, keys, specs, webhooks and the sandbox.'),
  ('operator_apis', 'developer_portal', 'full', false, 'Credentials and integrations: API applications, keys, specs, webhooks and the sandbox.'),
  ('partner_endpoints', 'developer_portal', 'full', false, 'Credentials and integrations: API applications, keys, specs, webhooks and the sandbox.'),
  ('sandbox_runs', 'developer_portal', 'full', false, 'Credentials and integrations: API applications, keys, specs, webhooks and the sandbox.'),
  ('enterprise_users', 'access', 'full', false, 'User administration: who holds which login (guard_operator_user_write already requires it for operators).'),
  ('operator_users', 'access', 'full', false, 'User administration: who holds which login (guard_operator_user_write already requires it for operators).'),
  ('partner_users', 'access', 'full', false, 'User administration: who holds which login (guard_operator_user_write already requires it for operators).'),
  ('enterprise_roles', 'roles', 'full', false, 'User administration: roles themselves (guard_operator_role_write already requires it for operator roles).'),
  ('operator_roles', 'roles', 'full', false, 'User administration: roles themselves (guard_operator_role_write already requires it for operator roles).'),
  ('enterprise_sessions', 'sessions', 'full', false, 'User administration: sessions.'),
  ('operator_monthly', 'reports', 'full', false, 'Dashboard figures and rollups (seeded; no screen writes them).'),
  ('operator_profile', 'reports', 'full', false, 'Dashboard figures and rollups (seeded; no screen writes them).'),
  ('operator_vertical_stats', 'reports', 'full', false, 'Dashboard figures and rollups (seeded; no screen writes them).')

on conflict (table_name) do update
   set capability = excluded.capability, level = excluded.level,
       waived = excluded.waived, reason = excluded.reason;

/* ======================================= 2. what an operator policy is === */

/* True when a policy expression, as pg_get_expr prints it, lets an operator
   through: the persona test (=, IN, coalesce, a scalar subquery) or one of
   the operator helpers. `is distinct from 'operator'` is not a match. */
create or replace function public.policy_lets_operator(p_expr text)
returns boolean language sql immutable set search_path = public as $fn$
  select coalesce(p_expr, '') ~* $re$current_persona\(\)(\s+AS\s+current_persona\)|\s*,\s*''::text\))?\s*=\s*(ANY\s*\(\s*ARRAY\[[^]]*)?'operator'$re$
      or coalesce(p_expr, '') ~* $re$'operator'(::text)?\s*=\s*(\(\s*SELECT\s+)?(public\.)?current_persona\(\)$re$
      or coalesce(p_expr, '') ~* $re$(financing_is_operator|notify_is_operator|tax_authority_writer|operator_can|operator_capability_level|current_operator_role_id)\s*\($re$
$fn$;

comment on function public.policy_lets_operator(text) is
  'Spec 38 part 5: true when a policy expression (pg_get_expr text) admits an operator. Used by the policy rewrite and its self-check.';

revoke all on function public.policy_lets_operator(text) from public, anon, authenticated; -- internal: no client role

/* ============================== 3. the operator write policies, gated === */

do $$
<<rw>>
declare
  r        record;
  v_roles  text[];
  v_role_list text;
  v_gate   text;
  v_perm   text;
  v_chk    text;
  v_pure   text;
  v_name   text;
  v_n      integer := 0;
  v_split  text[] := '{}';
  v_reads  text;
begin
  /* What every read looks like before: the SELECT policies, and the read
     half of each ALL policy about to be split. Compared by the self-check. */
  select md5(coalesce(string_agg(x.line, E'\n' order by x.line), ''))
    into v_reads
    from (select c.relname || '.' || p.polname || '|' || p.polpermissive::text || '|'
                 || array_to_string(array(select case when o = 0 then 'public' else o::regrole::text end
                                            from unnest(p.polroles) o order by 1), ',')
                 || '|' || pg_get_expr(p.polqual, p.polrelid) as line
            from pg_policy p
            join pg_class c on c.oid = p.polrelid
            join pg_namespace n on n.oid = c.relnamespace
           where n.nspname = 'public'
             and p.polqual is not null
             and (p.polcmd = 'r'
                  or (p.polcmd = '*'
                      and exists (select 1 from public.operator_write_capability m
                                   where m.table_name = c.relname and not m.waived)
                      and public.policy_lets_operator(coalesce(pg_get_expr(p.polqual, p.polrelid), '') || ' '
                                                      || coalesce(pg_get_expr(p.polwithcheck, p.polrelid), ''))
                      and (coalesce(pg_get_expr(p.polqual, p.polrelid), '') || ' '
                           || coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '')) !~* 'has_capability'))) x;
  perform set_config('aventa.p5_reads', v_reads, true);

  for r in
    select c.relname, p.polname, p.polcmd, p.polpermissive, p.polroles,
           pg_get_expr(p.polqual, p.polrelid) as q,
           pg_get_expr(p.polwithcheck, p.polrelid) as w,
           m.capability, m.level
      from pg_policy p
      join pg_class c on c.oid = p.polrelid
      join pg_namespace n on n.oid = c.relnamespace
      join public.operator_write_capability m on m.table_name = c.relname and not m.waived
     where n.nspname = 'public'
       and p.polcmd in ('a', 'w', 'd', '*')
       and public.policy_lets_operator(coalesce(pg_get_expr(p.polqual, p.polrelid), '') || ' '
                                       || coalesce(pg_get_expr(p.polwithcheck, p.polrelid), ''))
       and (coalesce(pg_get_expr(p.polqual, p.polrelid), '') || ' '
            || coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '')) !~* 'has_capability'
     order by c.relname, p.polname
  loop
    v_perm := case when r.polpermissive then 'permissive' else 'restrictive' end;
    v_gate := format('((select public.current_persona()) is distinct from %L or (select public.has_capability(%L, %L)))',
                     'operator', r.capability, r.level);

    /* The write half's roles: PUBLIC and anon become authenticated. */
    select array_agg(distinct x order by x) into v_roles
      from (select case when o = 0 then 'authenticated' else quote_ident(o::regrole::text) end as x
              from unnest(r.polroles) o
             where o = 0 or o <> 'anon'::regrole::oid) s;
    if v_roles is null then
      raise exception 'Spec 38 part 5: % on % applies to anon alone; review it by hand.', r.polname, r.relname;
    end if;
    if 0 = any (r.polroles) or 'anon'::regrole::oid = any (r.polroles) then
      v_pure := regexp_replace(regexp_replace(lower(coalesce(r.q, '') || '|' || coalesce(r.w, '')), 'public\.', '', 'g'),
                               '[\s()]', '', 'g');
      if v_pure not in ('current_persona=''operator''::text|current_persona=''operator''::text',
                        'current_persona=''operator''::text|', '|current_persona=''operator''::text') then
        raise exception 'Spec 38 part 5: % on % applies to signed-out callers and admits more than an operator (%); review it by hand.',
          r.polname, r.relname, coalesce(r.q, '') || ' / ' || coalesce(r.w, '');
      end if;
    end if;
    v_role_list := array_to_string(v_roles, ', ');

    execute format('drop policy %I on public.%I', r.polname, r.relname);

    if r.polcmd = '*' then
      /* The read half, exactly as it was: name, roles and USING. */
      if r.q is not null then
        execute format('create policy %I on public.%I as %s for select to %s using (%s)',
          r.polname, r.relname, v_perm,
          array_to_string(array(select case when o = 0 then 'public' else quote_ident(o::regrole::text) end
                                  from unnest(r.polroles) o order by 1), ', '),
          r.q);
        v_split := v_split || (r.relname || '.' || r.polname);
      end if;
      v_chk := coalesce(r.w, r.q);
      foreach v_name in array array[left(r.polname, 55) || '_insert', left(r.polname, 55) || '_update', left(r.polname, 55) || '_delete'] loop
        if exists (select 1 from pg_policy p2 where p2.polrelid = ('public.' || quote_ident(r.relname))::regclass and p2.polname = v_name) then
          raise exception 'Spec 38 part 5: % on % already exists; the split of % cannot name its write half.', v_name, r.relname, r.polname;
        end if;
      end loop;
      execute format('create policy %I on public.%I as %s for insert to %s with check ((%s) and %s)',
        left(r.polname, 55) || '_insert', r.relname, v_perm, v_role_list, v_chk, v_gate);
      if r.q is not null then
        execute format('create policy %I on public.%I as %s for update to %s using ((%s) and %s) with check ((%s) and %s)',
          left(r.polname, 55) || '_update', r.relname, v_perm, v_role_list, r.q, v_gate, v_chk, v_gate);
        execute format('create policy %I on public.%I as %s for delete to %s using ((%s) and %s)',
          left(r.polname, 55) || '_delete', r.relname, v_perm, v_role_list, r.q, v_gate);
      else
        execute format('create policy %I on public.%I as %s for update to %s with check ((%s) and %s)',
          left(r.polname, 55) || '_update', r.relname, v_perm, v_role_list, v_chk, v_gate);
      end if;
    elsif r.polcmd = 'a' then
      execute format('create policy %I on public.%I as %s for insert to %s with check ((%s) and %s)',
        r.polname, r.relname, v_perm, v_role_list, coalesce(r.w, 'true'), v_gate);
    elsif r.polcmd = 'w' then
      execute format('create policy %I on public.%I as %s for update to %s%s%s',
        r.polname, r.relname, v_perm, v_role_list,
        case when r.q is null then '' else format(' using ((%s) and %s)', r.q, v_gate) end,
        case when r.w is null then '' else format(' with check ((%s) and %s)', r.w, v_gate) end);
    else
      execute format('create policy %I on public.%I as %s for delete to %s using ((%s) and %s)',
        r.polname, r.relname, v_perm, v_role_list, coalesce(r.q, 'true'), v_gate);
    end if;
    v_n := v_n + 1;
  end loop;

  perform set_config('aventa.p5_split', array_to_string(v_split, ','), true);
  raise notice 'Spec 38 part 5: % operator write policies gated by capability (% ALL policies split, their reads kept).',
    v_n, coalesce(array_length(v_split, 1), 0);
end rw $$;

/* ============================================ 4. the definer functions === */

/* Latest copy: 20261220200000_device_financing.sql. Changed (spec 38 part 5):
   any operator became an operator whose role holds integrations in full.
   Every caller is a connection or financier write (save, test, simulate,
   payout, retry, run) except financing_prescreen for another user, a read,
   which needs it too now. */
create or replace function public.financing_is_operator()
returns boolean language sql stable security definer set search_path = public as $$
  select public.has_capability('integrations', 'full')
$$;

revoke all on function public.financing_is_operator() from public, anon, authenticated; -- internal: no client role

/* Latest copy: 20261214300000_tax_authorities_the_operator_manages.sql.
   Changed (spec 38 part 5): the operator half needs tax in full. */
create or replace function public.tax_authority_writer()
returns boolean language sql stable security definer set search_path = public as $$
  select public.is_scheduler()
      or public.has_capability('tax', 'full')
      or coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '') = 'service_role'
$$;

revoke all on function public.tax_authority_writer() from public, anon, authenticated; -- internal: no client role

/* Latest copy: 20261231200000_the_audit_log_is_written_by_the_server.sql
   (spec 38 part 6). Changed (spec 38 part 5): the run needs the scheduler or
   settlement in full, checked first. The core's own persona check stays. */
create or replace function public.run_settlements(
  p_as_of date default current_date,
  p_actor text default 'Settlement scheduler',
  p_kind  text default 'scheduled',
  p_only  text default null
) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
<<rs>>
declare
  res jsonb;
begin
  if not public.is_scheduler() and not public.has_capability('settlement', 'full') then
    raise exception using errcode = '42501',
      message = 'Only the marketplace runs settlement, with a role that holds Settlement in full.';
  end if;
  p_actor := public.server_actor(p_actor);
  res := public.run_settlements_core(p_as_of, p_actor, p_kind, p_only);
  return res;
end rs $$;

revoke all on function public.run_settlements(date, text, text, text) from public, anon;
grant execute on function public.run_settlements(date, text, text, text) to authenticated;

/* ==================================================== 5. self-check === */

do $$
<<chk>>
declare
  v_ungated  text[];
  v_unmapped text[];
  v_badmap   text[];
  v_reads    text;
  v_split    text[];
  v_bad      text[] := '{}';
  v_admin    text;
  v_ro       text;
  v_uid      uuid;
  v_shopper  uuid;
  v_ok       boolean;
  v_n        integer;
  v_skipped  integer := 0;
  v_id       text := 'ZZ999-P5-' || substr(md5(random()::text), 1, 8);
begin
  /* ---- 1. every operator write policy on a mapped table carries has_capability ---- */
  select coalesce(array_agg(c.relname || '.' || p.polname order by c.relname, p.polname), '{}')
    into v_ungated
    from pg_policy p
    join pg_class c on c.oid = p.polrelid
    join pg_namespace n on n.oid = c.relnamespace
    join public.operator_write_capability m on m.table_name = c.relname and not m.waived
   where n.nspname = 'public'
     and p.polcmd in ('a', 'w', 'd', '*')
     and public.policy_lets_operator(coalesce(pg_get_expr(p.polqual, p.polrelid), '') || ' '
                                     || coalesce(pg_get_expr(p.polwithcheck, p.polrelid), ''))
     and (coalesce(pg_get_expr(p.polqual, p.polrelid), '') || ' '
          || coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '')) !~* 'has_capability';
  if array_length(v_ungated, 1) is not null then
    raise exception 'SPEC 38 PART 5 SELF-CHECK: operator write policies without has_capability: %', array_to_string(v_ungated, ', ');
  end if;

  /* ---- 2. none on a table outside the map without a waiver ---- */
  select coalesce(array_agg(c.relname || '.' || p.polname order by c.relname, p.polname), '{}')
    into v_unmapped
    from pg_policy p
    join pg_class c on c.oid = p.polrelid
    join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public'
     and p.polcmd in ('a', 'w', 'd', '*')
     and public.policy_lets_operator(coalesce(pg_get_expr(p.polqual, p.polrelid), '') || ' '
                                     || coalesce(pg_get_expr(p.polwithcheck, p.polrelid), ''))
     and not exists (select 1 from public.operator_write_capability m where m.table_name = c.relname);
  if array_length(v_unmapped, 1) is not null then
    raise exception 'SPEC 38 PART 5 SELF-CHECK: operator write policies on tables missing from operator_write_capability (map them, or add a waived row with its reason): %',
      array_to_string(v_unmapped, ', ');
  end if;
  select coalesce(array_agg(m.table_name order by m.table_name), '{}') into v_badmap
    from public.operator_write_capability m
   where not m.waived and m.capability is not null
     and not exists (select 1 from public.operator_capabilities oc where oc.id = m.capability);
  if array_length(v_badmap, 1) is not null then
    raise exception 'SPEC 38 PART 5 SELF-CHECK: mapped to a capability the console does not have: %', array_to_string(v_badmap, ', ');
  end if;
  select coalesce(array_agg(m.table_name order by m.table_name), '{}') into v_badmap
    from public.operator_write_capability m
   where to_regclass('public.' || quote_ident(m.table_name)) is null;
  if array_length(v_badmap, 1) is not null then
    raise notice 'SPEC 38 PART 5 SELF-CHECK: mapped tables that do not exist here (harmless): %', array_to_string(v_badmap, ', ');
  end if;

  /* ---- 3. reads are as they were ---- */
  v_split := string_to_array(nullif(current_setting('aventa.p5_split', true), ''), ',');
  select md5(coalesce(string_agg(x.line, E'\n' order by x.line), ''))
    into v_reads
    from (select c.relname || '.' || p.polname || '|' || p.polpermissive::text || '|'
                 || array_to_string(array(select case when o = 0 then 'public' else o::regrole::text end
                                            from unnest(p.polroles) o order by 1), ',')
                 || '|' || pg_get_expr(p.polqual, p.polrelid) as line
            from pg_policy p
            join pg_class c on c.oid = p.polrelid
            join pg_namespace n on n.oid = c.relnamespace
           where n.nspname = 'public' and p.polcmd = 'r' and p.polqual is not null) x;
  if coalesce(current_setting('aventa.p5_reads', true), '') = '' then
    raise notice 'SPEC 38 PART 5 SELF-CHECK: no record of the reads before the rewrite, so the read comparison was skipped.';
    v_skipped := v_skipped + 1;
  elsif v_reads is distinct from current_setting('aventa.p5_reads', true) then
    raise exception 'SPEC 38 PART 5 SELF-CHECK: the read policies changed (% ALL policies were split).', coalesce(array_length(v_split, 1), 0);
  end if;

  /* ---- 4. anon runs no capability check ---- */
  if has_function_privilege('anon', 'public.has_capability(text,text)', 'execute')
     or has_function_privilege('anon', 'public.run_settlements(date,text,text,text)', 'execute')
     or has_function_privilege('anon', 'public.policy_lets_operator(text)', 'execute')
     or has_function_privilege('authenticated', 'public.policy_lets_operator(text)', 'execute')
     or has_function_privilege('authenticated', 'public.financing_is_operator()', 'execute')
     or has_function_privilege('authenticated', 'public.tax_authority_writer()', 'execute') then
    raise exception 'SPEC 38 PART 5 SELF-CHECK: a capability function is executable by a role that should not run it.';
  end if;
  if has_table_privilege('authenticated', 'public.operator_write_capability', 'insert')
     or has_table_privilege('authenticated', 'public.operator_write_capability', 'update')
     or has_table_privilege('anon', 'public.operator_write_capability', 'select') then
    raise exception 'SPEC 38 PART 5 SELF-CHECK: the map is writable through the API, or readable signed out.';
  end if;

  /* ---- 5. the roles, on live data, rolled back ---- */
  begin
    select r.id into v_admin from public.operator_roles r where r.name = 'Operator Admin' order by r.id limit 1;
    select r.id into v_ro from public.operator_roles r where r.name = 'Read-Only Analyst' order by r.id limit 1;
    select ou.user_id into v_uid
      from public.operator_users ou
      join public.profiles pr on pr.id = ou.user_id
     where ou.user_id is not null and coalesce(ou.status, 'active') = 'active' and pr.persona = 'operator'
     order by ou.user_id limit 1;
    select pr.id into v_shopper from public.profiles pr where pr.persona = 'consumer' order by pr.id limit 1;

    if v_admin is null or v_ro is null or v_uid is null then
      raise notice 'SPEC 38 PART 5 SELF-CHECK: the seeded roles or a linked operator login are missing, so the role cases were skipped.';
      v_skipped := v_skipped + 1;
    else
      /* Operator Admin: holds settlement in full, and writes. */
      perform set_config('request.jwt.claims', null, true);
      update public.operator_users ou set role_id = v_admin where ou.user_id = v_uid;
      perform set_config('request.jwt.claims',
        json_build_object('sub', v_uid, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
      v_ok := public.has_capability('settlement', 'full');
      if not coalesce(v_ok, false) then
        v_bad := v_bad || 'Operator Admin fails has_capability(settlement, full)'::text;
      end if;
      v_ok := public.financing_is_operator();
      if not coalesce(v_ok, false) then
        v_bad := v_bad || 'Operator Admin fails financing_is_operator()'::text;
      end if;
      begin
        set local role authenticated;
        insert into public.note_reason (id, kind, label, guidance) values (v_id, 'credit', 'ZZ999 admin', 'ZZ999 self-check');
        reset role;
      exception when insufficient_privilege then
        reset role;
        v_bad := v_bad || 'Operator Admin was refused a note reason'::text;
      end;
      set local role authenticated;
      update public.note_reason nr set label = 'ZZ999 admin again' where nr.id = v_id;
      get diagnostics v_n = row_count;
      reset role;
      if v_n <> 1 then
        v_bad := v_bad || 'Operator Admin could not update a note reason'::text;
      end if;

      /* Read-Only Analyst: holds settlement at none; every write refused. */
      perform set_config('request.jwt.claims', null, true);
      update public.operator_users ou set role_id = v_ro where ou.user_id = v_uid;
      perform set_config('request.jwt.claims',
        json_build_object('sub', v_uid, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
      v_ok := public.has_capability('settlement', 'full');
      if coalesce(v_ok, true) then
        v_bad := v_bad || 'Read-Only Analyst passes has_capability(settlement, full)'::text;
      end if;
      v_ok := public.financing_is_operator();
      if coalesce(v_ok, true) then
        v_bad := v_bad || 'Read-Only Analyst passes financing_is_operator()'::text;
      end if;
      v_ok := public.tax_authority_writer();
      if coalesce(v_ok, true) then
        v_bad := v_bad || 'Read-Only Analyst passes tax_authority_writer()'::text;
      end if;
      begin
        set local role authenticated;
        insert into public.note_reason (id, kind, label, guidance) values (v_id || 'R', 'credit', 'ZZ999 analyst', 'ZZ999 self-check');
        reset role;
        v_bad := v_bad || 'Read-Only Analyst wrote a note reason'::text;
      exception when insufficient_privilege then
        reset role;
      end;
      set local role authenticated;
      update public.note_reason nr set label = 'ZZ999 analyst' where nr.id = v_id;
      get diagnostics v_n = row_count;
      reset role;
      if v_n <> 0 then
        v_bad := v_bad || 'Read-Only Analyst updated a note reason'::text;
      end if;
      set local role authenticated;
      select count(*) into v_n from public.note_reason nr where nr.id = v_id;
      reset role;
      if v_n <> 1 then
        v_bad := v_bad || 'Read-Only Analyst could no longer read a note reason'::text;
      end if;
      begin
        set local role authenticated;
        perform public.run_settlements(current_date, 'ZZ999', 'manual', 'PTR-ZZ999');
        reset role;
        v_bad := v_bad || 'Read-Only Analyst ran settlement'::text;
      exception when insufficient_privilege then
        reset role;
      end;

      /* A shopper: no capability, no write. */
      if v_shopper is null then
        raise notice 'SPEC 38 PART 5 SELF-CHECK: no live shopper, so the shopper case was skipped.';
        v_skipped := v_skipped + 1;
      else
        perform set_config('request.jwt.claims',
          json_build_object('sub', v_shopper, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
        v_ok := public.has_capability('settlement', 'full');
        if coalesce(v_ok, true) then
          v_bad := v_bad || 'a shopper passes has_capability(settlement, full)'::text;
        end if;
        begin
          set local role authenticated;
          insert into public.note_reason (id, kind, label, guidance) values (v_id || 'S', 'credit', 'ZZ999 shopper', 'ZZ999 self-check');
          reset role;
          v_bad := v_bad || 'a shopper wrote a note reason'::text;
        exception when insufficient_privilege then
          reset role;
        end;
      end if;

      /* Signed out. */
      perform set_config('request.jwt.claims', null, true);
      begin
        set local role anon;
        insert into public.note_reason (id, kind, label, guidance) values (v_id || 'A', 'credit', 'ZZ999 anon', 'ZZ999 self-check');
        reset role;
        v_bad := v_bad || 'anon wrote a note reason'::text;
      exception when insufficient_privilege then
        reset role;
      end;
    end if;
    perform set_config('request.jwt.claims', null, true);

    if array_length(v_bad, 1) is not null then
      raise exception 'SPEC 38 PART 5 SELF-CHECK: %', array_to_string(v_bad, '; ');
    end if;

    raise notice 'SPEC 38 PART 5 SELF-CHECK: the role checks passed (% cases skipped on live data).', v_skipped;
    raise exception using errcode = 'ZZ999', message = 'rolling the spec 38 part 5 checks back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', null, true);

  raise notice 'SPEC 38 PART 5 SELF-CHECK: passed.';
end chk $$;

notify pgrst, 'reload schema';

commit;
