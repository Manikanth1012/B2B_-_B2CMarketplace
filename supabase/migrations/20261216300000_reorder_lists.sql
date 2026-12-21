/*
 * Spec 29: reorder lists for business buyers.
 *
 * docs/superpowers/specs/2026-12-16-reorder-lists-design.md
 *
 *   1. `reorder_lists` and `reorder_list_lines`: a named list of products and
 *      quantities that belongs to the ACCOUNT, so colleagues share it. A line
 *      has a product, a quantity, an optional cost centre and an optional note.
 *      No prices are kept: a price is always the account's price today.
 *      RLS: members of the account read, operators read (support). Nobody
 *      writes the tables directly; the three calls below do.
 *
 *   2. `save_reorder_list(list, name, lines)`: creates a list (list null) or
 *      replaces the name and lines of one. `delete_reorder_list(list)`.
 *      Rename and duplicate are a save by the app.
 *
 *   3. `add_list_to_requisition(list)`: puts every line that can still be
 *      bought into the caller's requisition basket by calling the existing
 *      `save_requisition_basket` (spec 11), so the stock flag and cap, the
 *      price re-check when the requisition is raised, approvals and budgets
 *      are exactly as they were. A line that cannot be bought (retired, not
 *      sold in the account's market or to business accounts, no price in the
 *      basket's currency, or a commitment that does not mix with what is in
 *      the basket) is skipped and named with its reason. Nothing is
 *      substituted. The price put on a line is the one the requisition's own
 *      price guard will accept: the account's price in force, held between
 *      the floor and the published price, else the published price.
 *
 *   Every call checks the caller is an active member of the account's business
 *   console and (writers) can raise requisitions: 42501 otherwise, and nobody
 *   can touch another account's list (a missing list and another account's
 *   answer the same). The last-changed-by name is stored as text the way other
 *   actor names are (`enquiry_actor_name()`), never read back from
 *   enterprise_users, so the spec 25 masking is unaffected.
 *
 *   A list is shared, so `save_reorder_list` takes the `updated_at` the caller
 *   read and refuses (40001) if the list has changed since; lines null keeps
 *   the stored lines (rename).
 *
 * A basket line carries no cost centre (the requisition does). The call returns
 * the cost centres of the lines it added, by name (`cost_centres`), and the one
 * they all share (`cost_centre`) when there is exactly one and every added line
 * has it; the screen pre-selects it on the requisition.
 *
 * Idempotent, one transaction, self-check last (rolled back with ZZ999).
 */

begin;

/* ============================================================ 1. tables === */

create table if not exists public.reorder_lists (
  id              text primary key default gen_random_uuid()::text,
  account_id      text not null references public.enterprise_accounts(id) on delete cascade,
  name            text not null check (char_length(btrim(name)) between 1 and 80),
  created_by      uuid references auth.users(id) on delete set null,
  created_by_name text,
  created_at      timestamptz not null default now(),
  updated_by      uuid references auth.users(id) on delete set null,
  updated_by_name text,
  updated_at      timestamptz not null default now(),
  last_used_at    timestamptz
);

comment on table public.reorder_lists is
  'A named list of products a business account buys again and again. Belongs to the account. Written only by save_reorder_list and delete_reorder_list (and last_used_at by add_list_to_requisition); read by the account''s members and the operator.';

create unique index if not exists reorder_lists_name_uq
  on public.reorder_lists (account_id, lower(btrim(name)));

create table if not exists public.reorder_list_lines (
  list_id     text not null references public.reorder_lists(id) on delete cascade,
  product_id  text not null references public.products(id) on delete cascade,
  quantity    integer not null check (quantity > 0),
  cost_centre text,
  note        text check (note is null or char_length(note) <= 200),
  sort_order  integer not null default 0,
  primary key (list_id, product_id)
);

comment on table public.reorder_list_lines is
  'The lines of a reorder list. No price is kept: the price is the account''s price when the list is used.';

create index if not exists reorder_list_lines_product_idx on public.reorder_list_lines (product_id);

alter table public.reorder_lists enable row level security;
alter table public.reorder_list_lines enable row level security;

drop policy if exists "members_read_reorder_lists" on public.reorder_lists;
drop policy if exists "operator_read_reorder_lists" on public.reorder_lists;
drop policy if exists "members_read_reorder_list_lines" on public.reorder_list_lines;
drop policy if exists "operator_read_reorder_list_lines" on public.reorder_list_lines;

create policy "members_read_reorder_lists" on public.reorder_lists
  for select to authenticated
  using (public.current_persona() = 'enterprise' and account_id = public.current_account_id());
create policy "operator_read_reorder_lists" on public.reorder_lists
  for select to authenticated
  using (public.current_persona() = 'operator');
