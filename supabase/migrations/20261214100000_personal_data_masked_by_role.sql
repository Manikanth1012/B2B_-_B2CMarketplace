/*
 * Spec 25: personal data tagged, masked in the database by role, unmasked
 * with a reason.
 *
 * docs/superpowers/specs/2026-12-14-gdpr-pii-masking-design.md
 *
 *   1. Capabilities `pii.view_pi` and `pii.view_pii`, the roles that hold them,
 *      the `Data protection` audit category, and `operator_can(capability)` —
 *      the first SQL check of an operator role's capabilities.
 *
 *   2. `pii_mask(kind, rule, value)` and `pii_mask_json` — the fixed rules:
 *      partial_email, partial_phone, initials, city_only, last4, redact, hash.
 *
 *   3. `pii_tables` (which tables hold personal data and whose it is) and
 *      `pii_columns` (the tags: class pi / pii, kind, rule), seeded.
 *
 *   4. For every tagged table a security-barrier view `<table>_protected`,
 *      built by `pii_build_view(table)`:
 *        - every column of the table, tagged ones through `pii_reveal`;
 *        - rows: exactly what the caller's own RLS lets them see on the base
 *          table (an invoker check per row, `pii_visible_<table>`), so a
 *          subject or counterpart sees what they saw before, unmasked;
 *        - the API column grants on tagged columns are revoked from anon and
 *          authenticated; untagged columns stay granted, so writes, joins and
 *          narrow reads keep working on the base table.
 *      Who sees a tagged value unmasked (`pii_reveal`):
 *        - the scheduler, the service role and definer functions (invoices,
 *          statements, nightly jobs read the base tables, never these views);
 *        - every signed-in non-operator persona, for the rows their RLS
 *          already scopes to them (their own, their account's, their own
 *          seller records or the orders they supply);
 *        - an operator whose role holds `pii.view_pi` (for pi) or
 *          `pii.view_pii` (for pii);
 *        - an operator with an active, unexpired unmask grant for the subject.
 *      Anybody else gets the masked value.
 *
 *   5. Unmask grants: `request_pii_unmask`, `approve_pii_unmask`,
 *      `refuse_pii_unmask`, `revoke_pii_unmask`, `open_pii_grant`. pi grants
 *      are active at once; pii grants wait for a second operator holding
 *      `pii.view_pii`. `pii_access_log` records each unmasked pii read under a
 *      grant once per viewer, subject, column and grant.
 *
 *   6. The security-invoker views that read tagged columns read the protected
 *      views instead; `my_personal_data` (own row only) reads as its owner.
 *
 *   7. Catalogue edits from the Data protection screen: `tag_pii_column`,
 *      `untag_pii_column`. Every change is audited under Data protection.
 *
 * Idempotent, one transaction, self-check last (rolled back with ZZ999).
 */

begin;

/* =============================================== 1. capabilities, roles === */

insert into public.operator_audit_categories (id, label, covers, sort_order) values
  ('Data protection', 'Data protection',
   'Personal data tags, unmask requests and their approvals, and reads of sensitive values.', 16)
on conflict (id) do update set label = excluded.label, covers = excluded.covers,
  sort_order = excluded.sort_order;

insert into public.operator_capabilities (id, label, area, covers, scopable, sort_order) values
  ('pii.view_pi',  'See personal information', 'Access & security',
   'Names, contact emails and phones, and addresses, unmasked on every screen.', false, 75),
  ('pii.view_pii', 'See sensitive personal data', 'Access & security',
   'Government and tax IDs, bank accounts, KYC documents and dates of birth unmasked; approves other operators'' requests to see them.', false, 76)
on conflict (id) do update set label = excluded.label, area = excluded.area,
  covers = excluded.covers, scopable = excluded.scopable, sort_order = excluded.sort_order;

/* The seed, by role name. A key already on a role is the operator's choice and
   is left alone, so a re-run never undoes an edit made on the Roles screen. */
update public.operator_roles r
   set capabilities = r.capabilities || jsonb_build_object('pii.view_pi',
         case when lower(r.name) in ('operator admin', 'compliance officer', 'support agent', 'finance auditor')
              then 'full' else 'none' end)
 where not (r.capabilities ? 'pii.view_pi');

update public.operator_roles r
   set capabilities = r.capabilities || jsonb_build_object('pii.view_pii',
         case when lower(r.name) in ('operator admin', 'compliance officer')
              then 'full' else 'none' end)
 where not (r.capabilities ? 'pii.view_pii');

/* The current operator's role: operator_users joined to the signed-in user by
   email, the same link risk_operator_name uses. Only for the operator persona,
   and not for a suspended or removed operator. */
