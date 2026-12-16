-- BarterHub admin screen: who is an admin, the review queue, and the actions an admin can take.

-- 1. Admins ---------------------------------------------------------------
create table private.admins (
  member_id uuid primary key references public.members(id) on delete cascade,
  added_at timestamptz not null default now()
);
-- Admins are added by hand in SQL, not in this public file:
--   insert into private.admins (member_id) values ('<member uuid>');

create or replace function private.require_admin() returns uuid
language plpgsql stable security definer set search_path = '' as $$
declare me uuid := (select auth.uid());
begin
  if me is null or not exists (select 1 from private.admins where member_id = me) then
    raise exception 'Admins only';
  end if;
  return me;
end $$;

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from private.admins where member_id = (select auth.uid()));
$$;
revoke all on function public.is_admin() from public, anon;
grant execute on function public.is_admin() to authenticated;

-- 2. Flag outcomes ----------------------------------------------------------
alter table public.flags
  add column resolved_at timestamptz,
  add column resolved_by uuid references public.members(id) on delete set null,
  add column resolution text check (resolution is null or length(resolution) <= 1000);
create index flags_open_idx on public.flags(created_at) where status = 'open';
create index flags_resolved_by_idx on public.flags(resolved_by);

-- 3. The queue ------------------------------------------------------------
create or replace function public.admin_queue() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform private.require_admin();
  return jsonb_build_object(
    'flags', coalesce((select jsonb_agg(x order by x.created_at) from (
      select f.id, f.reason, f.report_kind, f.detail, f.created_at,
             f.member_id, m.display_name as member_name, m.status as member_status, m.verified_local,
             f.item_id, i.title as item_title, i.status as item_status,
             r.display_name as reported_by_name,
             (select count(*) from public.flags f2 where f2.member_id = f.member_id) as member_flag_count
      from public.flags f
      left join public.members m on m.id = f.member_id
      left join public.items i on i.id = f.item_id
      left join public.members r on r.id = f.reported_by
      where f.status = 'open') x), '[]'::jsonb),
    'disputes', coalesce((select jsonb_agg(x order by x.created_at) from (
      select d.swap_id, d.reason, d.created_at, s.status as swap_status,
             coalesce(rb.display_name, 'Automatic') as raised_by_name,
             (select jsonb_agg(distinct mm.display_name) from private.swap_people(d.swap_id) p
                join public.members mm on mm.id = p) as people
      from public.swap_disputes d
      join public.swaps s on s.id = d.swap_id
      left join public.members rb on rb.id = d.raised_by
      where d.status = 'open') x), '[]'::jsonb),
    'members', coalesce((select jsonb_agg(x order by x.display_name) from (
      select id, display_name, area, status, verified_local, founder, token_balance, created_at
      from public.members) x), '[]'::jsonb));
end $$;
revoke all on function public.admin_queue() from public, anon;
grant execute on function public.admin_queue() to authenticated;

-- 4. Actions --------------------------------------------------------------
create or replace function public.admin_close_flag(p_flag_id bigint, p_outcome text, p_note text default null)
returns void language plpgsql security definer set search_path = '' as $$
declare me uuid := private.require_admin();
begin
  if p_outcome not in ('cleared','actioned') then raise exception 'Outcome must be cleared or actioned'; end if;
  update public.flags set status = p_outcome, resolved_at = now(), resolved_by = me,
         resolution = nullif(trim(left(p_note, 1000)), '')
   where id = p_flag_id and status = 'open';
  if not found then raise exception 'That flag is already closed'; end if;
end $$;

create or replace function public.admin_withdraw_item(p_item_id bigint)
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform private.require_admin();
  update public.items set status = 'withdrawn' where id = p_item_id and status = 'listed';
  if not found then raise exception 'Only a listed item can be taken down (it may be in a swap)'; end if;
end $$;

create or replace function public.admin_set_member_status(p_member uuid, p_status text)
returns void language plpgsql security definer set search_path = '' as $$
declare me uuid := private.require_admin();
begin
  if p_status not in ('active','flagged','suspended') then raise exception 'Unknown status'; end if;
  if p_member = me and p_status <> 'active' then raise exception 'You cannot suspend yourself'; end if;
  update public.members set status = p_status where id = p_member;
end $$;

create or replace function public.admin_set_verified(p_member uuid, p_verified boolean)
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform private.require_admin();
  update public.members set verified_local = coalesce(p_verified, false) where id = p_member;
end $$;

create or replace function public.admin_resolve_dispute(p_swap_id bigint, p_outcome text, p_note text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform private.require_admin();
  if p_outcome not in ('complete','cancel') then raise exception 'Outcome must be complete or cancel'; end if;
  if coalesce(trim(p_note), '') = '' then raise exception 'Add a short note for the members'; end if;
  perform private.resolve_dispute(p_swap_id, p_outcome, left(trim(p_note), 1000));
end $$;

do $$
declare f text;
begin
  foreach f in array array[
    'admin_close_flag(bigint, text, text)', 'admin_withdraw_item(bigint)',
    'admin_set_member_status(uuid, text)', 'admin_set_verified(uuid, boolean)',
    'admin_resolve_dispute(bigint, text, text)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
