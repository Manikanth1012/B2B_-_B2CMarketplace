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
 * Mapped: 179 tables (all at full). Unmapped and waived: none. The seller applications are mapped by their current names (applications, application_fields, application_answers, application_documents: 20260803040000 renamed them from partner_application*), found when the first apply stopped on them. Every operator
 * write policy the migrations create was found offline and mapped; one found
 * live that is not in the map stops the migration (self-check 2), so none is
 * left silent. storage.objects is covered too (fix round 1, I2): its four
 * operator write policies are mapped by bucket (storage.objects/<bucket>:
 * evidence to compliance, kb-assets to support, listing-media to catalogue,
 * ticket-attachments to tickets) and rewritten and checked the same way.
 *
 * Fix round 1 (I1): 34 definer functions of section 7's groups that checked
 * only the operator persona also require the group's capability (section
 * 4b). The other persona-only definer writers are part 5b (backlog); a
 * migration-text test fails if that list grows.
 *
 * Not changed: SELECT policies (spec 25's job); policies of sellers, buyers
 * and shoppers; definer functions other than those above (part 5b);
 * guard_operator_user_write and guard_operator_role_write.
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
  'Spec 38 part 5: the capability (and level) an operator''s role needs to write each table under a policy, or a waiver with its reason. Read when the policies are rewritten: the capability is then written into each policy, so changing a row later changes nothing until the policy is recreated.';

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
  ('application_answers', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('application_documents', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('application_fields', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
  ('applications', 'onboarding', 'full', false, 'Seller and business applications, gates, requirements and the records they create.'),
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
  ('operator_vertical_stats', 'reports', 'full', false, 'Dashboard figures and rollups (seeded; no screen writes them).'),
  /* storage.objects, one row per bucket (fix round 1, I2): the key is
     storage.objects/<bucket_id> as the policy names it. */
  ('storage.objects/evidence', 'compliance', 'full', false, 'Evidence and identity documents: KYC, dispute and refund evidence files.'),
  ('storage.objects/kb-assets', 'support', 'full', false, 'The knowledge base: files served with its articles.'),
  ('storage.objects/listing-media', 'catalogue', 'full', false, 'Catalogue: listing photographs.'),
  ('storage.objects/ticket-attachments', 'tickets', 'full', false, 'Tickets: files attached to a ticket (the owner''s own folder stays theirs).')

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

/* The map key of a policy: its table in public, or storage.objects/<bucket>
   for a storage policy, the bucket read from `bucket_id = '<bucket>'`. */
create or replace function public.policy_map_key(p_schema text, p_table text, p_expr text)
returns text language sql immutable set search_path = public as $fn$
  select case when p_schema = 'public' then p_table
              else p_schema || '.' || p_table || '/'
                   || coalesce(substring(coalesce(p_expr, '') from $re$bucket_id = '([^']+)'$re$), '?') end
$fn$;

comment on function public.policy_map_key(text, text, text) is
  'Spec 38 part 5: the operator_write_capability key of a policy (its table, or storage.objects/<bucket>).';

revoke all on function public.policy_map_key(text, text, text) from public, anon, authenticated; -- internal: no client role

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
  select coalesce(string_agg(x.line, E'\n' order by x.line), '')
    into v_reads
    from (select n.nspname || '.' || c.relname || '.' || p.polname || '|' || p.polpermissive::text || '|'
                 || array_to_string(array(select case when o = 0 then 'public' else o::regrole::text end
                                            from unnest(p.polroles) o order by 1), ',')
                 || '|' || pg_get_expr(p.polqual, p.polrelid) as line
            from pg_policy p
            join pg_class c on c.oid = p.polrelid
            join pg_namespace n on n.oid = c.relnamespace
           where (n.nspname = 'public' or (n.nspname = 'storage' and c.relname = 'objects'))
             and p.polqual is not null
             and (p.polcmd = 'r'
                  or (p.polcmd = '*'
                      and exists (select 1 from public.operator_write_capability m
                                   where m.table_name = public.policy_map_key(n.nspname, c.relname, coalesce(pg_get_expr(p.polqual, p.polrelid), '') || ' ' || coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '')) and not m.waived)
                      and public.policy_lets_operator(coalesce(pg_get_expr(p.polqual, p.polrelid), '') || ' '
                                                      || coalesce(pg_get_expr(p.polwithcheck, p.polrelid), ''))
                      and (coalesce(pg_get_expr(p.polqual, p.polrelid), '') || ' '
                           || coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '')) !~* 'has_capability'))) x;
  perform set_config('aventa.p5_reads', md5(v_reads), true);
  perform set_config('aventa.p5_reads_text', v_reads, true);

  for r in
    select n.nspname, c.relname, p.polname, p.polcmd, p.polpermissive, p.polroles,
           pg_get_expr(p.polqual, p.polrelid) as q,
           pg_get_expr(p.polwithcheck, p.polrelid) as w,
           m.capability, m.level
      from pg_policy p
      join pg_class c on c.oid = p.polrelid
      join pg_namespace n on n.oid = c.relnamespace
      join public.operator_write_capability m on m.table_name = public.policy_map_key(n.nspname, c.relname, coalesce(pg_get_expr(p.polqual, p.polrelid), '') || ' ' || coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '')) and not m.waived
     where (n.nspname = 'public' or (n.nspname = 'storage' and c.relname = 'objects'))
       and p.polcmd in ('a', 'w', 'd', '*')
       and public.policy_lets_operator(coalesce(pg_get_expr(p.polqual, p.polrelid), '') || ' '
                                       || coalesce(pg_get_expr(p.polwithcheck, p.polrelid), ''))
       and (coalesce(pg_get_expr(p.polqual, p.polrelid), '') || ' '
            || coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '')) !~* 'has_capability'
     order by n.nspname, c.relname, p.polname
  loop
    v_perm := case when r.polpermissive then 'permissive' else 'restrictive' end;
    v_gate := format('((select public.current_persona()) is distinct from %L or (select public.has_capability(%L, %L)))',
                     'operator', r.capability, r.level);

    /* The write half's roles: PUBLIC and anon become authenticated. */
    select array_agg(distinct x order by x) into v_roles
      from (select case when o = 0 then 'authenticated' else o::regrole::text end as x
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

    execute format('drop policy %I on %I.%I', r.polname, r.nspname, r.relname);

    if r.polcmd = '*' then
      /* The read half, exactly as it was: name, roles and USING. */
      if r.q is not null then
        execute format('create policy %I on %I.%I as %s for select to %s using (%s)',
          r.polname, r.nspname, r.relname, v_perm,
          array_to_string(array(select case when o = 0 then 'public' else o::regrole::text end
                                  from unnest(r.polroles) o order by 1), ', '),
          r.q);
        v_split := v_split || (r.nspname || '.' || r.relname || '.' || r.polname);
      end if;
      v_chk := coalesce(r.w, r.q);
      foreach v_name in array array[left(r.polname, 55) || '_insert', left(r.polname, 55) || '_update', left(r.polname, 55) || '_delete'] loop
        if exists (select 1 from pg_policy p2 where p2.polrelid = (quote_ident(r.nspname) || '.' || quote_ident(r.relname))::regclass and p2.polname = v_name) then
          raise exception 'Spec 38 part 5: % on % already exists; the split of % cannot name its write half.', v_name, r.relname, r.polname;
        end if;
      end loop;
      execute format('create policy %I on %I.%I as %s for insert to %s with check ((%s) and %s)',
        left(r.polname, 55) || '_insert', r.nspname, r.relname, v_perm, v_role_list, v_chk, v_gate);
      if r.q is not null then
        execute format('create policy %I on %I.%I as %s for update to %s using ((%s) and %s) with check ((%s) and %s)',
          left(r.polname, 55) || '_update', r.nspname, r.relname, v_perm, v_role_list, r.q, v_gate, v_chk, v_gate);
        execute format('create policy %I on %I.%I as %s for delete to %s using ((%s) and %s)',
          left(r.polname, 55) || '_delete', r.nspname, r.relname, v_perm, v_role_list, r.q, v_gate);
      else
        execute format('create policy %I on %I.%I as %s for update to %s with check ((%s) and %s)',
          left(r.polname, 55) || '_update', r.nspname, r.relname, v_perm, v_role_list, v_chk, v_gate);
      end if;
    elsif r.polcmd = 'a' then
      execute format('create policy %I on %I.%I as %s for insert to %s with check ((%s) and %s)',
        r.polname, r.nspname, r.relname, v_perm, v_role_list, coalesce(r.w, 'true'), v_gate);
    elsif r.polcmd = 'w' then
      execute format('create policy %I on %I.%I as %s for update to %s%s%s',
        r.polname, r.nspname, r.relname, v_perm, v_role_list,
        case when r.q is null then '' else format(' using ((%s) and %s)', r.q, v_gate) end,
        case when r.w is null then '' else format(' with check ((%s) and %s)', r.w, v_gate) end);
    else
      execute format('create policy %I on %I.%I as %s for delete to %s using ((%s) and %s)',
        r.polname, r.nspname, r.relname, v_perm, v_role_list, coalesce(r.q, 'true'), v_gate);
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

/* ============== 4b. definer functions of section 7's groups (fix round 1, I1) === */

/* Every definer function that writes a table of section 7's four groups
   (money, credentials and integrations, user administration, catalogue and
   pricing) and checked only the operator persona now also needs the group's
   capability in full, through require_capability, right after its persona
   check (so a seller or a buyer is still told what they were told before).
   A function that also serves another persona checks it on the operator path
   only. Each is the latest copy, named in its comment, with that one change.
   The capability is the map's for the tables it writes: settlement for
   notes, purchases, shortfalls, commission plans and waivers; billing for
   bill sections and templates, provider refunds, buyer protection, credit
   holds, held orders and renewal dates; promotions for the points ledger;
   catalogue for account prices; developer_portal for credentials, access
   decisions, events and applications; integrations for gateways, the
   delivery mode, keywords, test sends, retries and TMF hubs; access for
   linking a login. The rest of the persona-only functions are part 5b
   (backlog); a migration-text test keeps that list from growing. */

/* Latest copy: 20261231200000_the_audit_log_is_written_by_the_server.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs settlement in full (require_capability, after the persona check). */
create or replace function public.approve_note(p_id text, p_actor text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare n public.settlement_note; pol public.note_policy;
begin
  if current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace approves a note against a seller.';
  end if;
  perform public.require_capability('settlement', 'full');
  p_actor := public.server_actor(p_actor);
  select * into n from public.settlement_note where id = p_id;
  if n.id is null then return jsonb_build_object('ok', false, 'why', 'No such note.'); end if;
  select * into pol from public.note_policy where id = 'standard';

  if n.state in ('applied', 'void') then
    return jsonb_build_object('ok', false, 'why', format('%s is already %s.', p_id, n.state));
  end if;
  if n.state = 'disputed' then
    return jsonb_build_object('ok', false, 'why',
      'The seller has challenged this note. It does not settle while the dispute is open.');
  end if;

  if n.approved_by is null then
    perform set_config('aventa.approve_note', p_id, true);
    update public.settlement_note set
      approved_by = p_actor, approved_on = current_date,
      state = case when amount >= pol.second_approval_above then 'pending' else 'issued' end
     where id = p_id;
  elsif n.second_approved_by is null and n.amount >= pol.second_approval_above then
    perform set_config('aventa.approve_note', p_id, true);
    update public.settlement_note set
      second_approved_by = p_actor, second_approved_on = current_date, state = 'issued'
     where id = p_id;
  else
    return jsonb_build_object('ok', false, 'why', format('%s is already approved.', p_id));
  end if;
  perform set_config('aventa.approve_note', '', true);

  select * into n from public.settlement_note where id = p_id;
  return jsonb_build_object('ok', true, 'state', n.state,
    'why', case when n.state = 'pending'
                then format('Approved by %s. Above %s %s, so it waits for a second approver.',
                            p_actor, pol.second_approval_above, pol.currency)
                else format('Issued. It applies at %s.', lower(pol.settle_on)) end);
end $$;

revoke all on function public.approve_note(text, text) from public, anon;
grant execute on function public.approve_note(text, text) to authenticated;

/* Latest copy: 20260810100000_six_things_a_partner_could_be_shown_and_none_they_could_buy.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs settlement in full (require_capability, after the persona check; only on the operator path). */
create or replace function public.cancel_partner_purchase(p_id text, p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare pu public.partner_purchase;
begin
  select * into pu from public.partner_purchase where id = p_id;
  if pu.id is null then raise exception 'There is no purchase %.', p_id; end if;
  if public.current_persona() = 'partner' and pu.partner_id is distinct from public.current_partner_id() then
    raise exception 'That purchase is not yours.';
  end if;
  if coalesce(public.current_persona(), '') = 'operator' then
    perform public.require_capability('settlement', 'full');
  end if;
  if public.current_persona() not in ('partner', 'operator') then
    raise exception 'Only the seller or the marketplace stops a partner purchase.';
  end if;
  if pu.state = 'cancelled' then
    return jsonb_build_object('ok', false, 'why', format('%s was already stopped on %s.', p_id, pu.cancelled_on));
  end if;
  if coalesce(trim(p_reason), '') = '' then
    raise exception 'Say why it is being stopped. A cancellation with no reason cannot be answered when it is queried.';
  end if;

  update public.partner_purchase set
    state = 'cancelled', cancelled_on = current_date, ends_on = current_date, cancel_reason = p_reason
   where id = p_id;

  return jsonb_build_object('ok', true, 'id', p_id,
    'why', format('Stopped on %s. This period is charged to that date and nothing after it.',
                  to_char(current_date, 'DD Mon YYYY')));
end $$;

revoke all on function public.cancel_partner_purchase(text, text) from public, anon;
grant execute on function public.cancel_partner_purchase(text, text) to authenticated;

/* Latest copy: 20261219200000_holdback_and_minimum_payout_withhold.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs settlement in full (require_capability, after the persona check). */
create or replace function public.carry_shortfall(p_statement text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
<<cs>>
declare
  st      public.settlement_statements;
  v_short numeric;
  v_leg   record;
  v_min   numeric;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception using errcode = '42501', message = 'Only the marketplace carries a shortfall.';
  end if;
  perform public.require_capability('settlement', 'full');
  select * into st from public.settlement_statements where id = p_statement;
  if st.id is null then return jsonb_build_object('ok', false, 'why', 'No such statement.'); end if;
  if st.net >= 0 then
    return jsonb_build_object('ok', false, 'why', format('%s is not short.', p_statement));
  end if;

  v_short := -st.net;
  select t.minimum_payout into v_min
    from public.partner_settlement_terms t where t.partner_id = st.partner_id;
  select * into v_leg from public.settlement_payout_leg(
    st.net, st.reserve_withheld, st.reserve_released, st.carried_in, st.held_back, st.fx_rate,
    coalesce(v_min, 0), st.carry_paid);
  update public.settlement_statements
     set carried_out = v_leg.carried_out,
         payout_net = v_leg.payout_net
   where id = p_statement;

  return jsonb_build_object('ok', true, 'carried', v_short, 'currency', st.currency,
    'why', format('%s %s carried to the next period. The seller is paid nothing this cycle '
                  || 'rather than being invoiced.', round(v_short, 2), st.currency));
end cs $$;

revoke all on function public.carry_shortfall(text) from public, anon;
grant execute on function public.carry_shortfall(text) to authenticated;

/* Latest copy: 20261225100000_channel_reseller_sales.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs settlement in full (require_capability, after the persona check). */
create or replace function public.save_commission_plan(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
<<sp>>
declare
  v_old       public.commission_plans%rowtype;
  v_id        text;
  v_name      text;
  v_cat       text;
  v_model     text;
  v_rate      numeric;
  v_tiers     jsonb;
  v_fees      text;
  v_cycle     text;
  v_hold      text;
  v_fpct      numeric := 0;
  v_fflat     numeric := 0;
  v_root      text;
  v_n         integer;
  v_used      boolean;
  v_moves     boolean;
  v_proposed  integer := 0;
  v_row       record;
  v_summary   text;
  v_kind      text;
  v_rec       integer;
  v_recn      numeric;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace manages commission plans.' using errcode = '42501';
  end if;
  perform public.require_capability('settlement', 'full');
  if p is null or jsonb_typeof(p) <> 'object' then
    raise exception 'A plan is sent as an object of its fields.';
  end if;

  v_name  := btrim(coalesce(p ->> 'name', ''));
  v_cat   := nullif(btrim(coalesce(p ->> 'category_id', '')), '');
  v_model := btrim(coalesce(p ->> 'model', ''));
  v_fees  := btrim(coalesce(p ->> 'fees', ''));
  v_cycle := btrim(coalesce(p ->> 'cycle', ''));
  v_hold  := btrim(coalesce(p ->> 'hold', ''));
  v_tiers := coalesce(p -> 'tiers', '[]'::jsonb);

  if v_name = '' then raise exception 'A plan needs a name.'; end if;
  if v_model = '' then raise exception 'Say how the split works (the model), for example "Commission on sale".'; end if;
  if coalesce(jsonb_typeof(p -> 'base_rate'), '') <> 'number' then
    raise exception 'The base rate is a number from 0 to 100.';
  end if;
  /* Two decimals, as a settlement line holds a rate: commission is then
     computed on exactly the rate that is stored. */
  v_rate := round((p ->> 'base_rate')::numeric, 2);
  if v_rate < 0 or v_rate > 100 then
    raise exception 'The base rate is a number from 0 to 100, not %.', v_rate;
  end if;
  if jsonb_typeof(v_tiers) = 'array' and jsonb_array_length(v_tiers) = 0 then
    v_tiers := jsonb_build_array(jsonb_build_object('from', 0, 'rate', v_rate));
  end if;
  if jsonb_typeof(v_tiers) = 'array' then
    select coalesce(jsonb_agg(case when jsonb_typeof(e.x -> 'rate') = 'number'
                                   then jsonb_set(e.x, '{rate}', to_jsonb(round((e.x ->> 'rate')::numeric, 2)))
                                   else e.x end order by e.n), '[]'::jsonb)
      into v_tiers
      from jsonb_array_elements(v_tiers) with ordinality as e(x, n);
  end if;
  if not public.commission_tiers_valid(v_tiers) then
    raise exception 'The tiers are a ladder: each step has a volume it starts from and a rate from 0 to 100, and each starts above the one before.';
  end if;
  if (v_tiers -> 0 ->> 'from')::numeric <> 0 then
    raise exception 'The ladder starts from the first sale (a volume of 0).';
  end if;
  if (v_tiers -> 0 ->> 'rate')::numeric <> v_rate then
    raise exception 'The first step of the ladder is the base rate (% here, % on the ladder).',
      v_rate, (v_tiers -> 0 ->> 'rate')::numeric;
  end if;
  if v_fees = '' then raise exception 'Say what fees apply, or "None".'; end if;
  if v_cycle = '' then raise exception 'Say the settlement cycle, for example "Monthly, net 30".'; end if;
  if v_hold = '' then raise exception 'Say the hold, or "None".'; end if;
  if jsonb_typeof(p -> 'payment_fee_pct') = 'number' then
    v_fpct := (p ->> 'payment_fee_pct')::numeric;
  end if;
  if jsonb_typeof(p -> 'payment_fee_flat') = 'number' then
    v_fflat := (p ->> 'payment_fee_flat')::numeric;
  end if;
  if v_fpct < 0 or v_fpct > 20 then raise exception 'The payment fee is from 0 to 20 per cent.'; end if;
  if v_fflat < 0 or v_fflat > 100 then raise exception 'The flat payment fee is from 0 to 100.'; end if;
  if v_cat is not null and not exists (select 1 from public.categories c where c.id = v_cat) then
    raise exception 'There is no category %.', v_cat;
  end if;

  /* Spec 35: the kind and, for a payout plan, the recurring months. */
  v_kind := nullif(lower(btrim(coalesce(p ->> 'kind', ''))), '');
  if v_kind is not null and v_kind not in ('take', 'payout') then
    raise exception 'A plan is a take plan or a payout plan, not %.', v_kind using errcode = '22023';
  end if;
  v_recn := null;
  if jsonb_typeof(p -> 'recurring_months') = 'number' then
    v_recn := (p ->> 'recurring_months')::numeric;
    if v_recn <> round(v_recn) or v_recn < 1 or v_recn > 36 then
      raise exception 'Recurring months are a whole number from 1 to 36.' using errcode = '22023';
    end if;
  end if;

  v_summary := format('%s · %s · %s · %s%% · %s · %s · %s · %s', v_name, coalesce(v_cat, 'every category'),
                      v_model, v_rate, v_tiers::text, v_fees, v_cycle, v_hold);
  v_id := nullif(btrim(coalesce(p ->> 'id', '')), '');

  if v_id is null then
    v_kind := coalesce(v_kind, 'take');
    if v_kind = 'take' then
      if v_recn is not null then
        raise exception 'Recurring months belong to a payout plan only.' using errcode = '22023';
      end if;
      v_rec := null;
    else
      v_rec := coalesce(v_recn, 12)::integer;
    end if;
    v_id := 'CP-' || upper(coalesce(v_cat, 'all')) || '-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 6));
    insert into public.commission_plans
      (id, name, category_id, model, base_rate, tiers, fees, cycle, hold, sort_order, payment_fee_pct, payment_fee_flat,
       kind, recurring_months)
    values
      (v_id, v_name, v_cat, v_model, v_rate, v_tiers, v_fees, v_cycle, v_hold,
       (select coalesce(max(x.sort_order), 0) + 1 from public.commission_plans x), v_fpct, v_fflat,
       v_kind, v_rec);
    perform public.commission_audit('Commission plan added', v_id, null, v_summary);
    return jsonb_build_object('id', v_id, 'versioned', false, 'proposed', 0);
  end if;

  select * into v_old from public.commission_plans x where x.id = v_id for update;
  if not found then
    raise exception 'There is no plan %.', v_id;
  end if;
  if v_old.retired_at is not null then
    raise exception '% is retired. A retired plan is not changed or offered again.', v_old.id;
  end if;
  if exists (select 1 from public.commission_plans x where x.supersedes = v_old.id) then
    raise exception '% has a newer version. Change the latest version.', v_old.id;
  end if;
  /* Spec 35: a plan keeps its kind. */
  if v_kind is not null and v_kind <> v_old.kind then
    raise exception '% is a % plan and stays one. Add a new plan of the other kind.', v_old.id, v_old.kind using errcode = '22023';
  end if;
  v_kind := v_old.kind;
  if v_kind = 'take' then
    if v_recn is not null then
      raise exception 'Recurring months belong to a payout plan only.' using errcode = '22023';
    end if;
    v_rec := null;
  else
    v_rec := coalesce(v_recn::integer, v_old.recurring_months, 12);
  end if;

  if v_old.name = v_name and v_old.category_id is not distinct from v_cat and v_old.model = v_model
     and v_old.base_rate = v_rate and v_old.tiers = v_tiers and v_old.fees = v_fees
     and v_old.cycle = v_cycle and v_old.hold = v_hold
     and v_old.payment_fee_pct = v_fpct and v_old.payment_fee_flat = v_fflat
     and v_old.recurring_months is not distinct from v_rec then
    return jsonb_build_object('id', v_old.id, 'versioned', false, 'proposed', 0, 'unchanged', true);
  end if;

  v_used  := public.commission_plan_used(v_old.id);
  v_moves := v_old.model <> v_model or v_old.base_rate <> v_rate or v_old.tiers <> v_tiers
             or v_old.recurring_months is distinct from v_rec;

  if v_used and v_old.category_id is distinct from v_cat then
    raise exception '% is in use, so its category stays %. Add a new plan for the other category.',
      v_old.id, coalesce(v_old.category_id, 'every category');
  end if;

  if not v_used or not v_moves then
    update public.commission_plans x
       set name = v_name, category_id = v_cat, model = v_model, base_rate = v_rate, tiers = v_tiers,
           fees = v_fees, cycle = v_cycle, hold = v_hold, payment_fee_pct = v_fpct, payment_fee_flat = v_fflat,
           recurring_months = v_rec
     where x.id = v_old.id;
    perform public.commission_audit('Commission plan changed', v_old.id,
      format('%s · %s · %s · %s%% · %s · %s · %s · %s', v_old.name, coalesce(v_old.category_id, 'every category'),
             v_old.model, v_old.base_rate, v_old.tiers::text, v_old.fees, v_old.cycle, v_old.hold),
      v_summary);
    return jsonb_build_object('id', v_old.id, 'versioned', false, 'proposed', 0);
  end if;

  v_root := regexp_replace(v_old.id, '-v[0-9]+$', '');
  select coalesce(max(case when x.id = v_root then 1
                           else substring(x.id from length(v_root) + 3)::integer end), 1) + 1
    into v_n
    from public.commission_plans x
   where x.id = v_root
      or (left(x.id, length(v_root) + 2) = v_root || '-v'
          and substring(x.id from length(v_root) + 3) ~ '^[0-9]+$');
  v_id := v_root || '-v' || v_n;

  insert into public.commission_plans
    (id, name, category_id, model, base_rate, tiers, fees, cycle, hold, sort_order,
     payment_fee_pct, payment_fee_flat, supersedes, kind, recurring_months)
  values
    (v_id, v_name, v_cat, v_model, v_rate, v_tiers, v_fees, v_cycle, v_hold, v_old.sort_order,
     v_fpct, v_fflat, v_old.id, v_kind, v_rec);
  perform public.commission_audit('Commission plan versioned', v_id, v_old.id || ' (in use)', v_summary);

  /* Spec 35: a payout plan's new version goes to its resellers. */
  if v_kind = 'payout' then
    for v_row in
      select q.reseller_id, q.category_id from public.reseller_category_plans q
       where q.plan_id = v_old.id and q.state = 'accepted'
         and not exists (select 1 from public.reseller_category_plans w
                          where w.reseller_id = q.reseller_id and w.category_id is not distinct from q.category_id
                            and w.state = 'proposed')
       order by q.reseller_id, q.category_id
    loop
      perform public.reseller_insert_proposal(v_row.reseller_id, v_row.category_id, v_id, current_date,
        'New version of ' || v_old.id || '.');
      v_proposed := v_proposed + 1;
    end loop;
    return jsonb_build_object('id', v_id, 'versioned', true, 'from', v_old.id, 'proposed', v_proposed);
  end if;

  for v_row in
    select q.partner_id, q.category_id from public.partner_category_plans q
     where q.plan_id = v_old.id and q.state = 'accepted'
       and (v_cat is null or v_cat = q.category_id)
       and not exists (select 1 from public.partner_category_plans w
                        where w.partner_id = q.partner_id and w.category_id = q.category_id
                          and w.state = 'proposed')
     order by q.partner_id, q.category_id
  loop
    perform public.commission_insert_proposal(
      v_row.partner_id, v_row.category_id, v_id,
      case when public.commission_partner_agreed(v_row.partner_id) then current_date end,
      'New version of ' || v_old.id || '.');
    v_proposed := v_proposed + 1;
  end loop;

  return jsonb_build_object('id', v_id, 'versioned', true, 'from', v_old.id, 'proposed', v_proposed);
end $$;

revoke all on function public.save_commission_plan(jsonb) from public, anon;
grant execute on function public.save_commission_plan(jsonb) to authenticated;

/* Latest copy: 20261213100000_commission_agreed_per_category.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs settlement in full (require_capability, after the persona check). */
create or replace function public.retire_commission_plan(p_id text, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<rp>>
declare
  v_plan public.commission_plans%rowtype;
  v_row  record;
  v_n    integer := 0;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace retires commission plans.' using errcode = '42501';
  end if;
  perform public.require_capability('settlement', 'full');
  if coalesce(btrim(p_note), '') = '' then
    raise exception 'Say why the plan is retired.';
  end if;
  select * into v_plan from public.commission_plans x where x.id = p_id for update;
  if not found then
    raise exception 'There is no plan %.', coalesce(p_id, '(no id)');
  end if;
  if v_plan.retired_at is not null then
    raise exception '% is already retired.', v_plan.id;
  end if;

  update public.commission_plans x
     set retired_at = now(), retired_by = public.requirement_actor()
   where x.id = v_plan.id;
  perform public.commission_audit('Commission plan retired', v_plan.id, 'offered', 'retired: ' || btrim(p_note), 'warning');

  for v_row in
    select q.id, q.partner_id, q.category_id from public.partner_category_plans q
     where q.plan_id = v_plan.id and q.state = 'proposed'
  loop
    update public.partner_category_plans q
       set state = 'withdrawn', withdrawn_by = public.requirement_actor(), withdrawn_at = now(),
           withdraw_note = 'The plan was retired: ' || btrim(p_note)
     where q.id = v_row.id;
    perform public.commission_audit('Commission proposal withdrawn', v_row.partner_id || '/' || v_row.category_id,
      v_plan.id || ' proposed', 'withdrawn: the plan was retired');
    v_n := v_n + 1;
  end loop;

  return jsonb_build_object('id', v_plan.id, 'retired', true, 'withdrawn', v_n);
end $$;

revoke all on function public.retire_commission_plan(text, text) from public, anon;
grant execute on function public.retire_commission_plan(text, text) to authenticated;

/* Latest copy: 20261213100000_commission_agreed_per_category.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs settlement in full (require_capability, after the persona check). */
create or replace function public.withdraw_category_plan(p_id text, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<wd>>
declare
  v_row public.partner_category_plans%rowtype;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace withdraws a proposal.' using errcode = '42501';
  end if;
  perform public.require_capability('settlement', 'full');
  if coalesce(btrim(p_note), '') = '' then
    raise exception 'Say why the proposal is withdrawn. The seller sees it.';
  end if;
  select * into v_row from public.partner_category_plans q where q.id = p_id for update;
  if not found then
    raise exception 'There is no proposal %.', coalesce(p_id, '(no id)');
  end if;
  if v_row.state <> 'proposed' then
    raise exception 'Only a proposal still waiting can be withdrawn; this one is %.', v_row.state;
  end if;
  update public.partner_category_plans q
     set state = 'withdrawn', withdrawn_by = public.requirement_actor(), withdrawn_at = now(),
         withdraw_note = btrim(p_note)
   where q.id = v_row.id;
  perform public.commission_audit('Commission proposal withdrawn', v_row.partner_id || '/' || v_row.category_id,
    v_row.plan_id || ' proposed', 'withdrawn: ' || btrim(p_note));
  return jsonb_build_object('id', v_row.id, 'state', 'withdrawn');
end $$;

revoke all on function public.withdraw_category_plan(text, text) from public, anon;
grant execute on function public.withdraw_category_plan(text, text) to authenticated;

/* Latest copy: 20261213100000_commission_agreed_per_category.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs settlement in full (require_capability, after the persona check). */
create or replace function public.waive_category_plans(p_partner text, p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<wv>>
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace waives the commission agreement.' using errcode = '42501';
  end if;
  perform public.require_capability('settlement', 'full');
  if coalesce(btrim(p_reason), '') = '' then
    raise exception 'A waiver needs a reason.';
  end if;
  if not exists (select 1 from public.partners pt where pt.id = p_partner) then
    raise exception 'There is no seller %.', coalesce(p_partner, '(no id)');
  end if;
  insert into public.commission_agreement_waivers
    (partner_id, reason, waived_by, waived_uid, waived_at, confirmed_by, confirmed_uid, confirmed_at)
  values (p_partner, btrim(p_reason), public.requirement_actor(), auth.uid(), now(), null, null, null)
  on conflict (partner_id) do update
    set reason = excluded.reason, waived_by = excluded.waived_by, waived_uid = excluded.waived_uid,
        waived_at = excluded.waived_at, confirmed_by = null, confirmed_uid = null, confirmed_at = null;
  perform public.commission_audit('Commission agreement waiver asked for', p_partner, null,
    btrim(p_reason) || ' (waiting for a second operator to confirm)', 'warning');
  return jsonb_build_object('partner_id', p_partner, 'waived', true, 'confirmed', false);
end $$;

revoke all on function public.waive_category_plans(text, text) from public, anon;
grant execute on function public.waive_category_plans(text, text) to authenticated;

/* Latest copy: 20261213100000_commission_agreed_per_category.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs settlement in full (require_capability, after the persona check). */
create or replace function public.confirm_commission_waiver(p_partner text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<cw>>
declare
  v_w public.commission_agreement_waivers%rowtype;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace confirms a commission waiver.' using errcode = '42501';
  end if;
  perform public.require_capability('settlement', 'full');
  select * into v_w from public.commission_agreement_waivers w where w.partner_id = p_partner for update;
  if not found then
    raise exception 'No commission waiver is asked for %.', coalesce(p_partner, '(no id)');
  end if;
  if v_w.confirmed_at is not null then
    raise exception 'The commission waiver for % is already confirmed.', p_partner;
  end if;
  if auth.uid() is null or auth.uid() is not distinct from v_w.waived_uid then
    raise exception 'A waiver is confirmed by a second operator, not the one who asked for it.' using errcode = '42501';
  end if;
  update public.commission_agreement_waivers w
     set confirmed_by = public.requirement_actor(), confirmed_uid = auth.uid(), confirmed_at = now()
   where w.partner_id = p_partner;
  perform public.commission_audit('Commission agreement waiver confirmed', p_partner,
    'asked for by ' || v_w.waived_by, v_w.reason, 'warning');
  return jsonb_build_object('partner_id', p_partner, 'confirmed', true);
end $$;

revoke all on function public.confirm_commission_waiver(text) from public, anon;
grant execute on function public.confirm_commission_waiver(text) to authenticated;

/* Latest copy: 20261213100000_commission_agreed_per_category.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs settlement in full (require_capability, after the persona check). */
create or replace function public.revoke_commission_waiver(p_partner text, p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<rw>>
declare
  v_w public.commission_agreement_waivers%rowtype;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace revokes a commission waiver.' using errcode = '42501';
  end if;
  perform public.require_capability('settlement', 'full');
  if coalesce(btrim(p_reason), '') = '' then
    raise exception 'Say why the waiver is revoked.';
  end if;
  select * into v_w from public.commission_agreement_waivers w where w.partner_id = p_partner for update;
  if not found then
    raise exception 'There is no commission waiver for %.', coalesce(p_partner, '(no id)');
  end if;
  delete from public.commission_agreement_waivers w where w.partner_id = p_partner;
  perform public.commission_audit('Commission agreement waiver revoked', p_partner,
    v_w.reason || case when v_w.confirmed_at is null then ' (unconfirmed)' else ' (confirmed by ' || v_w.confirmed_by || ')' end,
    'revoked: ' || btrim(p_reason), 'warning');
  return jsonb_build_object('partner_id', p_partner, 'revoked', true);
end $$;

revoke all on function public.revoke_commission_waiver(text, text) from public, anon;
grant execute on function public.revoke_commission_waiver(text, text) to authenticated;

/* Latest copy: 20261225100000_channel_reseller_sales.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs settlement in full (require_capability, after the persona check). */
create or replace function public.withdraw_reseller_plan(p_id text, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<wrp>>
declare
  v_row record;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception using errcode = '42501', message = 'Only the marketplace withdraws a reseller proposal.';
  end if;
  perform public.require_capability('settlement', 'full');
  if coalesce(btrim(p_note), '') = '' then
    raise exception using errcode = '22023', message = 'Say why the proposal is withdrawn. The reseller sees it.';
  end if;
  select q.id, q.state, q.reseller_id, q.category_id, q.plan_id into v_row
    from public.reseller_category_plans q where q.id = p_id for update;
  if v_row.id is null or v_row.state <> 'proposed' then
    raise exception using errcode = '22023', message = 'Only a proposal still waiting can be withdrawn.';
  end if;
  update public.reseller_category_plans q
     set state = 'withdrawn', withdrawn_by = public.requirement_actor(), withdrawn_at = now(), withdraw_note = btrim(p_note)
   where q.id = v_row.id;
  perform public.reseller_audit('Reseller plan withdrawn', v_row.reseller_id || '/' || coalesce(v_row.category_id, 'all categories'),
    v_row.plan_id || ' proposed', 'withdrawn: ' || btrim(p_note));
  return jsonb_build_object('id', v_row.id, 'state', 'withdrawn');
end wrp $$;

revoke all on function public.withdraw_reseller_plan(text, text) from public, anon;
grant execute on function public.withdraw_reseller_plan(text, text) to authenticated;

/* Latest copy: 20261128200000_bill_sections_and_bill_adverts.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs billing in full (require_capability, after the persona check). */
create or replace function public.move_bill_section(p_section text, p_dir integer)
returns void language plpgsql security definer set search_path = public as $$
<<mv>>
declare
  v_me    public.invoice_sections;
  v_other public.invoice_sections;
  v_pos   integer;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace operator can change the bill sections.' using errcode = '42501';
  end if;
  perform public.require_capability('billing', 'full');
  if p_dir not in (-1, 1) then
    raise exception 'A section moves one place up or down.';
  end if;
  select * into mv.v_me from public.invoice_sections s where s.id = p_section and not s.custom;
  if mv.v_me.id is null then
    raise exception '% is not a built-in section.', p_section;
  end if;
  if p_dir = -1 then
    select * into mv.v_other from public.invoice_sections s
     where not s.custom and s.sort_order < mv.v_me.sort_order
     order by s.sort_order desc limit 1;
  else
    select * into mv.v_other from public.invoice_sections s
     where not s.custom and s.sort_order > mv.v_me.sort_order
     order by s.sort_order limit 1;
  end if;
  if mv.v_other.id is null then
    raise exception '% is already at that end of the list.', mv.v_me.label;
  end if;
  if (coalesce(mv.v_me.anchor, '') = 'top') <> (coalesce(mv.v_other.anchor, '') = 'top') then
    raise exception 'The masthead and the parties block open every document, so nothing moves past them.';
  end if;
  if (mv.v_me.anchor = 'after' and mv.v_other.id = 'summary')
     or (mv.v_other.anchor = 'after' and mv.v_me.id = 'summary') then
    raise exception 'A fiscal stamp or a payment slip follows the total it refers to.';
  end if;

  mv.v_pos := mv.v_me.sort_order;
  update public.invoice_sections s set sort_order = mv.v_other.sort_order where s.id = mv.v_me.id;
  update public.invoice_sections s set sort_order = mv.v_pos where s.id = mv.v_other.id;
end $$;

revoke all on function public.move_bill_section(text, integer) from public, anon;
grant execute on function public.move_bill_section(text, integer) to authenticated;

/* Latest copy: 20261215100000_personal_data_masked_by_role.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs billing in full (require_capability, after the persona check). */
create or replace function public.save_bill_section(
  p_section text, p_label text, p_note text, p_audiences text[], p_rule text,
  p_add_to_templates boolean default false)
returns jsonb language plpgsql security definer set search_path = public as $$
<<sv>>
declare
  v_sec   public.invoice_sections;
  v_added text[] := array[]::text[];
  v_actor text;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace operator can change the bill sections.' using errcode = '42501';
  end if;
  perform public.require_capability('billing', 'full');
  select * into sv.v_sec from public.invoice_sections s where s.id = p_section for update;
  if sv.v_sec.id is null then
    raise exception '% is not a section.', p_section;
  end if;
  if sv.v_sec.custom then
    raise exception 'That section belongs to one template. Edit it on the template.';
  end if;
  if p_rule is null then
    raise exception 'Say whether the section is mandatory or optional. A rule cannot be left empty.';
  end if;
  if p_rule not in ('statutory', 'mandatory', 'optional') then
    raise exception 'A section is required by law, mandatory or optional.';
  end if;

  if p_rule = 'mandatory' and coalesce(p_add_to_templates, false) then
    sv.v_added := public.add_section_to_templates(p_section, p_audiences);
  end if;

  update public.invoice_sections s
     set label = trim(p_label), note = coalesce(trim(p_note), ''),
         audiences = p_audiences, rule = p_rule
   where s.id = p_section;

  if array_length(sv.v_added, 1) > 0 then
    sv.v_actor := coalesce(public.operator_actor_name(), 'Marketplace operations');
    insert into public.operator_audit_log
      (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
    values
      ('AUD-BSEC-' || replace(gen_random_uuid()::text, '-', ''), now(), sv.v_actor, 'Marketplace operations',
       'Bill section added to templates', 'invoice_sections:' || p_section, 'Billing', 'info',
       null, format('Made mandatory and added to %s', array_to_string(sv.v_added, ', ')), 'success');
  end if;

  return jsonb_build_object('added', to_jsonb(sv.v_added));
end $$;

revoke all on function public.save_bill_section(text, text, text, text[], text, boolean) from public, anon;
grant execute on function public.save_bill_section(text, text, text, text[], text, boolean) to authenticated;

/* Latest copy: 20261128200000_bill_sections_and_bill_adverts.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs billing in full (require_capability, after the persona check). */
create or replace function public.save_template(p_template jsonb, p_sections text[])
returns jsonb language plpgsql security definer set search_path = public as $$
<<st>>
declare
  v_id    text;
  v_aud   text;
  v_park  integer;
  v_base  integer;
  v_n     integer;
  v_bad   text;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace operator can edit bill templates.' using errcode = '42501';
  end if;
  perform public.require_capability('billing', 'full');
  if p_sections is null or array_length(p_sections, 1) is null then
    raise exception 'A template needs sections.';
  end if;

  v_id := nullif(trim(coalesce(p_template ->> 'id', '')), '');
  if v_id is null then
    v_id := 'BT-' || upper(substr(md5(clock_timestamp()::text || random()::text), 1, 5));
  end if;

  if exists (select 1 from public.invoice_templates t where t.id = st.v_id) then
    update public.invoice_templates t set
      name             = coalesce(p_template ->> 'name', t.name),
      audience         = coalesce(p_template ->> 'audience', t.audience),
      doc_title        = coalesce(p_template ->> 'doc_title', t.doc_title),
      accent           = coalesce(p_template ->> 'accent', t.accent),
      note             = coalesce(p_template ->> 'note', t.note),
      numbering        = coalesce(p_template ->> 'numbering', t.numbering),
      next_seq         = coalesce((p_template ->> 'next_seq')::integer, t.next_seq),
      date_format      = coalesce(p_template ->> 'date_format', t.date_format),
      tax_label        = coalesce(p_template ->> 'tax_label', t.tax_label),
      rounding         = coalesce(p_template ->> 'rounding', t.rounding),
      language         = coalesce(p_template ->> 'language', t.language),
      logo             = coalesce((p_template ->> 'logo')::boolean, t.logo),
      show_order_lines = coalesce((p_template ->> 'show_order_lines')::boolean, t.show_order_lines),
      remittance       = coalesce(p_template ->> 'remittance', t.remittance),
      footer           = coalesce(p_template ->> 'footer', t.footer),
      updated_by       = coalesce(p_template ->> 'updated_by', t.updated_by),
      updated_on       = coalesce((p_template ->> 'updated_on')::date, current_date)
     where t.id = st.v_id;
  else
    insert into public.invoice_templates
      (id, name, audience, doc_title, accent, note, system, numbering, next_seq, date_format, tax_label,
       rounding, language, logo, show_order_lines, remittance, footer, updated_by, updated_on, sort_order)
    values
      (st.v_id, p_template ->> 'name', p_template ->> 'audience', p_template ->> 'doc_title',
       coalesce(p_template ->> 'accent', '#0D47A1'), coalesce(p_template ->> 'note', ''), false,
       p_template ->> 'numbering', coalesce((p_template ->> 'next_seq')::integer, 1),
       coalesce(p_template ->> 'date_format', 'DD MMM YYYY'), coalesce(p_template ->> 'tax_label', 'Tax'),
       coalesce(p_template ->> 'rounding', 'Half up, 2 decimal places'), coalesce(p_template ->> 'language', 'English'),
       coalesce((p_template ->> 'logo')::boolean, true), coalesce((p_template ->> 'show_order_lines')::boolean, true),
       coalesce(p_template ->> 'remittance', ''), coalesce(p_template ->> 'footer', ''),
       p_template ->> 'updated_by', coalesce((p_template ->> 'updated_on')::date, current_date),
       coalesce((p_template ->> 'sort_order')::integer, 90));
  end if;

  select t.audience into st.v_aud from public.invoice_templates t where t.id = st.v_id;

  /* Every section exists, is not another template's own, and is offered to
     this audience: a payment slip on a self-billing invoice asks the seller
     to pay us. */
  select string_agg(x, ', ') into st.v_bad
    from unnest(p_sections) x
   where not exists (select 1 from public.invoice_sections s
                      where s.id = x
                        and (not s.custom or s.owner_template = st.v_id)
                        and (st.v_aud = 'any' or st.v_aud = any (s.audiences)));
  if st.v_bad is not null then
    raise exception 'These sections cannot go on a % template: %.', st.v_aud, st.v_bad;
  end if;

  delete from public.invoice_template_sections ts
   where ts.template_id = st.v_id and not (ts.section_id = any (p_sections));

  select coalesce(max(ts.sort_order), 0) + 1000 into st.v_park
    from public.invoice_template_sections ts where ts.template_id = st.v_id;
  insert into public.invoice_template_sections (template_id, section_id, sort_order)
  select st.v_id, u.x, st.v_park + u.n::integer
    from unnest(p_sections) with ordinality u(x, n)
   where not exists (select 1 from public.invoice_template_sections ts
                      where ts.template_id = st.v_id and ts.section_id = u.x)
   order by u.n;

  select greatest(coalesce(max(ts.sort_order), 0), st.v_park + array_length(p_sections, 1)) + 1000 into st.v_base
    from public.invoice_template_sections ts where ts.template_id = st.v_id;
  /* An integer FOR declares its own variable: a label-qualified name here
     would be a new variable called "st.v_n", and the body's st.v_n the
     outer, null one. So a plain loop variable. */
  for i_pos in reverse array_length(p_sections, 1) .. 1 loop
    update public.invoice_template_sections ts set sort_order = st.v_base + i_pos
     where ts.template_id = st.v_id and ts.section_id = p_sections[i_pos];
  end loop;
  for i_pos in 1 .. array_length(p_sections, 1) loop
    update public.invoice_template_sections ts set sort_order = i_pos
     where ts.template_id = st.v_id and ts.section_id = p_sections[i_pos];
  end loop;

  set constraints public.invoice_templates_mandatory, public.invoice_template_sections_mandatory immediate;
  return jsonb_build_object('id', st.v_id);
end $$;

revoke all on function public.save_template(jsonb, text[]) from public, anon;
grant execute on function public.save_template(jsonb, text[]) to authenticated;

/* Latest copy: 20261128100000_followups_for_specs_13_14_17.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs billing in full (require_capability, after the persona check). */
create or replace function public.mark_provider_refund_done(p_attempt_id text, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<mr>>
declare
  a      public.payment_attempts%rowtype;
  v_note text := nullif(trim(coalesce(p_note, '')), '');
  v_by   text;
  v_at   timestamptz := now();
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace marks a refund done at the provider.';
  end if;
  perform public.require_capability('billing', 'full');
  if v_note is null then
    raise exception 'Say how it was refunded. Marking a refund done at the provider needs a note.';
  end if;

  select * into a from public.payment_attempts pa where pa.id = p_attempt_id for update;
  if not found then
    raise exception 'There is no payment %.', coalesce(p_attempt_id, '(no id)');
  end if;
  if a.refunded_at is not null then
    raise exception 'Payment % was already marked refunded at the provider on %.',
      a.reference, to_char(a.refunded_at, 'DD Mon YYYY');
  end if;
  if not a.refund_due then
    raise exception 'Payment % has no refund due at the provider.', a.reference;
  end if;

  v_by := public.risk_operator_name();

  update public.payment_attempts pa
     set refund_due = false, refunded_at = mr.v_at, refunded_by = mr.v_by, refund_note = mr.v_note
   where pa.id = a.id;

  insert into public.operator_audit_log
    (id, when_ts, actor, role, action, object, category, severity, before_val, after_val, outcome)
  values
    (format('AUD-%s-%s', to_char(clock_timestamp(), 'YYYYMMDDHH24MISSUS'), substr(md5(random()::text), 1, 6)),
     v_at, v_by, 'Marketplace operations', 'Marked a refund done at the provider', a.reference, 'Settlement', 'info',
     format('Refund due at the provider: %s %s', a.amount, a.currency),
     format('Refunded at the provider — %s', v_note), 'success');

  return jsonb_build_object('id', a.id, 'reference', a.reference,
                            'refunded_at', v_at, 'refunded_by', v_by, 'note', v_note);
end $$;

revoke all on function public.mark_provider_refund_done(text, text) from public, anon;
grant execute on function public.mark_provider_refund_done(text, text) to authenticated;

/* Latest copy: 20261221100000_escrow_order_protection.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs billing in full (require_capability, after the persona check); its `when others` now re-raises 42703, 42883, 42P01, 42804 and 42702 first (house rule). */
create or replace function public.decide_protection_dispute(p_id text, p_outcome text, p_refunds jsonb, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<dpd>>
declare
  v_state   text;
  v_dsp     text;
  v_kind    text;
  v_order   uuid;
  v_ref     text;
  v_part    text;
  v_partner text;
  v_account text;
  v_market  text;
  v_cur     text;
  v_reason  text;
  v_user    uuid;
  v_seller  text;
  v_claim   text;
  v_detail  text;
  v_note    text := btrim(coalesce(p_note, ''));
  v_actor   text := public.requirement_actor();
  v_terms   record;
  v_days    integer;
  v_it      record;
  v_amt     numeric;
  v_total   numeric := 0;
  v_k       integer := 0;
  v_given   jsonb := '{}'::jsonb;
  v_e       jsonb;
  v_res     jsonb := null;
  v_dropped integer := 0;
  v_outcome text := p_outcome;
  v_full    boolean := true;
  v_prod    record;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception using errcode = '42501', message = 'Only the marketplace decides buyer protection.';
  end if;
  perform public.require_capability('billing', 'full');
  if p_outcome is null or p_outcome not in ('upheld_seller', 'refunded', 'partial', 'redelivered') then
    raise exception using errcode = '22023',
      message = 'Decide it one of four ways: release to the seller, refund in full, refund in part, or send again.';
  end if;
  if v_note = '' then
    raise exception using errcode = '22023', message = 'Say why. The buyer and the seller both read the decision.';
  end if;
  select pr.state, pr.dispute_id, pr.kind, pr.order_id, pr.order_ref, pr.part_id, pr.partner_id, pr.account_id,
         pr.market, pr.currency, pr.reason
    into v_state, v_dsp, v_kind, v_order, v_ref, v_part, v_partner, v_account, v_market, v_cur, v_reason
    from public.order_protection pr where pr.id = p_id;
  if v_state is distinct from 'disputed' or v_dsp is null
     or not exists (select 1 from public.disputes d where d.id = dpd.v_dsp and d.status not in ('resolved', 'rejected')) then
    raise exception using errcode = '22023', message = format('%s has no open dispute to decide.', coalesce(p_id, 'That protection'));
  end if;

  /* The amounts given, per item, checked against the scope. */
  if p_outcome = 'partial' then
    if p_refunds is null or jsonb_typeof(p_refunds) <> 'array' then
      raise exception using errcode = '22023', message = 'Give the amount to refund for at least one item.';
    end if;
    for v_e in select x.value from jsonb_array_elements(p_refunds) as x(value) loop
      if jsonb_typeof(v_e) <> 'object' or coalesce(v_e ->> 'item', '') = '' then
        raise exception using errcode = '22023', message = 'Each refund names an item and an amount.';
      end if;
      begin
        v_amt := round((v_e ->> 'amount')::numeric, 2);
      exception
      when undefined_column or undefined_function or undefined_table or datatype_mismatch or ambiguous_column then raise;
      when others then
        raise exception using errcode = '22023', message = format('%s is not an amount.', coalesce(v_e ->> 'amount', 'Nothing'));
      end;
      if v_amt is null or v_amt < 0 then
        raise exception using errcode = '22023', message = 'A refund amount is 0 or more.';
      end if;
      v_given := v_given || jsonb_build_object(v_e ->> 'item', v_amt);
    end loop;
    for v_it in select x.item_id, x.total from public.protection_items_of(p_id) x loop
      v_amt := coalesce((v_given ->> v_it.item_id::text)::numeric, 0);
      if v_amt > v_it.total then
        raise exception using errcode = '22023',
          message = format('%s is more than the item cost (%s %s).', v_amt, v_cur, v_it.total);
      end if;
      v_total := v_total + v_amt;
      if v_amt < v_it.total then
        v_full := false;
      end if;
    end loop;
    if exists (select 1 from jsonb_object_keys(v_given) k(item)
                where not exists (select 1 from public.protection_items_of(p_id) x where x.item_id::text = k.item)) then
      raise exception using errcode = '22023', message = 'A refund names an item this protection does not cover.';
    end if;
    if v_total <= 0 then
      raise exception using errcode = '22023', message = 'A part refund refunds something on at least one item.';
    end if;
    /* A product on more than one line: every refund on it lands on its first
       line (apply_refund_to_settlement), so together they are at most that
       line's cost, or the line would pay out less than nothing. */
    for v_prod in
      select x.product_id, max(x.product_name) as name,
             sum(coalesce((v_given ->> x.item_id::text)::numeric, 0)) as given,
             (array_agg(x.total order by 'SL-O-' || replace(x.item_id::text, '-', '')))[1] as first_total
        from public.protection_items_of(p_id) x
       group by x.product_id having count(*) > 1
    loop
      if v_prod.given > v_prod.first_total then
        raise exception using errcode = '22023',
          message = format('%s is on more than one line, and its refunds are taken from the first (%s %s). Refund at most that, or refund in full.',
                           v_prod.name, v_cur, v_prod.first_total);
      end if;
    end loop;
    /* Every item refunded in full is a refund in full: nothing was sold. */
    if v_full then
      v_outcome := 'refunded';
    end if;
  end if;

  select o.user_id into v_user from public.orders o where o.id = dpd.v_order;
  select pt.name into v_seller from public.partners pt where pt.id = dpd.v_partner;
  select d.claimant, d.detail into v_claim, v_detail from public.disputes d where d.id = dpd.v_dsp;

  perform set_config('protection.deciding', 'on', true);

  /* The refund rows, in their own statements. */
  if v_outcome in ('refunded', 'partial') then
    for v_it in select x.item_id, x.product_id, x.product_name, x.category_id, x.total
                  from public.protection_items_of(p_id) x loop
      if v_outcome = 'refunded' then
        v_amt := v_it.total;
      else
        v_amt := coalesce((v_given ->> v_it.item_id::text)::numeric, 0);
      end if;
      continue when v_amt <= 0;
      v_k := v_k + 1;
      insert into public.refunds
        (id, order_ref, product_id, item, category_id, partner_id, seller, first_party, customer, buyer_type,
         user_id, account_id, amount, refunded, currency, reason, detail, requested, decider, sla_due, state,
         decided_on, decided_by, decision_note, protection_id)
      values
        ('RF-' || p_id || '-' || v_k, v_ref, v_it.product_id, v_it.product_name, v_it.category_id, v_partner,
         coalesce(v_seller, v_partner), false, coalesce(v_claim, 'The buyer'),
         case when v_account is not null then 'enterprise' else 'consumer' end,
         v_user, v_account, v_it.total, v_amt, v_cur, coalesce(v_reason, 'faulty'),
         coalesce(v_detail, 'Raised under buyer protection.'), current_date, 'marketplace', current_date,
         case when v_amt >= v_it.total then 'refunded' else 'partial' end,
         current_date, v_actor, v_note, p_id)
      on conflict (id) do nothing;
    end loop;
  end if;

  update public.disputes d
     set status = 'resolved', outcome = v_outcome, resolution = v_note, resolved_on = current_date
   where d.id = v_dsp;

  if v_outcome = 'refunded' then
    update public.order_protection pr
       set state = 'refunded', decided_by = v_actor, note = v_note, updated_at = now()
     where pr.id = p_id;
  elsif v_outcome = 'redelivered' then
    select * into v_terms from public.protection_terms_for(v_market);
    if v_kind = 'shipped' then
      v_days := v_terms.o_shipped;
    else
      v_days := v_terms.o_activated;
    end if;
    v_days := greatest(coalesce(v_days, 0), 1);
    update public.order_protection pr
       set state = 'protected', protected_until = greatest(current_date + dpd.v_days, pr.fulfilled_on),
           decided_by = v_actor, note = v_note, updated_at = now()
     where pr.id = p_id;
  end if;
  perform set_config('protection.deciding', 'off', true);

  /* The lines and the money, in their own statements. */
  if v_outcome in ('upheld_seller', 'partial') then
    v_res := public.release_order_protection(p_id, 'decision', v_actor);
    update public.order_protection pr set note = v_note where pr.id = p_id;
  elsif v_outcome = 'refunded' then
    v_dropped := public.drop_dead_held_lines(v_part, v_order);
  elsif v_part is not null then
    perform public.settlement_try('part', v_part);
  else
    perform public.settlement_try('order', v_order::text);
  end if;

  perform public.notify_protection('protection.decided', p_id);
  return jsonb_build_object('id', p_id, 'outcome', v_outcome, 'dispute_id', v_dsp, 'refunds', v_k,
                            'dropped', v_dropped, 'written', coalesce(v_res -> 'written', '0'::jsonb));
end dpd $$;

revoke all on function public.decide_protection_dispute(text, text, jsonb, text) from public, anon;
grant execute on function public.decide_protection_dispute(text, text, jsonb, text) to authenticated;

/* Latest copy: 20261231200000_the_audit_log_is_written_by_the_server.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs billing in full (require_capability, after the persona check). */
create or replace function public.release_credit_hold(p_req text, p_who text, p_why text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare req record; v_ref text;
begin
  if current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace releases a credit hold.';
  end if;
  perform public.require_capability('billing', 'full');
  p_who := public.server_actor(p_who);
  if coalesce(trim(p_why), '') = '' then
    return jsonb_build_object('ok', false, 'why',
      'Say what the release is against. A hold lifted for no recorded reason is a limit that does not exist.');
  end if;

  update public.enterprise_requisitions
     set credit_hold = false,
         credit_note = coalesce(credit_note, '')
                       || format(' Released by %s on %s: %s', p_who, current_date, p_why)
   where id = p_req and credit_hold
   returning * into req;

  if req.id is null then
    return jsonb_build_object('ok', false, 'why', 'No such requisition, or it is not held.');
  end if;

  /* The order the hold was stopping. Only for an approval that already happened
     — releasing a hold is not an approval and must not become one. */
  if req.state = 'approved' then
    v_ref := public.place_requisition_order(p_req);
    return jsonb_build_object('ok', true, 'order_ref', v_ref,
      'why', format('%s released and %s has gone to the seller.', p_req, v_ref));
  end if;

  return jsonb_build_object('ok', true,
    'why', format('%s released. It still needs approving before anything is ordered.', p_req));
end $$;

revoke all on function public.release_credit_hold(text, text, text) from public, anon;
grant execute on function public.release_credit_hold(text, text, text) to authenticated;

/* Latest copy: 20261113600000_orders_and_accounts_are_scored_for_risk.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs billing in full (require_capability, after the persona check). */
create or replace function public.decide_held_order(p_order_ref text, p_decision text, p_note text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<dh>>
declare
  o         public.orders%rowtype;
  v_note    text := nullif(trim(coalesce(p_note, '')), '');
  v_by      text;
  v_n       integer := 0;
  v_total   numeric := 0;
  v_status  text;
  v_prior   text;
  l         record;
  v_weight  numeric;
  v_lines   integer;
  v_left    numeric;
  v_k       integer := 0;
  v_amt     numeric;
  v_com     integer := 0;
  v_subs    integer := 0;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace decides a held order.';
  end if;
  perform public.require_capability('billing', 'full');
  if p_decision is null or p_decision not in ('release', 'cancel') then
    raise exception 'A held order is released or cancelled, not %.', coalesce(p_decision, 'left undecided');
  end if;
  if v_note is null then
    raise exception 'Say why. A decision on a held order needs a note.';
  end if;

  select * into o from public.orders x where x.order_ref = p_order_ref for update;
  if not found then
    raise exception 'There is no order %.', coalesce(p_order_ref, '(no reference)');
  end if;
  if o.status is distinct from 'held' then
    raise exception '% is not held (it is %), so there is nothing to decide.', o.order_ref, coalesce(o.status, 'without a status');
  end if;
  select r.decision into v_prior from public.order_risk r where r.order_id = o.id;
  if v_prior is not null then
    raise exception '% was already % by the marketplace. A held order is decided once.', o.order_ref, v_prior;
  end if;

  v_by := public.risk_operator_name();

  perform set_config('aventa.risk_decision', 'on', true);
  if p_decision = 'release' then
    update public.orders x set status = 'placed' where x.id = o.id;
    v_status := 'placed';
  else
    update public.orders x set status = 'cancelled' where x.id = o.id;
    v_status := 'cancelled';

    /* Nothing more goes to the network for it. */
    with stopped as (
      update public.com_order c
         set state = 'cancelled', next_attempt_at = null,
             note = 'Cancelled by the marketplace after a fraud review.'
       where c.order_ref = o.order_ref and c.state not in ('completed', 'cancelled')
      returning c.id
    )
    insert into public.com_event (id, com_order, kind, state, detail)
    select s.id || '-FR', s.id, 'state-change', 'cancelled', 'Cancelled by the marketplace after a fraud review.'
      from stopped s
    on conflict (id) do nothing;
    get diagnostics v_com = row_count;

    /* Nor is anything renewed for it. */
    delete from public.subscriptions sb
     where sb.ref = o.order_ref
       and sb.user_id is not distinct from o.user_id
       and not exists (select 1 from public.subscription_charge sc where sc.subscription_id = sb.id);
    get diagnostics v_subs = row_count;
    update public.subscriptions sb
       set status = 'cancelled', auto_renew = false
     where sb.ref = o.order_ref
       and sb.user_id is not distinct from o.user_id
       and sb.status = 'active';

    /* What was paid, shared out by the lines' weight. */
    select coalesce(sum(i.price * i.quantity), 0), count(*) into v_weight, v_lines
      from public.order_items i
     where i.order_id = o.id and i.price * i.quantity > 0;
    v_left := round(coalesce(o.total, 0), 2);

    for l in
      select i.product_id, i.product_name, p.category_id, p.partner_id,
             coalesce(p.seller, 'Aventa Telecom') as seller,
             i.price * i.quantity as weight
        from public.order_items i
        left join public.products p on p.id = i.product_id
       where i.order_id = o.id and i.price * i.quantity > 0
       order by i.product_id, i.id
    loop
      v_k := v_k + 1;
      if v_k = v_lines then
        v_amt := v_left;
      else
        v_amt := least(round(round(coalesce(o.total, 0), 2) * l.weight / v_weight, 2), v_left);
      end if;
      continue when v_amt <= 0;

      insert into public.refunds
        (id, order_ref, product_id, item, category_id, partner_id, seller, first_party,
         customer, buyer_type, user_id, amount, currency, reason, detail,
         requested, decider, sla_due, state, decided_on, decided_by, decision_note)
      values
        (format('RFN-FR-%s-%s', regexp_replace(o.order_ref, '^ORD-', ''), v_k),
         o.order_ref, l.product_id, l.product_name, l.category_id, l.partner_id, l.seller,
         l.partner_id is null,
         coalesce(nullif(trim(o.buyer_name), ''), 'Customer'), 'consumer', o.user_id, v_amt, o.currency,
         'cancelled', 'Cancelled by the marketplace after a fraud review.',
         current_date, 'marketplace', current_date, 'approved', current_date, v_by, 'Cancelled after a fraud review: ' || v_note);
      v_n := v_n + 1;
      v_left := v_left - v_amt;
    end loop;

    select coalesce(sum(f.amount), 0) into v_total
      from public.refunds f where f.order_ref = o.order_ref and f.id like 'RFN-FR-%';
  end if;
  perform set_config('aventa.risk_decision', 'off', true);

  insert into public.order_risk as r (order_id, score, band, reasons, scored_at, decision, decided_by, decided_at, note)
  values (o.id, 0, 'hold', '[]'::jsonb, now(),
          case when p_decision = 'release' then 'released' else 'cancelled' end, v_by, now(), v_note)
  on conflict (order_id) do update
    set decision = excluded.decision, decided_by = excluded.decided_by,
        decided_at = excluded.decided_at, note = excluded.note;

  return jsonb_build_object('order_ref', o.order_ref, 'status', v_status,
                            'refunds', v_n, 'refunded', v_total, 'currency', o.currency,
                            'pushes_cancelled', v_com, 'subscriptions_removed', v_subs);
end $$;

revoke all on function public.decide_held_order(text, text, text) from public, anon;
grant execute on function public.decide_held_order(text, text, text) to authenticated;

/* Latest copy: 20260810230000_nothing_renewed_a_subscription_when_its_date_came.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs billing in full (require_capability, after the persona check). */
create or replace function public.set_renewal_date(p_ref text, p_on date)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s public.subscriptions;
begin
  if public.current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace moves a billing date.';
  end if;
  perform public.require_capability('billing', 'full');
  select * into s from public.subscriptions where ref = p_ref;
  if s.ref is null then raise exception 'There is no subscription %.', p_ref; end if;
  if s.status <> 'active' then
    raise exception '% is %, so it has no renewal date to move.', p_ref, s.status;
  end if;
  update public.subscriptions set next_renewal = p_on where ref = p_ref;
  return jsonb_build_object('ok', true, 'ref', p_ref, 'was', s.next_renewal, 'now', p_on);
end $$;

revoke all on function public.set_renewal_date(text, date) from public, anon;
grant execute on function public.set_renewal_date(text, date) to authenticated;

/* Latest copy: 20260802260000_the_third_way_into_the_ledger.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs promotions in full (require_capability, after the persona check). */
create or replace function public.reverse_movement(p_movement text, p_why text)
returns table(ledger_id text, new_balance numeric)
language plpgsql security definer set search_path = public as $$
declare
  orig record;
  txid text;
begin
  if current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace can reverse a movement.';
  end if;
  perform public.require_capability('promotions', 'full');
  if coalesce(btrim(p_why), '') = '' then
    raise exception 'Say why it is being reversed. An unexplained correction to somebody''s points is the one nobody can defend afterwards.';
  end if;

  select * into orig from loyalty_ledger where id = p_movement;
  if orig is null then raise exception 'No such movement: %', p_movement; end if;

  if exists (select 1 from loyalty_ledger where ref = p_movement and type = 'reverse') then
    raise exception '% has already been reversed.', p_movement;
  end if;

  txid := 'LTX-REV-' || to_char(clock_timestamp(), 'YYMMDDHH24MISSMS');

  /* The original's currency, carried rather than looked up. A reversal is the
     same money going the other way; deriving it from the member again would let
     the two disagree if a member were ever re-denominated. */
  insert into loyalty_ledger (id, member, when_date, type, points, ref, rule_id,
                              funder, seller_id, value, note, user_id, currency)
  values (txid, orig.member, to_char(current_date, 'DD Mon YYYY'), 'reverse',
          -orig.points, orig.id, orig.rule_id, orig.funder, orig.seller_id,
          orig.value, 'Reversal of ' || orig.id || ' — ' || btrim(p_why), orig.user_id,
          orig.currency);

  return query
    select txid, (select balance from loyalty_members where id = orig.member);
end $$;

revoke all on function public.reverse_movement(text, text) from public, anon;
grant execute on function public.reverse_movement(text, text) to authenticated;

/* Latest copy: 20261112100000_an_account_buys_at_its_own_price.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs catalogue in full (require_capability, after the persona check). */
create or replace function public.set_account_price(
  p_account text, p_product text, p_currency text, p_unit_price numeric,
  p_starts_on date default current_date, p_ends_on date default null,
  p_note text default null, p_quote_line text default null)
returns text language plpgsql security definer set search_path = public as $$
declare
  v_old record;
  v_id  text;
begin
  if current_persona() is distinct from 'operator' then
    raise exception 'Only the marketplace sets an account''s prices.';
  end if;
  perform public.require_capability('catalogue', 'full');
  if p_starts_on is null or p_starts_on < current_date then
    raise exception 'A price starts today or later. Requisitions already raised were checked against the price that applied then.';
  end if;
  if p_ends_on is not null and p_ends_on < p_starts_on then
    raise exception 'A new price has to run for at least one day: it ends before it starts.';
  end if;
  if p_unit_price is null or round(p_unit_price, 2) <= 0 then
    raise exception 'An account price is more than nothing: give the price per unit.';
  end if;

  perform pg_advisory_xact_lock(hashtext('account_price|' || p_account || '|' || p_product || '|' || p_currency));

  for v_old in
    select ap.id, ap.starts_on from account_prices ap
     where ap.account_id = p_account and ap.product_id = p_product and ap.currency = p_currency
       and (ap.ends_on is null or ap.ends_on >= ap.starts_on)
       and (ap.ends_on is null or ap.ends_on >= p_starts_on)
       and ap.starts_on <= coalesce(p_ends_on, 'infinity'::date)
  loop
    update account_prices
       set ends_on = greatest(p_starts_on - 1, v_old.starts_on - 1),
           end_reason = 'Replaced by the price from ' || to_char(p_starts_on, 'DD Mon YYYY') || '.'
     where id = v_old.id;
  end loop;

  insert into account_prices (account_id, product_id, currency, unit_price, starts_on, ends_on,
                              source, quote_line_id, note)
  values (p_account, p_product, p_currency, round(p_unit_price, 2), p_starts_on, p_ends_on,
          (case when p_quote_line is null then 'negotiated' else 'quote' end), p_quote_line,
          nullif(btrim(coalesce(p_note, '')), ''))
  returning id into v_id;
  return v_id;
end $$;

revoke all on function public.set_account_price(text, text, text, numeric, date, date, text, text) from public, anon;
grant execute on function public.set_account_price(text, text, text, numeric, date, date, text, text) to authenticated;

/* Latest copy: 20260806520000_a_marketplace_that_published_an_event_api_and_had_no_events.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs developer_portal in full (require_capability, after the persona check). */
create or replace function public.issue_credential(
  p_application_id text, p_environment text, p_why text
) returns jsonb language plpgsql security definer set search_path = public, extensions as $fn$
declare
  app     record;
  secret  text;
  cred_id text;
  who     text := coalesce(current_setting('request.jwt.claims', true)::jsonb->>'email', 'the marketplace');
begin
  if coalesce(current_persona(), '') <> 'operator' then
    raise exception 'Only the marketplace can issue a credential directly.';
  end if;
  perform public.require_capability('developer_portal', 'full');
  if coalesce(trim(p_why), '') = '' then
    raise exception 'Say why this key is being issued. A credential the desk minted with no reason is one nobody can account for later.';
  end if;
  if p_environment not in ('sandbox', 'production') then
    raise exception 'A key belongs to sandbox or production, not %.', p_environment;
  end if;

  select * into app from api_applications where id = p_application_id;
  if app.id is null then raise exception 'No such application.'; end if;
  if app.status <> 'active' then
    raise exception '% is suspended. Lift the suspension before issuing it a key.', app.name;
  end if;

  /* A live key issued to an application with no approved production
     subscription is production access granted by the back door, which is the
     thing the queue exists to prevent. */
  if p_environment = 'production' and not exists (
    select 1 from operator_api_subscriptions
     where application_id = app.id and environment = 'production' and state = 'active') then
    raise exception '% holds no approved production subscription. Decide its request first.', app.name;
  end if;

  secret  := mint_secret(p_environment);
  cred_id := 'CRD-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10));
  insert into api_credentials (id, application_id, environment, client_id, secret_hash,
                               secret_prefix, secret_last4, issued_to)
  values (cred_id, app.id, p_environment,
          'cid_' || case when p_environment = 'production' then 'live' else 'sandbox' end
            || '_' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 20),
          crypt(secret, gen_salt('bf')),
          left(secret, case when p_environment = 'production' then 12 else 15 end),
          right(secret, 4), app.contact_name);

  insert into api_call_log (credential_id, application_id, environment, method, path,
                            status_code, ms, called_by)
  values (cred_id, app.id, p_environment, 'POST', '/credentials (issued by the desk: ' || trim(p_why) || ')',
          201, 0, who);

  return jsonb_build_object(
    'credential_id', cred_id, 'environment', p_environment,
    'client_id', (select client_id from api_credentials where id = cred_id),
    'client_secret', secret,
    'note', 'Issued to ' || app.name || '. Give this to ' || app.contact_email
            || ' once — it cannot be shown again.');
end $fn$;

revoke all on function public.issue_credential(text, text, text) from public, anon;
grant execute on function public.issue_credential(text, text, text) to authenticated;

/* Latest copy: 20260806360000_issuing_a_secret_you_can_only_read_once.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs developer_portal in full (require_capability, after the persona check). Its search_path is public, extensions, as 20260806400000 set it by alter function (it calls crypt and gen_salt; re-review I3). */
create or replace function public.decide_production_access(
  p_subscription_id text, p_approve boolean, p_note text
) returns jsonb language plpgsql security definer set search_path = public, extensions as $fn$
declare
  sub     record;
  secret  text;
  cred_id text;
  who     text := coalesce(current_setting('request.jwt.claims', true)::jsonb->>'email', 'the marketplace');
begin
  if coalesce(current_persona(), '') <> 'operator' then
    raise exception 'Only the marketplace decides production access.';
  end if;
  perform public.require_capability('developer_portal', 'full');
  select * into sub from operator_api_subscriptions where id = p_subscription_id;
  if sub is null then raise exception 'No such subscription.'; end if;
  if sub.state <> 'pending' then
    raise exception 'That request was already decided — it is %.', sub.state;
  end if;
  if not p_approve and coalesce(trim(p_note), '') = '' then
    raise exception 'Say why it was refused. A refusal with no reason is one the seller cannot act on.';
  end if;

  update operator_api_subscriptions
     set state = case when p_approve then 'active' else 'refused' end,
         status = case when p_approve then 'active' else 'refused' end,
         decided_at = now(), decided_by = who, decision_note = nullif(trim(p_note), ''),
         started_at = case when p_approve then now() else started_at end
   where id = p_subscription_id;

  if not p_approve then
    return jsonb_build_object('state', 'refused', 'note', 'The seller has been told, with your reason.');
  end if;

  /* Approval is what mints the live key — and only if the application has not
     already got one, because a second approval must not silently invalidate
     the key somebody is already calling with. */
  if exists (select 1 from api_credentials
              where application_id = sub.application_id and environment = 'production'
                and revoked_at is null) then
    return jsonb_build_object('state', 'active', 'note', 'Approved. This application already holds a live key.');
  end if;

  secret  := mint_secret('production');
  cred_id := 'CRD-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10));
  insert into api_credentials (id, application_id, environment, client_id, secret_hash,
                               secret_prefix, secret_last4, issued_to)
  select cred_id, sub.application_id, 'production',
         'cid_live_' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 20),
         crypt(secret, gen_salt('bf')), left(secret, 12), right(secret, 4), a.contact_name
    from api_applications a where a.id = sub.application_id;

  /* The live secret goes to the *operator's* screen here, which is the one
     thing this prototype does that a real portal must not: a production secret
     belongs to the developer alone. In a real deployment approval would send
     the seller a one-time link and the marketplace would never see the value.
     Left visible on purpose so the demo can show the exchange happening, and
     named here so nobody mistakes it for a design. */
  return jsonb_build_object(
    'state', 'active', 'credential_id', cred_id,
    'client_id', (select client_id from api_credentials where id = cred_id),
    'client_secret', secret,
    'note', 'Approved and a live key issued. Give this to the seller once — it cannot be shown again.'
  );
end $fn$;

revoke all on function public.decide_production_access(text, boolean, text) from public, anon;
grant execute on function public.decide_production_access(text, boolean, text) to authenticated;

/* Latest copy: 20260806520000_a_marketplace_that_published_an_event_api_and_had_no_events.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs developer_portal in full (require_capability, after the persona check). */
create or replace function public.publish_event(p_topic text, p_reference text default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $fn$
declare
  top   record;
  sub   record;
  sent  int := 0;
  miss  int := 0;
  took  int;
begin
  if coalesce(current_persona(), '') <> 'operator' then
    raise exception 'Only the marketplace publishes events.';
  end if;
  perform public.require_capability('developer_portal', 'full');

  select * into top from event_topics where name = p_topic or id = p_topic;
  if top.id is null then raise exception 'No such topic: %.', p_topic; end if;

  for sub in
    select e.* from partner_endpoints e
     where top.name = any(e.events) and e.enabled
  loop
    took := 40 + (abs(hashtext(sub.id || clock_timestamp()::text)) % 400);
    insert into event_deliveries (topic_id, endpoint_id, partner_id, reference,
                                  status, http_status, ms, detail)
    values (top.id, sub.id, sub.partner_id, p_reference,
            'delivered', 200, took, 'Acknowledged by ' || sub.name);
    sent := sent + 1;
  end loop;

  if sent = 0 then
    insert into event_deliveries (topic_id, endpoint_id, partner_id, reference, status, detail)
    values (top.id, null, null, p_reference, 'unhandled',
            case when top.required
              then 'Nothing is listening for a required event. It was not queued and will not be retried.'
              else 'Nothing is listening. The event was dropped.' end);
    miss := 1;
  end if;

  return jsonb_build_object(
    'topic', top.name, 'delivered', sent, 'unhandled', miss,
    'note', case when sent > 0
      then 'Delivered to ' || sent || ' subscriber' || case when sent = 1 then '' else 's' end || '.'
      else 'Nobody is subscribed to ' || top.name || '. Nothing was queued.' end);
end $fn$;

revoke all on function public.publish_event(text, text) from public, anon;
grant execute on function public.publish_event(text, text) to authenticated;

/* Latest copy: 20261222100000_tmf_open_apis.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs developer_portal in full (require_capability, after the persona check; only on the operator path). */
create or replace function public.subscribe_application(
  p_application_id text, p_version_id text, p_environment text,
  p_scopes text[], p_use_case text default null
) returns jsonb language plpgsql security definer set search_path = public, extensions as $fn$
<<sub>>
declare
  ptr    text := current_partner_id();
  app    record;
  ver    record;
  bad    text[];
  sub_id text;
  st     text;
  cname  text;
begin
  select a.id, a.owner_kind, a.partner_id, a.account_id, a.status into app
    from api_applications a where a.id = p_application_id;
  if app.id is null or app.status <> 'active'
     or not ((app.owner_kind = 'partner' and ptr is not null and app.partner_id = ptr)
          or (app.owner_kind = 'account' and coalesce(current_persona(), '') = 'enterprise'
              and app.account_id = current_account_id())
          or (app.owner_kind = 'operator' and coalesce(current_persona(), '') = 'operator')) then
    raise exception using errcode = '42501', message = 'That is not one of your active applications.';
  end if;
  if coalesce(public.current_persona(), '') = 'operator' then
    perform public.require_capability('developer_portal', 'full');
  end if;
  if app.owner_kind = 'account' and not public.tmf_is_procurement_lead() then
    raise exception using errcode = '42501', message = 'Only the account''s procurement lead can subscribe an application.';
  end if;

  select v.*, a.name as api_name, a.scopes as api_scopes, a.id as api_id
    into ver from api_versions v join operator_apis a on a.id = v.api_id where v.id = p_version_id;
  if ver is null then raise exception 'No such API version.'; end if;
  if ver.lifecycle = 'retired' then
    raise exception '% % has been retired and no longer accepts calls.', ver.api_name, ver.version;
  end if;

  /* A scope the API does not publish is a scope no token could ever carry, so
     granting it would be issuing a promise nothing can keep. */
  select array_agg(s) into bad from unnest(p_scopes) s where not (s = any(ver.api_scopes));
  if bad is not null then
    raise exception '% does not publish %', ver.api_name, array_to_string(bad, ', ');
  end if;
  if coalesce(array_length(p_scopes, 1), 0) = 0 then
    raise exception 'Choose at least one scope, or the token would be able to do nothing.';
  end if;

  /* Who may hold which (spec 34, decision 6). */
  if app.owner_kind = 'account' and ver.api_id not in ('AP-CAT', 'AP-QUO') then
    raise exception using errcode = '42501', message = format('A business account''s application can subscribe to the catalogue and quotes, not %s.', ver.api_name);
  end if;
  if app.owner_kind = 'operator' and ver.api_id not in ('AP-CAT', 'AP-QUO', 'AP-PSH') then
    raise exception using errcode = '42501', message = format('A desk application can subscribe to the TM Forum catalogue, quote and partnership APIs, not %s.', ver.api_name);
  end if;
  select array_agg(s) into bad from unnest(p_scopes) s
   where (app.owner_kind = 'operator' and s not like '%:read')
      or (app.owner_kind = 'partner' and ver.api_id = 'AP-QUO' and s <> 'quote:read')
      or (app.owner_kind = 'account' and ver.api_id = 'AP-CAT' and s not like '%:read');
  if bad is not null then
    raise exception using errcode = '42501', message = 'This application may not hold ' || array_to_string(bad, ', ') || '.';
  end if;

  /* Sandbox is self-service. Production is somebody else's customers. */
  if p_environment = 'production' then
    if coalesce(trim(p_use_case), '') = '' then
      raise exception 'Say what this will be used for in production. The desk decides on that sentence.';
    end if;
    st := 'pending';
  else
    st := 'active';
  end if;

  cname := (case app.owner_kind
    when 'partner'  then (select p.name from partners p where p.id = app.partner_id)
    when 'account'  then (select ea.company from enterprise_accounts ea where ea.id = app.account_id)
    else 'Aventa marketplace' end);

  sub_id := 'SUB-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10));
  insert into operator_api_subscriptions (
    id, api_id, application_id, version_id, consumer_name, partner_id, version,
    environment, scopes, volume, status, state, started_at, requested_at, use_case, sort_order
  )
  select sub_id, ver.api_id, p_application_id, p_version_id,
         coalesce(cname, app.id), app.partner_id, ver.version,
         p_environment, p_scopes, 0,
         case when st = 'active' then 'active' else 'pending' end, st,
         case when st = 'active' then now() end, now(), nullif(trim(p_use_case), ''),
         coalesce((select max(sort_order) from operator_api_subscriptions), 0) + 1;

  return jsonb_build_object(
    'subscription_id', sub_id, 'state', st,
    'note', case when st = 'active'
      then 'Active. Your sandbox keys will authenticate against it now.'
      else 'Sent to the marketplace. You keep sandbox access while they decide.' end
  );
end sub $fn$;

revoke all on function public.subscribe_application(text, text, text, text[], text) from public, anon;
grant execute on function public.subscribe_application(text, text, text, text[], text) to authenticated;

/* Latest copy: 20261222100000_tmf_open_apis.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs developer_portal in full (require_capability, after the persona check). */
create or replace function public.register_operator_application(
  p_name text, p_description text, p_contact_name text, p_contact_email text
) returns jsonb language plpgsql security definer set search_path = public, extensions as $fn$
<<reg>>
declare
  app_id  text;
  cred_id text;
  secret  text;
begin
  if coalesce(current_persona(), '') <> 'operator' then
    raise exception using errcode = '42501', message = 'Only the marketplace can register a desk application.';
  end if;
  perform public.require_capability('developer_portal', 'full');
  if coalesce(trim(p_name), '') = '' then
    raise exception 'Give the application a name — it is how you will tell its keys apart later.';
  end if;
  if coalesce(trim(p_description), '') = '' then
    raise exception 'Say what the application does. A key with no stated purpose is one nobody can safely revoke.';
  end if;
  if coalesce(p_contact_email, '') !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    raise exception 'A contact email is needed for expiry and failure notices.';
  end if;
  if exists (select 1 from public.api_applications a where a.owner_kind = 'operator' and a.name = trim(p_name)) then
    raise exception 'The desk already has an application called "%".', trim(p_name);
  end if;

  app_id := 'APP-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10));
  insert into public.tmf_identity_tokens (txid) values (txid_current()) on conflict do nothing;
  insert into public.api_applications (id, partner_id, account_id, owner_kind, name, description, contact_name,
                                       contact_email, created_by)
  values (app_id, null, null, 'operator', trim(p_name), trim(p_description), trim(coalesce(p_contact_name, '')),
          lower(trim(p_contact_email)), coalesce(public.operator_actor_name(), 'Marketplace operator'));
  delete from public.tmf_identity_tokens where txid = txid_current();

  secret  := mint_secret('sandbox');
  cred_id := 'CRD-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10));
  insert into public.api_credentials (id, application_id, environment, client_id, secret_hash,
                                      secret_prefix, secret_last4, issued_to)
  values (cred_id, app_id, 'sandbox',
          'cid_sandbox_' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 20),
          crypt(secret, gen_salt('bf')), left(secret, 15), right(secret, 4), trim(coalesce(p_contact_name, '')));

  return jsonb_build_object(
    'application_id', app_id, 'credential_id', cred_id, 'environment', 'sandbox',
    'client_id', (select c.client_id from public.api_credentials c where c.id = cred_id),
    'client_secret', secret,
    'note', 'Copy the secret now. It is stored hashed and cannot be shown again — if you lose it, rotate.');
end reg $fn$;

revoke all on function public.register_operator_application(text, text, text, text) from public, anon;
grant execute on function public.register_operator_application(text, text, text, text) to authenticated;

/* Latest copy: 20261224100000_notifications_are_delivered.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs integrations in full (require_capability, after the persona check). */
create or replace function public.save_channel_integration(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
<<sci>>
declare
  v_ch     text := p ->> 'channel_id';
  v_mode   text;
  v_hint   text := nullif(btrim(p ->> 'secret_hint'), '');
  v_whint  text := nullif(btrim(p ->> 'webhook_token_hint'), '');
  v_before text;
  v_out    jsonb;
  v_adapter  text;
  v_old_ep   text;
  v_old_user text;
  v_old_auth text;
begin
  if not public.notify_is_operator() then
    raise exception using errcode = '42501', message = 'Only the marketplace operator changes a gateway.';
  end if;
  perform public.require_capability('integrations', 'full');
  select oc.mode into v_mode from public.operator_channels oc where oc.id = v_ch;
  if not found then
    raise exception 'There is no gateway %.', v_ch;
  end if;
  if nullif(btrim(coalesce(p ->> 'secret', p ->> 'api_key', p ->> 'password', '')), '') is not null
     or char_length(coalesce(v_hint, '')) > 8 or char_length(coalesce(v_whint, '')) > 8 then
    raise exception 'Secrets are not saved here. Put them in Vault (select vault.create_secret(''<secret>'', ''notify_%_api'') and ''notify_%_webhook''), then give only the last four characters as the hint.', v_ch, v_ch;
  end if;
  if v_mode = 'sandbox' then
    raise exception 'The sandbox gateway runs inside the database, so there is nothing to configure.';
  end if;
  select oc.adapter into v_adapter from public.operator_channels oc where oc.id = v_ch;
  if nullif(btrim(p ->> 'endpoint'), '') is not null and v_adapter is not null
     and not public.notify_endpoint_ok(v_adapter, btrim(p ->> 'endpoint')) then
    raise exception 'The endpoint must be an https address on %''s own host (for example %).', v_adapter,
      case v_adapter when 'twilio' then 'https://api.twilio.com' when 'meta_whatsapp' then 'https://graph.facebook.com/v19.0'
                     when 'sendgrid' then 'https://api.sendgrid.com' when 'fcm' then 'https://fcm.googleapis.com'
                     when 'ses' then 'https://email.ap-south-1.amazonaws.com' else 'https://api.rmlconnect.net' end;
  end if;
  select format('%s, %s, %s', coalesce(ci.endpoint, 'no endpoint'), ci.auth_mode, ci.status),
         ci.endpoint, ci.auth_user, ci.auth_mode
    into v_before, v_old_ep, v_old_user, v_old_auth
    from public.channel_integration ci where ci.channel_id = v_ch;

  insert into public.channel_integration as ci
    (channel_id, endpoint, port, auth_mode, auth_user, secret_hint, secret_set_on, sender_registry, sender_ref,
     sender_ok, dlr_url, timeout_ms, retry_attempts, retry_backoff, retry_after_ms, failover_id, note)
  values
    (v_ch, nullif(btrim(p ->> 'endpoint'), ''), (p ->> 'port')::integer, coalesce(nullif(p ->> 'auth_mode', ''), 'none'),
     nullif(btrim(p ->> 'auth_user'), ''), v_hint, case when v_hint is not null then current_date end,
     nullif(btrim(p ->> 'sender_registry'), ''), nullif(btrim(p ->> 'sender_ref'), ''),
     coalesce((p ->> 'sender_ok')::boolean, false), nullif(btrim(p ->> 'dlr_url'), ''),
     coalesce((p ->> 'timeout_ms')::integer, 5000), coalesce((p ->> 'retry_attempts')::integer, 2),
     coalesce(nullif(p ->> 'retry_backoff', ''), 'exponential'), coalesce((p ->> 'retry_after_ms')::integer, 2000),
     nullif(p ->> 'failover_id', ''), nullif(btrim(p ->> 'note'), ''))
  on conflict (channel_id) do update set
    endpoint = excluded.endpoint, port = excluded.port, auth_mode = excluded.auth_mode, auth_user = excluded.auth_user,
    secret_hint = coalesce(excluded.secret_hint, ci.secret_hint),
    secret_set_on = case when excluded.secret_hint is not null and excluded.secret_hint is distinct from ci.secret_hint
                         then current_date else ci.secret_set_on end,
    sender_registry = excluded.sender_registry, sender_ref = excluded.sender_ref, sender_ok = excluded.sender_ok,
    dlr_url = excluded.dlr_url, timeout_ms = excluded.timeout_ms, retry_attempts = excluded.retry_attempts,
    retry_backoff = excluded.retry_backoff, retry_after_ms = excluded.retry_after_ms, failover_id = excluded.failover_id,
    note = excluded.note;

  /* What is called, or who calls it, changed: the old ping proves nothing
     about the new one. */
  if v_old_ep is distinct from nullif(btrim(p ->> 'endpoint'), '')
     or v_old_user is distinct from nullif(btrim(p ->> 'auth_user'), '')
     or v_old_auth is distinct from coalesce(nullif(p ->> 'auth_mode', ''), 'none') then
    update public.channel_integration ci
       set status = 'configured', last_test_at = null, last_test_ms = null,
           last_test_note = 'Changed since the last test: test the connection again.'
     where ci.channel_id = v_ch and ci.status in ('verified', 'failing');
  end if;

  if v_whint is not null then
    update public.operator_channels oc set webhook_token_hint = v_whint where oc.id = v_ch;
  end if;

  select jsonb_build_object('channel_id', ci.channel_id, 'endpoint', ci.endpoint, 'auth_mode', ci.auth_mode,
                            'secret_hint', ci.secret_hint, 'secret_set_on', ci.secret_set_on, 'status', ci.status)
    into v_out from public.channel_integration ci where ci.channel_id = v_ch;
  perform public.notify_audit('Gateway integration saved', v_ch, v_before,
    format('%s, %s, %s', coalesce(v_out ->> 'endpoint', 'no endpoint'), v_out ->> 'auth_mode', v_out ->> 'status'));
  return v_out;
end sci $$;

revoke all on function public.save_channel_integration(jsonb) from public, anon;
grant execute on function public.save_channel_integration(jsonb) to authenticated;

/* Latest copy: 20261224100000_notifications_are_delivered.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs integrations in full (require_capability, after the persona check). */
create or replace function public.save_gateway_enabled(p_channel text, p_enabled boolean)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
<<ge>>
declare
  v_name text;
  v_was  boolean;
begin
  if not public.notify_is_operator() then
    raise exception using errcode = '42501', message = 'Only the marketplace operator enables or disables a gateway.';
  end if;
  perform public.require_capability('integrations', 'full');
  select oc.name, oc.enabled into v_name, v_was from public.operator_channels oc where oc.id = p_channel for update;
  if not found then
    raise exception 'There is no gateway %.', p_channel;
  end if;
  update public.operator_channels oc set enabled = coalesce(p_enabled, oc.enabled) where oc.id = p_channel;
  perform public.notify_audit(case when p_enabled then 'Gateway enabled' else 'Gateway disabled' end, p_channel,
                              v_was::text, p_enabled::text, case when p_enabled then 'info' else 'warning' end);
  return jsonb_build_object('channel_id', p_channel, 'name', v_name, 'enabled', p_enabled);
end ge $$;

revoke all on function public.save_gateway_enabled(text, boolean) from public, anon;
grant execute on function public.save_gateway_enabled(text, boolean) to authenticated;

/* Latest copy: 20261224100000_notifications_are_delivered.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs integrations in full (require_capability, after the persona check). */
create or replace function public.save_notify_mode(p_mode text)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
<<sm>>
declare
  v_was     text;
  v_missing text[];
begin
  if not public.notify_is_operator() then
    raise exception using errcode = '42501', message = 'Only the marketplace operator changes the delivery mode.';
  end if;
  perform public.require_capability('integrations', 'full');
  if p_mode not in ('sandbox', 'live') then
    raise exception 'The delivery mode is sandbox or live, not %.', p_mode;
  end if;
  select s.mode into v_was from public.notify_settings s where s.id;
  if p_mode = 'live' then
    v_missing := public.notify_live_blockers();
    if cardinality(v_missing) > 0 then
      raise exception 'Live mode needs a verified live gateway for every kind an enabled rule uses. Missing: %.',
        array_to_string(v_missing, ', ');
    end if;
  end if;
  insert into public.notify_settings (id, mode, updated_by, updated_at)
  values (true, p_mode, public.requirement_actor(), now())
  on conflict (id) do update set mode = excluded.mode, updated_by = excluded.updated_by, updated_at = now();
  perform public.notify_audit('Delivery mode changed', 'notify_settings', v_was, p_mode,
                              case when p_mode = 'live' then 'warning' else 'info' end);
  return jsonb_build_object('mode', p_mode, 'was', v_was);
end sm $$;

revoke all on function public.save_notify_mode(text) from public, anon;
grant execute on function public.save_notify_mode(text) to authenticated;

/* Latest copy: 20261224100000_notifications_are_delivered.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs integrations in full (require_capability, after the persona check). */
create or replace function public.save_notify_keyword(p_market text, p_word text, p_language text, p_action text,
                                                      p_remove boolean default false)
returns text language plpgsql volatile security definer set search_path = public as $$
<<sk>>
declare
  v_word text := upper(btrim(coalesce(p_word, '')));
begin
  if not public.notify_is_operator() then
    raise exception using errcode = '42501', message = 'Only the marketplace operator edits the keywords.';
  end if;
  perform public.require_capability('integrations', 'full');
  if v_word = '' then
    raise exception 'Give the word.';
  end if;
  if coalesce(p_remove, false) then
    delete from public.notify_keywords k where k.market = p_market and k.word = v_word;
    perform public.notify_audit('Keyword removed', p_market || ' ' || v_word, null, null);
    return 'removed';
  end if;
  insert into public.notify_keywords (market, word, language, action, updated_by, updated_at)
  values (p_market, v_word, coalesce(nullif(btrim(p_language), ''), 'English'), p_action, public.requirement_actor(), now())
  on conflict (market, word) do update set language = excluded.language, action = excluded.action,
    updated_by = excluded.updated_by, updated_at = now();
  perform public.notify_audit('Keyword saved', p_market || ' ' || v_word, null, p_action);
  return 'saved';
end sk $$;

revoke all on function public.save_notify_keyword(text, text, text, text, boolean) from public, anon;
grant execute on function public.save_notify_keyword(text, text, text, text, boolean) to authenticated;

/* Latest copy: 20261224100000_notifications_are_delivered.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs integrations in full (require_capability, after the persona check). */
create or replace function public.notify_test_send(p_channel text, p_user uuid)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
<<ts>>
declare
  g       record;
  v_id    text := 'NL-TEST-' || replace(gen_random_uuid()::text, '-', '');
  v_n     integer;
  v_pers  text;
  v_s     text;
  v_state text;
begin
  if not public.notify_is_operator() then
    raise exception using errcode = '42501', message = 'Only the marketplace operator sends a test message.';
  end if;
  perform public.require_capability('integrations', 'full');
  select oc.id, oc.name, oc.kind, oc.mode, oc.enabled into g from public.operator_channels oc where oc.id = p_channel;
  if not found then
    raise exception 'There is no gateway %.', p_channel;
  end if;
  if g.kind is null or g.kind = 'inapp' then
    raise exception '% carries no message kind, so there is nothing to test.', g.name;
  end if;
  if not g.enabled then
    raise exception '% is disabled. Enable it before sending a test.', g.name;
  end if;
  if not exists (select 1 from jsonb_array_elements(public.notify_test_recipients()) r where r ->> 'user_id' = p_user::text) then
    raise exception 'Test messages go only to operator staff or the demo shoppers listed on the screen.';
  end if;
  /* Ten an hour per operator, counted under a lock on their own profile row,
     so two clicks at once cannot both pass. */
  perform 1 from public.profiles p where p.id = auth.uid() for update;
  select count(*) into v_n from public.notification_log x
   where x.ref = 'test-send:' || auth.uid()::text and x.sent_at > now() - interval '1 hour';
  if v_n >= 10 then
    raise exception 'Ten test messages an hour is the limit for each operator. Try again later.';
  end if;
  select p.persona into v_pers from public.profiles p where p.id = p_user;
  if v_pers is null then
    raise exception 'There is no such user to send a test to.';
  end if;

  insert into public.notification_log
    (id, rule_id, kind_id, channel_id, persona, recipient, user_id, partner_id, subject, body, sent_at, state, detail, cost, ref)
  values
    (v_id, null, g.kind, p_channel, v_pers, 'Test recipient', p_user, null, 'Test message from Aventa',
     'This is a test of ' || g.name || ' from the Aventa operator console. No reply is needed.', now(), 'queued', null, 0,
     'test-send:' || auth.uid()::text);

  select x.state into v_state from public.notification_log x where x.id = v_id;
  if v_state = 'queued' and g.mode = 'sandbox' then
    v_s := public.notify_sandbox_run(v_id);
  end if;
  select x.state into v_state from public.notification_log x where x.id = v_id;
  perform public.notify_audit('Test message sent', p_channel, null, format('%s to %s: %s', g.kind, p_user, v_state));
  return jsonb_build_object('log_id', v_id, 'state', v_state, 'sandbox', g.mode = 'sandbox');
end ts $$;

revoke all on function public.notify_test_send(text, uuid) from public, anon;
grant execute on function public.notify_test_send(text, uuid) to authenticated;

/* Latest copy: 20261224100000_notifications_are_delivered.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs integrations in full (require_capability, after the persona check). */
create or replace function public.retry_notification(p_log text)
returns text language plpgsql volatile security definer set search_path = public as $$
<<rn>>
declare
  l record;
begin
  if not public.notify_is_operator() then
    raise exception using errcode = '42501', message = 'Only the marketplace operator re-queues a message.';
  end if;
  perform public.require_capability('integrations', 'full');
  select x.id, x.state, x.channel_id, x.requeued_at, x.class, x.kind_id, x.rule_id, x.user_id, x.partner_id, x.address_hash
    into l from public.notification_log x where x.id = p_log for update;
  if not found then
    raise exception 'There is no message %.', p_log;
  end if;
  if l.state <> 'failed' or l.channel_id is null then
    raise exception 'Only a failed message that went to a gateway can be retried.';
  end if;
  if l.requeued_at is not null then
    raise exception 'This message was already retried once, on %.', to_char(l.requeued_at, 'DD Mon YYYY HH24:MI');
  end if;
  /* Consent can have changed since it was written. */
  if not coalesce((select r.mandatory from public.notification_rules r where r.id = l.rule_id), false)
     and exists (select 1 from public.notification_optouts o
                  where o.address_hash = l.address_hash and o.kind_id = l.kind_id
                    and (o.scope = 'all_non_mandatory' or (o.scope = 'marketing' and l.class = 'marketing'))) then
    raise exception 'The recipient has since stopped these messages, so it cannot be retried.';
  end if;
  if l.class = 'marketing' and not exists (
       select 1 from public.notification_preferences p
        where p.rule_id = l.rule_id and p.enabled and l.kind_id = any (p.kinds) and p.consented_at is not null
          and ((l.user_id is not null and p.user_id = l.user_id) or (l.partner_id is not null and p.partner_id = l.partner_id))) then
    raise exception 'The recipient''s consent to this marketing message is no longer on file, so it cannot be retried.';
  end if;
  update public.notification_log x
     set state = 'queued', attempts = 0, next_attempt_at = now(), lease_until = null, failed_at = null,
         expires_at = now() + case when l.class = 'marketing' then interval '12 hours' else interval '24 hours' end,
         requeued_at = now(), detail = 'Re-queued by ' || public.requirement_actor(),
         /* A fresh send: the old provider id belongs to the failed one. */
         provider_message_id = null, provider_status = null, dispatched_at = null,
         delivered_at = null, read_at = null, last_http_status = null, last_error = null
   where x.id = p_log;
  perform public.notify_audit('Message re-queued', p_log, 'failed', 'queued');
  return 'queued';
end rn $$;

revoke all on function public.retry_notification(text) from public, anon;
grant execute on function public.retry_notification(text) to authenticated;

/* Latest copy: 20261222100000_tmf_open_apis.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs integrations in full (require_capability, after the persona check; only on the operator path); its `when others` now re-raises 42703, 42883, 42P01, 42804 and 42702 first (house rule). */
create or replace function public.tmf_delete_hub(p_hub_id text)
returns boolean language plpgsql security definer set search_path = public as $$
<<del>>
declare
  v_hub record;
begin
  select h.id, h.application_id, h.owner_kind, h.partner_id, h.account_id, h.secret_id into v_hub
    from public.tmf_hubs h where h.id = p_hub_id;
  if v_hub.id is null then
    return false;
  end if;
  if coalesce(public.current_persona(), '') = 'operator' then
    perform public.require_capability('integrations', 'full');
  end if;
  if not (v_hub.application_id = public.tmf_my_application()
          or (coalesce(current_persona(), '') = 'operator' and public.tmf_my_application() is null)
          or (v_hub.owner_kind = 'partner' and coalesce(current_persona(), '') = 'partner' and v_hub.partner_id = current_partner_id()
              and public.tmf_my_application() is null)
          or (v_hub.owner_kind = 'account' and v_hub.account_id = current_account_id() and public.tmf_is_procurement_lead())) then
    return false;
  end if;
  delete from public.tmf_hubs where id = v_hub.id;
  if v_hub.secret_id is not null then
    begin
      delete from vault.secrets where id = v_hub.secret_id;
    exception
    when undefined_column or undefined_function or undefined_table or datatype_mismatch or ambiguous_column then raise;
    when others then
      raise notice 'TMF: the signing secret of % was left in Vault (% %).', v_hub.id, sqlstate, sqlerrm;
      insert into public.tmf_vault_leftovers (secret_id, secret_name, hub_id, last_error)
      values (v_hub.secret_id, 'tmf_hub_' || v_hub.id, v_hub.id, left(sqlstate || ' ' || sqlerrm, 500))
      on conflict (secret_id) do update set last_error = excluded.last_error, attempts = public.tmf_vault_leftovers.attempts + 1,
                                            last_tried_at = now();
    end;
  end if;
  return true;
end del $$;

revoke all on function public.tmf_delete_hub(text) from public, anon;
grant execute on function public.tmf_delete_hub(text) to authenticated;

/* Latest copy: 20261222100000_tmf_open_apis.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs integrations in full (require_capability, after the persona check). */
create or replace function public.tmf_retry_outbox(p_outbox_id bigint)
returns text language plpgsql security definer set search_path = public as $$
<<retry>>
begin
  if coalesce(current_persona(), '') <> 'operator' then
    raise exception using errcode = '42501', message = 'Only the marketplace retries a delivery.';
  end if;
  perform public.require_capability('integrations', 'full');
  if not exists (select 1 from public.tmf_outbox o where o.id = p_outbox_id and o.state = 'failed') then
    raise exception 'Only a failed delivery can be retried.';
  end if;
  update public.tmf_outbox set state = 'pending', attempts = 0, next_attempt_at = now() where id = p_outbox_id;
  return 'pending';
end retry $$;

revoke all on function public.tmf_retry_outbox(bigint) from public, anon;
grant execute on function public.tmf_retry_outbox(bigint) to authenticated;

/* Latest copy: 20261215100000_personal_data_masked_by_role.sql. Changed (spec 38 part 5, fix round 1 I1): the operator also needs access in full (require_capability, after the persona check). */
create or replace function public.link_operator_login(p_operator_user text, p_email text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
<<lk>>
declare
  v_row   public.operator_users;
  v_email text;
  v_uid   uuid;
  v_n     integer;
begin
  if auth.uid() is null or coalesce(public.current_persona(), '') <> 'operator' then
    raise exception using errcode = '42501', message = 'Only an operator can link an operator to a login.';
  end if;
  perform public.require_capability('access', 'full');
  select * into v_row from public.operator_users ou where ou.id = p_operator_user;
  if not found then
    raise exception using errcode = 'P0002', message = 'There is no such operator.';
  end if;
  v_email := lower(btrim(coalesce(nullif(btrim(coalesce(p_email, '')), ''), v_row.email)));
  select count(*) into v_n from auth.users au where lower(au.email) = v_email;
  if v_n <> 1 then
    raise exception using errcode = '22023',
      message = format('%s logins use %s, so it cannot be linked. It needs exactly one.', v_n, v_email);
  end if;
  /* Only an operator's login, with its email confirmed: signup is open, so a
     stranger may hold a staff address. */
  select au.id into v_uid
    from auth.users au
    join public.profiles pr on pr.id = au.id and pr.persona = 'operator'
   where lower(au.email) = v_email and au.email_confirmed_at is not null;
  if v_uid is null then
    raise exception using errcode = '22023',
      message = format('The login for %s is not a confirmed operator login, so it cannot be linked.', v_email);
  end if;
  if exists (select 1 from public.operator_users ou where ou.user_id = v_uid and ou.id <> v_row.id) then
    raise exception using errcode = '23505', message = 'That login already belongs to another operator.';
  end if;

  update public.operator_users ou set user_id = v_uid where ou.id = v_row.id;
  perform public.pii_audit('Operator linked to a login', 'operator_users:' || v_row.id,
    coalesce(v_row.user_id::text, 'not linked'), v_email, 'warning');
  return jsonb_build_object('id', v_row.id, 'linked_to', v_email);
end $$;

revoke all on function public.link_operator_login(text, text) from public, anon;
grant execute on function public.link_operator_login(text, text) to authenticated;


/* ==================================================== 5. self-check === */

do $$
<<chk>>
declare
  v_ungated  text[];
  v_unmapped text[];
  v_badmap   text[];
  v_reads    text;
  v_diff     text[];
  v_call     text;
  v_calls    text[] := array[
    'select public.save_commission_plan(''{}''::jsonb)',
    'select public.move_bill_section(''ZZ999'', 1)',
    'select public.reverse_movement(''ZZ999'', ''ZZ999 self-check'')',
    'select public.set_account_price(''ZZ999'', ''ZZ999'', ''USD'', 1::numeric, current_date, null::date, null::text, null::text)',
    'select public.publish_event(''ZZ999'', null)',
    'select public.save_gateway_enabled(''ZZ999'', true)',
    'select public.link_operator_login(''ZZ999'', null)'];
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
  select coalesce(array_agg(n.nspname || '.' || c.relname || '.' || p.polname order by n.nspname, c.relname, p.polname), '{}')
    into v_ungated
    from pg_policy p
    join pg_class c on c.oid = p.polrelid
    join pg_namespace n on n.oid = c.relnamespace
    join public.operator_write_capability m on m.table_name = public.policy_map_key(n.nspname, c.relname, coalesce(pg_get_expr(p.polqual, p.polrelid), '') || ' ' || coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '')) and not m.waived
   where (n.nspname = 'public' or (n.nspname = 'storage' and c.relname = 'objects'))
     and p.polcmd in ('a', 'w', 'd', '*')
     and public.policy_lets_operator(coalesce(pg_get_expr(p.polqual, p.polrelid), '') || ' '
                                     || coalesce(pg_get_expr(p.polwithcheck, p.polrelid), ''))
     and (coalesce(pg_get_expr(p.polqual, p.polrelid), '') || ' '
          || coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '')) !~* 'has_capability';
  if array_length(v_ungated, 1) is not null then
    raise exception 'SPEC 38 PART 5 SELF-CHECK: operator write policies without has_capability: %', array_to_string(v_ungated, ', ');
  end if;

  /* ---- 2. none on a table outside the map without a waiver ---- */
  select coalesce(array_agg(n.nspname || '.' || c.relname || '.' || p.polname order by n.nspname, c.relname, p.polname), '{}')
    into v_unmapped
    from pg_policy p
    join pg_class c on c.oid = p.polrelid
    join pg_namespace n on n.oid = c.relnamespace
   where (n.nspname = 'public' or (n.nspname = 'storage' and c.relname = 'objects'))
     and p.polcmd in ('a', 'w', 'd', '*')
     and public.policy_lets_operator(coalesce(pg_get_expr(p.polqual, p.polrelid), '') || ' '
                                     || coalesce(pg_get_expr(p.polwithcheck, p.polrelid), ''))
     and not exists (select 1 from public.operator_write_capability m where m.table_name = public.policy_map_key(n.nspname, c.relname, coalesce(pg_get_expr(p.polqual, p.polrelid), '') || ' ' || coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '')));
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
   where m.table_name !~ '/' and to_regclass('public.' || quote_ident(m.table_name)) is null;
  if array_length(v_badmap, 1) is not null then
    raise notice 'SPEC 38 PART 5 SELF-CHECK: mapped tables that do not exist here (harmless): %', array_to_string(v_badmap, ', ');
  end if;

  /* ---- 3. reads are as they were ---- */
  v_split := string_to_array(nullif(current_setting('aventa.p5_split', true), ''), ',');
  select coalesce(string_agg(x.line, E'\n' order by x.line), '')
    into v_reads
    from (select n.nspname || '.' || c.relname || '.' || p.polname || '|' || p.polpermissive::text || '|'
                 || array_to_string(array(select case when o = 0 then 'public' else o::regrole::text end
                                            from unnest(p.polroles) o order by 1), ',')
                 || '|' || pg_get_expr(p.polqual, p.polrelid) as line
            from pg_policy p
            join pg_class c on c.oid = p.polrelid
            join pg_namespace n on n.oid = c.relnamespace
           where (n.nspname = 'public' or (n.nspname = 'storage' and c.relname = 'objects')) and p.polcmd = 'r' and p.polqual is not null) x;
  if coalesce(current_setting('aventa.p5_reads', true), '') = '' then
    raise notice 'SPEC 38 PART 5 SELF-CHECK: no record of the reads before the rewrite, so the read comparison was skipped.';
    v_skipped := v_skipped + 1;
  elsif md5(v_reads) is distinct from current_setting('aventa.p5_reads', true) then
    /* Fix round 1 (M3): say which read lines differ, so a reprint of the
       same expression can be told from a real change. */
    select coalesce(array_agg(b.l order by b.l), '{}') into v_diff
      from unnest(string_to_array(current_setting('aventa.p5_reads_text', true), E'\n')) b(l)
     where b.l <> all (string_to_array(v_reads, E'\n'));
    raise exception 'SPEC 38 PART 5 SELF-CHECK: the read policies changed (% ALL policies were split). Before, and not after: %',
      coalesce(array_length(v_split, 1), 0), array_to_string(v_diff, ' ;; ');
  end if;

  /* ---- 3b. a coarse cross-check of the detector (fix round 1, M1) ---- */
  select coalesce(array_agg(n.nspname || '.' || c.relname || '.' || p.polname order by 1), '{}') into v_diff
    from pg_policy p
    join pg_class c on c.oid = p.polrelid
    join pg_namespace n on n.oid = c.relnamespace
   where (n.nspname = 'public' or (n.nspname = 'storage' and c.relname = 'objects'))
     and p.polcmd in ('a', 'w', 'd', '*')
     and (coalesce(pg_get_expr(p.polqual, p.polrelid), '') || ' ' || coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '')) ~* 'operator'
     and not public.policy_lets_operator(coalesce(pg_get_expr(p.polqual, p.polrelid), '') || ' '
                                         || coalesce(pg_get_expr(p.polwithcheck, p.polrelid), ''));
  if array_length(v_diff, 1) is not null then
    raise notice 'SPEC 38 PART 5 SELF-CHECK: write policies that mention operator but are not read as an operator test (check them by hand): %',
      array_to_string(v_diff, ', ');
  end if;

  /* ---- 4. anon runs no capability check ---- */
  if has_function_privilege('anon', 'public.has_capability(text,text)', 'execute')
     or has_function_privilege('anon', 'public.run_settlements(date,text,text,text)', 'execute')
     or has_function_privilege('anon', 'public.policy_lets_operator(text)', 'execute')
     or has_function_privilege('authenticated', 'public.policy_lets_operator(text)', 'execute')
     or has_function_privilege('authenticated', 'public.policy_map_key(text,text,text)', 'execute')
     or has_function_privilege('authenticated', 'public.financing_is_operator()', 'execute')
     or has_function_privilege('authenticated', 'public.tax_authority_writer()', 'execute') then
    raise exception 'SPEC 38 PART 5 SELF-CHECK: a capability function is executable by a role that should not run it.';
  end if;
  if has_table_privilege('authenticated', 'public.operator_write_capability', 'insert')
     or has_table_privilege('authenticated', 'public.operator_write_capability', 'update')
     or has_table_privilege('authenticated', 'public.operator_write_capability', 'delete')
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
      /* Fix round 1 (I1): one gated function of each group; Admin is never
         refused for its role (the made-up ids fail later, or nothing). */
      foreach v_call in array v_calls loop
        begin
          set local role authenticated;
          execute v_call;
          reset role;
        exception
          when undefined_column or undefined_function or undefined_table or datatype_mismatch or ambiguous_column then raise;
          when others then
            reset role;
            if sqlerrm like 'Your role does not allow this%' then
              v_bad := v_bad || ('Operator Admin was refused: ' || v_call);
            end if;
        end;
      end loop;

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
      foreach v_call in array v_calls loop
        begin
          set local role authenticated;
          execute v_call;
          reset role;
          v_bad := v_bad || ('Read-Only Analyst ran: ' || v_call);
        exception
          when undefined_column or undefined_function or undefined_table or datatype_mismatch or ambiguous_column then raise;
          when insufficient_privilege then
            reset role;
            if sqlerrm not like 'Your role does not allow this%' then
              v_bad := v_bad || ('Read-Only Analyst refused for another reason (' || sqlerrm || '): ' || v_call);
            end if;
        end;
      end loop;
      /* Fix round 1 (M5): the split DELETE half refuses the Analyst. */
      if has_table_privilege('authenticated', 'public.note_reason', 'delete') then
        set local role authenticated;
        delete from public.note_reason nr where nr.id = v_id;
        get diagnostics v_n = row_count;
        reset role;
        if v_n <> 0 then
          v_bad := v_bad || 'Read-Only Analyst deleted a note reason'::text;
        end if;
      else
        raise notice 'SPEC 38 PART 5 SELF-CHECK: authenticated holds no DELETE on note_reason, so the split DELETE half was not exercised.';
        v_skipped := v_skipped + 1;
      end if;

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
        /* Refused by RLS or by the missing grant: either is a refusal. */
        reset role;
      end;

      /* Operator Admin again: the split DELETE half lets it delete. */
      if has_table_privilege('authenticated', 'public.note_reason', 'delete') then
        update public.operator_users ou set role_id = v_admin where ou.user_id = v_uid;
        perform set_config('request.jwt.claims',
          json_build_object('sub', v_uid, 'role', 'authenticated', 'aud', 'authenticated')::text, true);
        set local role authenticated;
        delete from public.note_reason nr where nr.id = v_id;
        get diagnostics v_n = row_count;
        reset role;
        perform set_config('request.jwt.claims', null, true);
        if v_n <> 1 then
          v_bad := v_bad || 'Operator Admin could not delete a note reason'::text;
        end if;
      end if;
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

  /* Re-review I3: a function a later migration had given extensions on its
     search_path (20260806400000, for crypt and gen_salt) keeps it. */
  if not exists (select 1 from pg_proc p
                  where p.oid = 'public.decide_production_access(text,boolean,text)'::regprocedure
                    and exists (select 1 from unnest(coalesce(p.proconfig, '{}'::text[])) c
                                 where c like 'search_path=%' and c like '%extensions%'))
     or not exists (select 1 from pg_proc p
                     where p.oid = 'public.subscribe_application(text,text,text,text[],text)'::regprocedure
                       and exists (select 1 from unnest(coalesce(p.proconfig, '{}'::text[])) c
                                    where c like 'search_path=%' and c like '%extensions%')) then
    raise exception 'SPEC 38 PART 5 SELF-CHECK: decide_production_access or subscribe_application lost extensions from its search_path (crypt, gen_salt).';
  end if;
  raise notice 'SPEC 38 PART 5 SELF-CHECK: passed.';
end chk $$;

notify pgrst, 'reload schema';

commit;