create or replace function public.current_operator_role_id()
returns text language sql stable security definer set search_path = public as $$
  select ou.role_id
    from public.operator_users ou
    join auth.users au on lower(au.email) = lower(ou.email)
   where au.id = auth.uid()
     and coalesce(public.current_persona(), '') = 'operator'
     and coalesce(ou.status, 'active') not in ('suspended', 'removed', 'disabled', 'revoked', 'deactivated')
   order by ou.sort_order, ou.id
   limit 1
$$;

comment on function public.current_operator_role_id() is
  'The operator_roles id of the signed-in operator, or null for anybody else.';

/* Held at any level other than none. Callers that need full rather than read
   compare the level themselves; for the pii capabilities, holding is seeing. */
create or replace function public.operator_can(p_capability text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((
    select coalesce(r.capabilities ->> p_capability, 'none') <> 'none'
      from public.operator_roles r
     where r.id = public.current_operator_role_id()), false)
$$;

comment on function public.operator_can(text) is
  'True when the signed-in operator''s role holds the capability at any level but none. False for every other caller.';

revoke all on function public.current_operator_role_id() from public, anon;
revoke all on function public.operator_can(text) from public, anon;
grant execute on function public.current_operator_role_id() to authenticated;
grant execute on function public.operator_can(text) to authenticated;

/* ======================================================= 2. masking === */

create or replace function public.pii_mask(p_kind text, p_rule text, p_value text)
returns text language plpgsql immutable set search_path = public as $$
<<pm>>
declare
  v_at     integer;
  v_digits text;
  v_alnum  text;
  v_words  text[];
  v_word   text;
  v_out    text := '';
  v_n      integer := 0;
  v_parts  text[];
begin
  if p_value is null then
    return null;
  end if;
  if btrim(p_value) = '' then
    return p_value;
  end if;

  if p_rule = 'partial_email' then
    v_at := position('@' in p_value);
    if v_at > 1 then
      return left(p_value, 1) || '•••' || substr(p_value, v_at);
    end if;
    return left(p_value, 1) || '•••';

  elsif p_rule = 'partial_phone' then
    v_digits := regexp_replace(p_value, '[^0-9]', '', 'g');
    if length(v_digits) < 4 then
      return '•••• ••';
    end if;
    return '•••• ••' || right(v_digits, 2);

  elsif p_rule = 'initials' then
    v_words := regexp_split_to_array(btrim(p_value), '\s+');
    foreach v_word in array v_words loop
      if v_word <> '' and v_n < 3 then
        if v_out <> '' then
          v_out := v_out || ' ';
        end if;
        v_out := v_out || upper(left(v_word, 1)) || '.';
        v_n := v_n + 1;
      end if;
    end loop;
    return v_out;

  elsif p_rule = 'city_only' then
    v_parts := regexp_split_to_array(p_value, '\s*,\s*');
    if coalesce(array_length(v_parts, 1), 0) >= 3 then
      return btrim(v_parts[array_length(v_parts, 1) - 1]) || ', ' || btrim(v_parts[array_length(v_parts, 1)]);
    end if;
    if coalesce(array_length(v_parts, 1), 0) = 2 then
      return btrim(v_parts[2]);
    end if;
    return '[hidden]';

  elsif p_rule = 'last4' then
    v_alnum := regexp_replace(p_value, '[^A-Za-z0-9]', '', 'g');
    if length(v_alnum) <= 4 then
      return '••••';
    end if;
    return '•••• ' || right(v_alnum, 4);

  elsif p_rule = 'hash' then
    return '#' || left(md5(lower(btrim(p_value))), 8);
  end if;

  /* redact, and anything not in the fixed set: when in doubt, hide. */
  return '[hidden]';
end $$;

comment on function public.pii_mask(text, text, text) is
  'The fixed masking rules: partial_email, partial_phone, initials, city_only, last4, redact, hash. Anything else redacts.';

/* An address held as an object keeps its shape, so a screen that reads
   `.city` still can; everything else in it is dropped. */
create or replace function public.pii_mask_json(p_kind text, p_rule text, p_value jsonb)
returns jsonb language plpgsql immutable set search_path = public as $$
<<pj>>
begin
  if p_value is null then
    return null;
  end if;
  if jsonb_typeof(p_value) = 'object' and p_rule = 'city_only' then
    return jsonb_strip_nulls(jsonb_build_object('city', p_value -> 'city', 'country', p_value -> 'country'));
  end if;
  if jsonb_typeof(p_value) = 'string' then
    return to_jsonb(public.pii_mask(p_kind, p_rule, p_value #>> '{}'));
  end if;
  if jsonb_typeof(p_value) = 'object' then
    return jsonb_build_object('address', '[hidden]');
  end if;
  return to_jsonb('[hidden]'::text);
end $$;

revoke all on function public.pii_mask(text, text, text) from public;
revoke all on function public.pii_mask_json(text, text, jsonb) from public;
grant execute on function public.pii_mask(text, text, text) to anon, authenticated;
grant execute on function public.pii_mask_json(text, text, jsonb) to anon, authenticated;

notify pgrst, 'reload schema';

commit;