create policy "members_read_reorder_list_lines" on public.reorder_list_lines
  for select to authenticated
  using (public.current_persona() = 'enterprise' and exists (
    select 1 from public.reorder_lists l
     where l.id = reorder_list_lines.list_id and l.account_id = public.current_account_id()));
create policy "operator_read_reorder_list_lines" on public.reorder_list_lines
  for select to authenticated
  using (public.current_persona() = 'operator');

revoke all on public.reorder_lists from public, anon;
revoke all on public.reorder_list_lines from public, anon;
revoke insert, update, delete, truncate, references, trigger on public.reorder_lists from authenticated;
revoke insert, update, delete, truncate, references, trigger on public.reorder_list_lines from authenticated;
grant select on public.reorder_lists to authenticated;
grant select on public.reorder_list_lines to authenticated;

/* ======================================================== 2. who may === */

/* The caller's account, or 42501. `p_write` also asks that they can raise
   requisitions. Only the calls below use it. */
create or replace function public.reorder_caller(p_write boolean)
returns text language plpgsql security definer set search_path = public as $$
<<rc>>
declare
  v_uid     uuid := auth.uid();
  v_account text;
  v_raise   boolean;
begin
  if v_uid is null or public.current_persona() is distinct from 'enterprise' then
    raise exception using errcode = '42501',
      message = 'Reorder lists belong to a business account. Sign in as a member of one.';
  end if;
  v_account := public.current_account_id();
  select u.can_raise into v_raise
    from public.enterprise_users u
   where u.user_id = v_uid and u.account_id = v_account and u.status = 'active'
   order by u.sort_order
   limit 1;
  if not found then
    raise exception using errcode = '42501',
      message = 'You are not an active member of a business account, so there are no reorder lists for you.';
  end if;
  if p_write and not coalesce(v_raise, false) then
    raise exception using errcode = '42501',
      message = 'Only a user who can raise requisitions can change or use a reorder list. You can view them.';
  end if;
  return v_account;
end rc $$;

revoke all on function public.reorder_caller(boolean) from public, anon, authenticated;

/* ===================================================== 3. save and delete === */

/* One copy of the call, with the version it read (p_expected_updated_at) and
   "keep the lines" (p_lines null). Re-runs replace the earlier three-argument one. */
drop function if exists public.save_reorder_list(text, text, jsonb);

create or replace function public.save_reorder_list(
  p_list_id text, p_name text, p_lines jsonb, p_expected_updated_at timestamptz default null)
returns jsonb language plpgsql security definer set search_path = public as $$
<<sv>>
declare
  v_account text := public.reorder_caller(true);
  v_uid     uuid := auth.uid();
  v_actor   text := public.enquiry_actor_name();
  v_name    text := btrim(coalesce(p_name, ''));
  v_id      text;
  v_at      timestamptz;
  v_line    jsonb;
  v_n       integer := 0;
  v_pid     text;
  v_qty     integer;
  v_cc      text;
  v_note    text;
  v_seen    text[] := array[]::text[];
begin
  if char_length(v_name) < 1 or char_length(v_name) > 80 then
    raise exception 'A list needs a name of 1 to 80 characters.';
  end if;
  if p_lines is null and p_list_id is null then
    raise exception 'A new list needs its lines, even if there are none.';
  end if;
  if p_lines is not null and jsonb_typeof(p_lines) <> 'array' then
    raise exception 'The list''s lines must be a list.';
  end if;
  if p_lines is not null and jsonb_array_length(p_lines) > 200 then
    raise exception 'A reorder list holds at most 200 lines, not %.', jsonb_array_length(p_lines);
  end if;

  if p_list_id is not null then
    /* Another account's list and a missing one answer the same. */
    select l.id, l.updated_at into v_id, v_at
      from public.reorder_lists l where l.id = p_list_id and l.account_id = v_account for update;
    if v_id is null then
      raise exception using errcode = 'P0002', message = 'There is no such reorder list. It may have been deleted.';
    end if;
    if p_expected_updated_at is not null and v_at is distinct from p_expected_updated_at then
      raise exception using errcode = '40001',
        message = 'A colleague changed this list since you opened it. Reload it and make your change again.';
    end if;
  end if;

  if exists (select 1 from public.reorder_lists l
              where l.account_id = v_account and lower(btrim(l.name)) = lower(v_name)
                and l.id is distinct from p_list_id) then
    raise exception using errcode = '23505',
      message = format('You already have a list called %s. Choose another name.', v_name);
  end if;

  if v_id is null then
    insert into public.reorder_lists (account_id, name, created_by, created_by_name, updated_by, updated_by_name)
    values (v_account, v_name, v_uid, v_actor, v_uid, v_actor)
    returning id, updated_at into v_id, v_at;
  else
    update public.reorder_lists l
       set name = v_name, updated_by = v_uid, updated_by_name = v_actor, updated_at = now()
     where l.id = v_id
    returning l.updated_at into v_at;
  end if;

  /* Lines are replaced only when they were sent: a rename keeps what is stored. */
  if p_lines is not null then
    delete from public.reorder_list_lines x where x.list_id = v_id;
    for v_line in select value from jsonb_array_elements(p_lines) loop
      v_n := v_n + 1;
      if jsonb_typeof(v_line) <> 'object' then
        raise exception 'Line % of the list is not a line.', v_n;
      end if;
      v_pid := nullif(btrim(v_line ->> 'product_id'), '');
      if v_pid is null then
        raise exception 'Line % of the list names no product.', v_n;
      end if;
      if not exists (select 1 from public.products p
                      where p.id = v_pid and 'enterprise' = any (coalesce(p.audiences, array[]::text[]))) then
        raise exception 'Line % of the list names a listing that is not sold to business accounts.', v_n;
      end if;
      if v_pid = any (sv.v_seen) then
        raise exception 'Line % of the list repeats a product. Put it on once, with the quantity you want.', v_n;
      end if;
      v_seen := v_seen || v_pid;
      if coalesce(v_line ->> 'quantity', '') !~ '^\s*[0-9]{1,6}\s*$' then
        raise exception 'Line %: ask for a whole number, at least one and at most 100000.', v_n;
      end if;
      v_qty := (v_line ->> 'quantity')::integer;
      if v_qty < 1 or v_qty > 100000 then
        raise exception 'Line %: ask for a whole number, at least one and at most 100000.', v_n;
      end if;
      v_cc := nullif(btrim(coalesce(v_line ->> 'cost_centre', '')), '');
      if v_cc is not null and not exists (
           select 1 from public.enterprise_cost_centres c where c.id = v_cc and c.account_id = v_account) then
        raise exception 'Line %: that cost centre is not one of your account''s.', v_n;
      end if;
      v_note := nullif(btrim(coalesce(v_line ->> 'note', '')), '');
      if v_note is not null and char_length(v_note) > 200 then
        raise exception 'Line %: a note is at most 200 characters.', v_n;
      end if;
      insert into public.reorder_list_lines (list_id, product_id, quantity, cost_centre, note, sort_order)
      values (v_id, v_pid, v_qty, v_cc, v_note, v_n);
    end loop;
  else
    select count(*)::integer into v_n from public.reorder_list_lines x where x.list_id = v_id;
  end if;

  return jsonb_build_object('id', v_id, 'name', v_name, 'lines', v_n, 'updated_at', v_at);
end sv $$;

revoke all on function public.save_reorder_list(text, text, jsonb, timestamptz) from public, anon;
grant execute on function public.save_reorder_list(text, text, jsonb, timestamptz) to authenticated;

create or replace function public.delete_reorder_list(p_list_id text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<dl>>
declare
  v_account text := public.reorder_caller(true);
  v_n       integer;
begin
  /* Another account's list and a missing one answer the same: nothing deleted. */
  delete from public.reorder_lists l where l.id = p_list_id and l.account_id = v_account;
  get diagnostics v_n = row_count;
  return jsonb_build_object('deleted', v_n);
end dl $$;

revoke all on function public.delete_reorder_list(text) from public, anon;
grant execute on function public.delete_reorder_list(text) to authenticated;

/* ===================================================== 4. add to a requisition === */

create or replace function public.add_list_to_requisition(p_list_id text)
returns jsonb language plpgsql security definer set search_path = public as $$
<<al>>
declare
  v_account text := public.reorder_caller(true);
  v_uid     uuid := auth.uid();
  v_market  text;
  v_acur    text;
  v_basket  text;
  v_cur     text;
  v_lines   jsonb := '[]'::jsonb;
  v_before  jsonb := '{}'::jsonb;
  v_model   text;
  v_added   jsonb := '[]'::jsonb;
  v_skipped jsonb := '[]'::jsonb;
  v_capped  jsonb := '[]'::jsonb;
  v_flagged jsonb := '[]'::jsonb;
  v_saved   jsonb;
  v_ccs     jsonb;
  v_one     text;
  v_nocc    integer;
  v_why     text;
  v_book    numeric;
  v_floor   numeric;
  v_ap      numeric;
  v_price   numeric;
  v_idx     integer;
  v_had     integer;
  v_pm      text;
  r         record;
  pr        record;
begin
  /* Another account's list and a missing one answer the same. */
  if not exists (select 1 from public.reorder_lists l where l.id = p_list_id and l.account_id = v_account) then
    raise exception using errcode = 'P0002', message = 'There is no such reorder list. It may have been deleted.';
  end if;

  select a.market, a.currency into v_market, v_acur from public.enterprise_accounts a where a.id = v_account;

  select b.id, b.currency into v_basket, v_cur from public.requisition_baskets b where b.user_id = v_uid;
  if v_basket is not null then
    v_lines := coalesce(public.requisition_basket_json(v_basket) -> 'lines', '[]'::jsonb);
    v_model := v_lines -> 0 ->> 'model';
    /* The stock flags already on the basket, so only new ones are reported. */
    select coalesce(jsonb_object_agg(o.value ->> 'product_id', o.value ->> 'stock_note'), '{}'::jsonb) into v_before
      from jsonb_array_elements(v_lines) o where (o.value ->> 'stock_note') is not null;
  end if;
  v_cur := coalesce(v_cur, v_acur);

  for r in
    select ll.product_id, ll.quantity
      from public.reorder_list_lines ll
     where ll.list_id = p_list_id
     order by ll.sort_order, ll.product_id
  loop
    v_why := null;
    select p.id, p.name, p.status, p.audiences, p.seller, p.partner_id, p.model, p.category_id, p.unit,
           p.price, p.currency
      into pr from public.products p where p.id = r.product_id;

    if pr.id is null then
      v_why := 'It is no longer listed.';
    end if;
    if v_why is null and pr.status is distinct from 'live' then
      v_why := 'It is retired.';
    end if;
    if v_why is null and not ('enterprise' = any (coalesce(pr.audiences, array[]::text[]))) then
      v_why := 'Your account cannot buy it.';
    end if;
    if v_why is null
       and exists (select 1 from public.product_markets m where m.product_id = r.product_id)
       and not exists (select 1 from public.product_markets m where m.product_id = r.product_id and m.market_code = v_market) then
      v_why := 'It is not sold in your market.';
    end if;
    /* The panel's own rule: a quoted line is its own line at its own price. */
    if v_why is null and exists (
         select 1 from jsonb_array_elements(v_lines) o
          where o.value ->> 'product_id' = r.product_id and (o.value ->> 'quote_line_id') is not null) then
      v_why := 'It is in your requisition at a quoted price and quantity. Raise that first, or remove it.';
    end if;

    if v_why is null then
      v_book := null; v_floor := null; v_ap := null;
      select round(pp.price, 2), round(pp.floor_price, 2) into v_book, v_floor
        from public.product_prices pp where pp.product_id = r.product_id and pp.currency = v_cur;
      if v_book is null and pr.currency = v_cur then
        v_book := round(pr.price, 2);
      end if;
      if v_book is null or v_book <= 0 then
        v_why := format('It has no price in %s, the currency of your requisition.', v_cur);
      end if;
    end if;

    if v_why is null then
      select round(ap.unit_price, 2) into v_ap
        from public.account_prices ap
       where ap.account_id = v_account and ap.product_id = r.product_id and ap.currency = v_cur
         and ap.starts_on <= current_date and (ap.ends_on is null or ap.ends_on >= current_date)
       order by ap.starts_on desc
       limit 1;
      v_price := v_book;
      v_pm := 'oneoff';
      if pr.model = 'monthly' then
        v_pm := 'monthly';
      end if;
      if v_ap is not null then
        v_price := least(v_book, greatest(v_ap, coalesce(v_floor, 0)));
      end if;
      if v_model is not null and v_model is distinct from v_pm then
        v_why := 'It is bought differently from what is already in your requisition (one-off and monthly are raised separately).';
      end if;
    end if;

    if v_why is not null then
      v_skipped := v_skipped || jsonb_build_array(jsonb_build_object(
        'product_id', r.product_id, 'name', coalesce(pr.name, r.product_id), 'reason', v_why));
    else
      if v_model is null then
        v_model := v_pm;
      end if;
      v_idx := null;
      select (o.i - 1)::integer into v_idx
        from jsonb_array_elements(v_lines) with ordinality as o(value, i)
       where o.value ->> 'product_id' = r.product_id
         and (o.value ->> 'bundle_selection_id') is null
         and (o.value ->> 'quote_line_id') is null
       limit 1;
      if v_idx is not null then
        v_had := (v_lines -> v_idx ->> 'quantity')::integer;
        if v_had + r.quantity > 100000 then
          /* The panel's own ceiling. */
          v_capped := v_capped || jsonb_build_array(jsonb_build_object(
            'product_id', r.product_id, 'name', pr.name, 'quantity', 100000));
          v_lines := jsonb_set(v_lines, array[v_idx::text, 'quantity'], to_jsonb(100000));
        else
          v_lines := jsonb_set(v_lines, array[v_idx::text, 'quantity'], to_jsonb(v_had + r.quantity));
        end if;
      else
        v_lines := v_lines || jsonb_build_array(jsonb_build_object(
          'product_id', r.product_id, 'name', pr.name, 'seller', coalesce(pr.seller, ''),
          'partner_id', pr.partner_id, 'quantity', r.quantity, 'unit_price', v_price,
          'model', v_pm,
          'vertical', pr.category_id, 'unit', pr.unit,
          'on_contract', v_ap is not null));
      end if;
      v_added := v_added || jsonb_build_array(jsonb_build_object(
        'product_id', r.product_id, 'name', pr.name, 'quantity', r.quantity));
    end if;
  end loop;

  if jsonb_array_length(v_added) > 0 then
    /* The existing path: the stock flag and cap are decided there. */
    v_saved := public.save_requisition_basket(v_cur, v_lines);
    update public.reorder_lists l set last_used_at = now() where l.id = p_list_id;
    select coalesce(jsonb_agg(jsonb_build_object('product_id', x.value ->> 'product_id',
                                                 'name', x.value ->> 'name', 'note', x.value ->> 'stock_note')), '[]'::jsonb)
      into v_flagged
      from jsonb_array_elements(coalesce(v_saved -> 'basket' -> 'lines', '[]'::jsonb)) as x(value)
     where (x.value ->> 'stock_note') is not null
       and (v_before ->> (x.value ->> 'product_id')) is distinct from (x.value ->> 'stock_note')
       and exists (select 1 from jsonb_array_elements(v_added) a where a.value ->> 'product_id' = x.value ->> 'product_id');
  end if;

  /* The cost centres of the lines that went in, by name. One shared by every
     added line is offered for the screen to pre-select; several are only named. */
  select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'name', c.name) order by c.name), '[]'::jsonb) into v_ccs
    from public.enterprise_cost_centres c
   where c.account_id = v_account
     and c.id in (select ll.cost_centre from public.reorder_list_lines ll
                   where ll.list_id = p_list_id and ll.cost_centre is not null
                     and ll.product_id in (select a.value ->> 'product_id' from jsonb_array_elements(v_added) a));
  select count(*)::integer into v_nocc
    from public.reorder_list_lines ll
   where ll.list_id = p_list_id and ll.cost_centre is null
     and ll.product_id in (select a.value ->> 'product_id' from jsonb_array_elements(v_added) a);
  v_one := null;
  if jsonb_array_length(v_ccs) = 1 and v_nocc = 0 then
    v_one := v_ccs -> 0 ->> 'id';
  end if;

  return jsonb_build_object('added', v_added, 'skipped', v_skipped, 'capped', v_capped, 'flagged', v_flagged,
                            'currency', v_cur, 'cost_centres', v_ccs, 'cost_centre', v_one);
end al $$;

revoke all on function public.add_list_to_requisition(text) from public, anon;
grant execute on function public.add_list_to_requisition(text) to authenticated;

/* ====================================================== 5. self-check === */

do $$
<<chk>>
declare
  v_raiser  uuid;
  v_acc     text;
  v_reader  uuid;
  v_other   uuid;
  v_cur     text;
  v_mkt     text;
  v_good    text;
  v_good2   text;
  v_dead    text;
  v_list    text;
  v_list2   text;
  v_res     jsonb;
  v_n       integer;
  v_order_lines jsonb;
  v_nm      text := 'ZZ self-check ' || left(gen_random_uuid()::text, 8);
  v_euid    text;
  v_vert    text;
  v_price   numeric;
  v_qty     integer;
  v_err     text;
begin
  if not public.is_scheduler() then
    raise exception 'This session (%) is not one the schedule runs as, so the checks below would be refused.', session_user;
  end if;

  /* ---- the shape ---- */
  if to_regclass('public.reorder_lists') is null or to_regclass('public.reorder_list_lines') is null then
    raise exception 'the reorder list tables are missing';
  end if;
  if not exists (select 1 from pg_class where oid = 'public.reorder_lists'::regclass and relrowsecurity)
     or not exists (select 1 from pg_class where oid = 'public.reorder_list_lines'::regclass and relrowsecurity) then
    raise exception 'a reorder list table has no row-level security';
  end if;
  if has_table_privilege('anon', 'public.reorder_lists', 'select')
     or has_table_privilege('authenticated', 'public.reorder_lists', 'insert')
     or has_table_privilege('authenticated', 'public.reorder_list_lines', 'update') then
    raise exception 'a reorder list table is open to anonymous reads or to direct writes';
  end if;
  if has_function_privilege('anon', 'public.save_reorder_list(text,text,jsonb,timestamptz)', 'execute')
     or has_function_privilege('anon', 'public.delete_reorder_list(text)', 'execute')
     or has_function_privilege('anon', 'public.add_list_to_requisition(text)', 'execute')
     or not has_function_privilege('authenticated', 'public.add_list_to_requisition(text)', 'execute') then
    raise exception 'the reorder list calls have the wrong grants';
  end if;

  /* ---- personas ---- */
  select u.user_id, u.account_id into v_raiser, v_acc
    from public.enterprise_users u join public.profiles pr on pr.id = u.user_id
   where pr.persona = 'enterprise' and pr.account_id = u.account_id and u.status = 'active' and u.can_raise
   order by u.account_id, u.sort_order limit 1;
  if v_raiser is null then
    raise notice 'REORDER LISTS SELF-CHECK: no business user who can raise requisitions, so the behaviour checks did not run.';
    return;
  end if;
  select u.user_id into v_reader
    from public.enterprise_users u join public.profiles pr on pr.id = u.user_id
   where pr.persona = 'enterprise' and pr.account_id = u.account_id and u.status = 'active' and not u.can_raise
     and u.account_id = v_acc
   order by u.sort_order limit 1;
  select u.user_id into v_other
    from public.enterprise_users u join public.profiles pr on pr.id = u.user_id
   where pr.persona = 'enterprise' and pr.account_id = u.account_id and u.status = 'active' and u.can_raise
     and u.account_id <> v_acc
   order by u.account_id, u.sort_order limit 1;

  select a.currency, a.market into v_cur, v_mkt from public.enterprise_accounts a where a.id = v_acc;

  /* A product the account can buy in its currency, one-off, and a second. */
  select x.id into v_good from (
    select p.id from public.products p
     where p.status = 'live' and 'enterprise' = any (p.audiences) and p.model <> 'monthly'
       and exists (select 1 from public.product_prices pp where pp.product_id = p.id and pp.currency = v_cur and pp.price > 0)
       and (not exists (select 1 from public.product_markets m where m.product_id = p.id)
            or exists (select 1 from public.product_markets m where m.product_id = p.id and m.market_code = v_mkt))
       and coalesce(public.basket_stock_left(p.id), 1000000) >= 5
     order by p.id limit 2) x order by x.id limit 1;
  select x.id into v_good2 from (
    select p.id from public.products p
     where p.status = 'live' and 'enterprise' = any (p.audiences) and p.model <> 'monthly'
       and exists (select 1 from public.product_prices pp where pp.product_id = p.id and pp.currency = v_cur and pp.price > 0)
       and (not exists (select 1 from public.product_markets m where m.product_id = p.id)
            or exists (select 1 from public.product_markets m where m.product_id = p.id and m.market_code = v_mkt))
       and coalesce(public.basket_stock_left(p.id), 1000000) >= 5
       and p.id <> coalesce(v_good, '')
     order by p.id limit 1) x;
  select p.id into v_dead from public.products p
   where p.status <> 'live' and 'enterprise' = any (p.audiences) order by p.id limit 1;

  begin
    perform set_config('request.jwt.claims', null, true);

    if v_good is null then
      raise notice 'REORDER LISTS SELF-CHECK: no product this account can buy, so the behaviour checks did not run.';
    else
      /* An empty basket, so what lands in it is this check's. */
      delete from public.requisition_baskets b where b.user_id = v_raiser;

      /* Lines from an order of the account, when it has one (the app builds them the same way). */
      select jsonb_agg(jsonb_build_object('product_id', t.product_id, 'quantity', t.q)) into v_order_lines from (
        select oi.product_id, least(sum(oi.quantity), 100000)::integer as q
          from public.order_items oi join public.orders o on o.id = oi.order_id
         where o.account_id = v_acc and oi.bundle_selection_id is null
           and oi.product_id in (v_good, coalesce(v_good2, v_good))
         group by oi.product_id) t;
      if v_order_lines is null then
        v_order_lines := jsonb_build_array(jsonb_build_object('product_id', v_good, 'quantity', 2, 'note', 'Self-check'));
      end if;

      /* 1: a list is saved, by a raiser, and the account's members read it. */
      perform set_config('request.jwt.claims', json_build_object('sub', v_raiser, 'role', 'authenticated')::text, true);
      set local role authenticated;
      begin
        v_res := public.save_reorder_list(null, v_nm, v_order_lines);
        v_list := v_res ->> 'id';
        if v_dead is not null then
          v_res := public.save_reorder_list(null, v_nm || ' retired',
            jsonb_build_array(jsonb_build_object('product_id', v_good, 'quantity', 3),
                              jsonb_build_object('product_id', v_dead, 'quantity', 1)));
          v_list2 := v_res ->> 'id';
        end if;
        select count(*) into v_n from public.reorder_lists l where l.id = v_list;
        if v_n <> 1 then raise exception 'the account''s own list could not be read by its raiser'; end if;
      exception when others then
        reset role;
        raise;
      end;
      reset role;
      select count(*) into v_n from public.reorder_list_lines x where x.list_id = v_list;
      if v_n < 1 then raise exception 'a list saved from an order has no lines'; end if;
      select count(*) into v_n from public.reorder_lists l where l.id = v_list and l.account_id = v_acc and l.created_by_name is not null;
      if v_n <> 1 then raise exception 'the saved list is not the account''s, or does not say who made it'; end if;

      /* The name is unique within the account. */
      perform set_config('request.jwt.claims', json_build_object('sub', v_raiser, 'role', 'authenticated')::text, true);
      set local role authenticated;
      begin
        perform public.save_reorder_list(null, upper(v_nm), '[]'::jsonb);
        reset role;
        raise exception 'two lists with one name were accepted';
      exception when unique_violation then
        reset role;
      end;

      /* A list changed since it was read is refused; a rename keeps the stored lines. */
      select count(*) into v_qty from public.reorder_list_lines x where x.list_id = v_list;
      perform set_config('request.jwt.claims', json_build_object('sub', v_raiser, 'role', 'authenticated')::text, true);
      set local role authenticated;
      begin
        perform public.save_reorder_list(v_list, v_nm, '[]'::jsonb, now() - interval '1 day');
        reset role;
        raise exception 'a list changed since it was read was overwritten';
      exception when serialization_failure then
        reset role;
      end;
      set local role authenticated;
      begin
        perform public.save_reorder_list(v_list, v_nm || ' renamed', null);
        perform public.save_reorder_list(v_list, v_nm, null);
      exception when others then
        reset role;
        raise;
      end;
      reset role;
      select count(*) into v_n from public.reorder_list_lines x where x.list_id = v_list;
      if v_n <> v_qty then raise exception 'a rename changed the list''s lines (% before, % after)', v_qty, v_n; end if;

      /* 2: add to requisition goes through the basket path. */
      perform set_config('request.jwt.claims', json_build_object('sub', v_raiser, 'role', 'authenticated')::text, true);
      set local role authenticated;
      begin
        v_res := public.add_list_to_requisition(v_list);
      exception when others then
        reset role;
        raise;
      end;
      reset role;
      if jsonb_array_length(v_res -> 'added') < 1 then
        raise exception 'nothing was added to the requisition from the list: %', v_res;
      end if;
      select count(*) into v_n
        from public.requisition_baskets b join public.requisition_basket_lines bl on bl.basket_id = b.id
       where b.user_id = v_raiser and bl.product_id = v_good;
      if v_n <> 1 then raise exception 'the list''s product is not in the requisition basket once (%)', v_n; end if;
      select count(*) into v_n from public.reorder_lists l where l.id = v_list and l.last_used_at is not null;
      if v_n <> 1 then raise exception 'using a list did not stamp when it was last used'; end if;

      /* The price put on the line is one the requisition's own price guard accepts. */
      select bl.unit_price, bl.vertical into v_price, v_vert
        from public.requisition_baskets b join public.requisition_basket_lines bl on bl.basket_id = b.id
       where b.user_id = v_raiser and bl.product_id = v_good;
      select u.id into v_euid from public.enterprise_users u
       where u.user_id = v_raiser and u.account_id = v_acc order by u.sort_order limit 1;
      perform set_config('request.jwt.claims', json_build_object('sub', v_raiser, 'role', 'authenticated')::text, true);
      set local role authenticated;
      begin
        insert into public.enterprise_requisitions
          (id, account_id, raised_by, raised_on, raised_at, title, vertical, cost_centre, amount, currency, model,
           reason, need, policy_note, state, sort_order)
        values ('REQ-ZZ29', v_acc, v_euid, current_date, 'Just now', 'ZZ reorder list self-check', v_vert, null,
                round(v_price, 2), v_cur, 'oneoff', 'Self-check', 'none', 'Self-check', 'pending', 0);
        insert into public.enterprise_requisition_lines
          (id, requisition_id, product_id, name, seller, quantity, unit_price, line_total, sort_order)
        select 'RL-ZZ29-1', 'REQ-ZZ29', p.id, p.name, coalesce(p.seller, ''), 1, round(v_price, 2), round(v_price, 2), 1
          from public.products p where p.id = v_good;
        reset role;
      exception when others then
        v_err := sqlerrm;
        reset role;
        if v_err like 'The price of%has changed%' then
          raise exception 'the price a list puts on a line (%) is not the one the requisition price guard accepts: %', v_price, v_err;
        end if;
        raise notice 'REORDER LISTS SELF-CHECK: the price probe did not reach the price guard (%), so it did not run.', v_err;
      end;

      /* 3: a retired product is skipped and named, and nothing takes its place. */
      if v_dead is null then
        raise notice 'REORDER LISTS SELF-CHECK: no retired product on file, so the skip check did not run.';
      else
        perform set_config('request.jwt.claims', json_build_object('sub', v_raiser, 'role', 'authenticated')::text, true);
        set local role authenticated;
        begin
          v_res := public.add_list_to_requisition(v_list2);
        exception when others then
          reset role;
          raise;
        end;
        reset role;
        select count(*) into v_n from jsonb_array_elements(v_res -> 'skipped') s
         where s.value ->> 'product_id' = v_dead and s.value ->> 'reason' is not null;
        if v_n <> 1 then raise exception 'the retired product was not skipped and named: %', v_res;
        end if;
        select count(*) into v_n
          from public.requisition_baskets b join public.requisition_basket_lines bl on bl.basket_id = b.id
         where b.user_id = v_raiser and bl.product_id = v_dead;
        if v_n <> 0 then raise exception 'a retired product reached the requisition basket'; end if;
      end if;

      /* 4: another account is refused. */
      if v_other is null then
        raise notice 'REORDER LISTS SELF-CHECK: no second account with a raiser, so the other-account check did not run.';
      else
        perform set_config('request.jwt.claims', json_build_object('sub', v_other, 'role', 'authenticated')::text, true);
        set local role authenticated;
        select count(*) into v_n from public.reorder_lists l where l.id = v_list;
        if v_n <> 0 then reset role; raise exception 'another account read this account''s list'; end if;
        begin
          perform public.save_reorder_list(v_list, 'Taken over', '[]'::jsonb);
          reset role;
          raise exception 'another account changed this account''s list';
        exception when no_data_found then
          reset role;
        end;
        set local role authenticated;
        begin
          v_res := public.delete_reorder_list(v_list);
          reset role;
        exception when others then
          reset role;
          raise;
        end;
        if (v_res ->> 'deleted')::integer <> 0
           or not exists (select 1 from public.reorder_lists l where l.id = v_list) then
          raise exception 'another account deleted this account''s list';
        end if;
        set local role authenticated;
        begin
          perform public.add_list_to_requisition(v_list);
          reset role;
          raise exception 'another account used this account''s list';
        exception when no_data_found then
          reset role;
        end;
      end if;

      /* 5: a read-only member of the same account reads, and cannot write or use. */
      if v_reader is null then
        raise notice 'REORDER LISTS SELF-CHECK: no member who cannot raise requisitions, so the read-only check did not run.';
      else
        perform set_config('request.jwt.claims', json_build_object('sub', v_reader, 'role', 'authenticated')::text, true);
        set local role authenticated;
        select count(*) into v_n from public.reorder_lists l where l.id = v_list;
        if v_n <> 1 then reset role; raise exception 'a read-only member could not read the account''s list'; end if;
        select count(*) into v_n from public.reorder_list_lines x where x.list_id = v_list;
        if v_n < 1 then reset role; raise exception 'a read-only member could not read the list''s lines'; end if;
        begin
          perform public.save_reorder_list(null, 'ZZ viewer list', '[]'::jsonb);
          reset role;
          raise exception 'a user who cannot raise requisitions saved a list';
        exception when insufficient_privilege then
          reset role;
        end;
        set local role authenticated;
        begin
          perform public.delete_reorder_list(v_list);
          reset role;
          raise exception 'a user who cannot raise requisitions deleted a list';
        exception when insufficient_privilege then
          reset role;
        end;
        set local role authenticated;
        begin
          perform public.add_list_to_requisition(v_list);
          reset role;
          raise exception 'a user who cannot raise requisitions used a list';
        exception when insufficient_privilege then
          reset role;
        end;
      end if;

      /* 6: a raiser deletes a list, lines and all. */
      perform set_config('request.jwt.claims', json_build_object('sub', v_raiser, 'role', 'authenticated')::text, true);
      set local role authenticated;
      begin
        v_res := public.delete_reorder_list(v_list);
      exception when others then
        reset role;
        raise;
      end;
      reset role;
      select count(*) into v_n from public.reorder_lists l where l.id = v_list;
      if v_n <> 0 or exists (select 1 from public.reorder_list_lines x where x.list_id = v_list) then
        raise exception 'a deleted list is still there';
      end if;
    end if;

    raise exception using errcode = 'ZZ999', message = 'rolling the reorder lists check back';
  exception when sqlstate 'ZZ999' then
    null;
  end;
  perform set_config('request.jwt.claims', null, true);
end chk $$;

notify pgrst, 'reload schema';

commit;
