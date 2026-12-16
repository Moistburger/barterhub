-- BarterHub social side, phase 1: fixed areas, reviews after swaps, trust badges, report and block.

-- 1. Areas ---------------------------------------------------------------
create table public.areas (
  id smallint generated always as identity primary key,
  name text not null unique,
  region text not null,
  sort smallint not null default 100,
  active boolean not null default true
);
alter table public.areas enable row level security;
revoke all on public.areas from anon, authenticated;
grant select on public.areas to anon, authenticated;
create policy "areas read active" on public.areas for select to anon, authenticated using (active);

insert into public.areas (name, region, sort) values
  ('Ashburton','Mid Canterbury',1),('Tinwald','Mid Canterbury',2),('Methven','Mid Canterbury',3),
  ('Rakaia','Mid Canterbury',4),('Hinds','Mid Canterbury',5),('Elgin','Mid Canterbury',6),
  ('Chertsey','Mid Canterbury',7),('Dorie','Mid Canterbury',8),('Fairton','Mid Canterbury',9),
  ('Lauriston','Mid Canterbury',10),('Mayfield','Mid Canterbury',11),('Mount Somers','Mid Canterbury',12),
  ('Pendarves','Mid Canterbury',13),('Staveley','Mid Canterbury',14),('Wakanui','Mid Canterbury',15),
  ('Willowby','Mid Canterbury',16),('Winslow','Mid Canterbury',17),
  ('Geraldine','South Canterbury',30),('Temuka','South Canterbury',31),('Timaru','South Canterbury',32),
  ('Darfield','Selwyn',40),('Leeston','Selwyn',41),('Rolleston','Selwyn',42),
  ('Christchurch','Christchurch',50),
  ('Elsewhere in Canterbury','Other',90),('Elsewhere in New Zealand','Other',91);

alter table public.members
  add column area_id smallint references public.areas(id),
  add column hide_area boolean not null default false,
  add column verified_local boolean not null default false;
create index members_area_id_idx on public.members(area_id);
grant update (area_id, hide_area) on public.members to authenticated;

-- Keep the old free-text area column in step, so existing screens and functions keep working.
create or replace function private.sync_member_area() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'UPDATE' and new.area_id is distinct from old.area_id then
    new.area := (select name from public.areas where id = new.area_id);
  elsif tg_op = 'INSERT' or new.area is distinct from old.area then
    new.area_id := (select id from public.areas where lower(name) = lower(trim(new.area)) and active);
    if new.area_id is not null then new.area := (select name from public.areas where id = new.area_id); end if;
  end if;
  return new;
end $$;
create trigger members_sync_area before insert or update on public.members
  for each row execute function private.sync_member_area();

-- Existing members: pick the area name that appears first in what they typed.
update public.members m set area_id = x.id
from (select distinct on (m2.id) m2.id as member_id, a.id
      from public.members m2 join public.areas a on m2.area ilike '%' || a.name || '%'
      order by m2.id, strpos(lower(m2.area), lower(a.name))) x
where m.id = x.member_id and m.area_id is null;

-- 2. Blocks --------------------------------------------------------------
create table public.member_blocks (
  blocker uuid not null references public.members(id) on delete cascade,
  blocked uuid not null references public.members(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker, blocked),
  check (blocker <> blocked)
);
create index member_blocks_blocked_idx on public.member_blocks(blocked);
alter table public.member_blocks enable row level security;
revoke all on public.member_blocks from anon, authenticated;
grant select, insert, delete on public.member_blocks to authenticated;
create policy "blocks read own" on public.member_blocks for select to authenticated using (blocker = (select auth.uid()));
create policy "blocks add own" on public.member_blocks for insert to authenticated with check (blocker = (select auth.uid()));
create policy "blocks remove own" on public.member_blocks for delete to authenticated using (blocker = (select auth.uid()));

create or replace function private.blocked_between(a uuid, b uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select a is not null and b is not null and a <> b and exists (
    select 1 from public.member_blocks where (blocker = a and blocked = b) or (blocker = b and blocked = a));
$$;

create or replace function private.guard_blocked_leg() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if private.blocked_between(new.from_member, new.to_member) then
    raise exception 'That member is not available';
  end if;
  return new;
end $$;
create trigger swap_legs_guard_blocked before insert on public.swap_legs
  for each row execute function private.guard_blocked_leg();

create or replace function private.guard_blocked_message() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if exists (select 1 from private.swap_people(new.swap_id) p where private.blocked_between(new.sender, p)) then
    raise exception 'That member is not available';
  end if;
  return new;
end $$;
create trigger swap_messages_guard_blocked before insert on public.swap_messages
  for each row execute function private.guard_blocked_message();

-- AI group swaps skip people who have blocked each other.
create or replace function private.propose_new_loops()
 returns integer language plpgsql security definer set search_path = '' as $function$
declare r private.credit_rules; lp record; n integer := 0; used bigint[] := '{}'; ids bigint[];
begin
  select * into r from private.credit_rules;
  select coalesce(array_agg(l.item_id), '{}') into used
    from public.swap_legs l join public.swaps s on s.id = l.swap_id
   where s.status in ('proposed','accepted','disputed') and l.item_id is not null;
  for lp in select * from private.find_loops(4) order by people desc loop
    select array_agg((x->>'item_id')::bigint) into ids from jsonb_array_elements(lp.legs) x;
    continue when ids && used;
    continue when exists (
      select 1 from jsonb_array_elements(lp.legs) a, jsonb_array_elements(lp.legs) b
      where private.blocked_between((a->>'from')::uuid, (b->>'from')::uuid));
    continue when exists (
      select 1 from public.swaps s where s.source = 'ai_match' and s.status in ('declined','expired','cancelled')
        and (select array_agg(item_id order by item_id) from public.swap_legs where swap_id = s.id and item_id is not null)
          = (select array_agg(i order by i) from unnest(ids) i));
    perform private.propose_loop(lp.legs);
    used := used || ids;
    n := n + 1;
    exit when n >= r.loops_per_run;
  end loop;
  return n;
end;
$function$;

-- 3. Reviews -------------------------------------------------------------
create table public.swap_reviews (
  id bigint generated always as identity primary key,
  swap_id bigint not null references public.swaps(id),
  reviewer uuid not null references public.members(id) on delete cascade,
  reviewee uuid not null references public.members(id) on delete cascade,
  rating smallint not null check (rating between 1 and 5),
  note text check (note is null or length(note) <= 500),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (swap_id, reviewer, reviewee),
  check (reviewer <> reviewee)
);
create index swap_reviews_reviewee_idx on public.swap_reviews(reviewee, created_at desc);
create index swap_reviews_reviewer_idx on public.swap_reviews(reviewer);
alter table public.swap_reviews enable row level security;
revoke all on public.swap_reviews from anon, authenticated;
grant select on public.swap_reviews to authenticated;
create policy "reviews read own" on public.swap_reviews for select to authenticated
  using (reviewer = (select auth.uid()) or reviewee = (select auth.uid()));

create or replace function public.leave_review(p_swap_id bigint, p_reviewee uuid, p_rating integer, p_note text default null)
returns void language plpgsql security definer set search_path = '' as $$
declare me uuid := (select auth.uid()); s public.swaps;
begin
  if me is null then raise exception 'Sign in to leave a review'; end if;
  select * into s from public.swaps where id = p_swap_id;
  if s.id is null or s.status <> 'completed' then raise exception 'You can review a swap once it is finished'; end if;
  if s.completed_at < now() - interval '60 days' then raise exception 'Reviews close 60 days after a swap'; end if;
  if me = p_reviewee then raise exception 'You cannot review yourself'; end if;
  if not exists (select 1 from private.swap_people(p_swap_id) x where x = me)
     or not exists (select 1 from private.swap_people(p_swap_id) x where x = p_reviewee)
    then raise exception 'You were not both part of this swap'; end if;
  if p_rating is null or p_rating not between 1 and 5 then raise exception 'Pick 1 to 5 stars'; end if;
  insert into public.swap_reviews (swap_id, reviewer, reviewee, rating, note)
  values (p_swap_id, me, p_reviewee, p_rating, nullif(trim(left(p_note, 500)), ''))
  on conflict (swap_id, reviewer, reviewee)
  do update set rating = excluded.rating, note = excluded.note, updated_at = now();
end $$;
revoke all on function public.leave_review(bigint, uuid, integer, text) from public, anon;
grant execute on function public.leave_review(bigint, uuid, integer, text) to authenticated;

-- 4. Reports -------------------------------------------------------------
alter table public.flags
  add column reported_by uuid references public.members(id) on delete set null,
  add column report_kind text check (report_kind in ('scam','rude','unsafe','not_as_described','spam','other'));
create index flags_reported_by_idx on public.flags(reported_by);
create index if not exists flags_member_id_idx on public.flags(member_id);
create index if not exists flags_item_id_idx on public.flags(item_id);

create or replace function public.report_content(p_member uuid, p_item bigint, p_kind text, p_note text default null)
returns text language plpgsql security definer set search_path = '' as $$
declare me uuid := (select auth.uid()); who uuid := p_member;
begin
  if me is null then raise exception 'Sign in to report'; end if;
  if p_kind not in ('scam','rude','unsafe','not_as_described','spam','other') then raise exception 'Pick a reason'; end if;
  if p_item is not null then
    select owner_id into who from public.items where id = p_item;
    if who is null then raise exception 'That listing is gone'; end if;
  end if;
  if who is null then raise exception 'Nothing to report'; end if;
  if who = me then raise exception 'You cannot report yourself'; end if;
  if exists (select 1 from public.flags where reported_by = me and status = 'open'
             and member_id = who and item_id is not distinct from p_item) then return 'already'; end if;
  if (select count(*) from public.flags where reported_by = me and created_at > now() - interval '1 day') >= 10
    then raise exception 'Too many reports today. Try again tomorrow'; end if;
  insert into public.flags (member_id, item_id, reason, report_kind, detail, reported_by)
  values (who, p_item, 'member_report', p_kind, nullif(trim(left(p_note, 1000)), ''), me);
  return 'reported';
end $$;
revoke all on function public.report_content(uuid, bigint, text, text) from public, anon;
grant execute on function public.report_content(uuid, bigint, text, text) to authenticated;

-- 5. Profiles and names --------------------------------------------------
drop function public.member_names(uuid[]);
create function public.member_names(p_ids uuid[])
returns table(id uuid, display_name text, area text, founder boolean, swaps_completed bigint,
              verified_local boolean, established boolean, rating numeric, review_count bigint)
language sql stable security definer set search_path = '' as $$
  select m.id, m.display_name,
         case when m.hide_area and m.id <> coalesce((select auth.uid()), '00000000-0000-0000-0000-000000000000'::uuid) then null else m.area end,
         m.founder,
         (select count(distinct s.id) from public.swaps s join public.swap_legs l on l.swap_id = s.id
           where s.status = 'completed' and m.id in (l.from_member, l.to_member)),
         m.verified_local, m.established,
         (select round(avg(r.rating), 1) from public.swap_reviews r where r.reviewee = m.id),
         (select count(*) from public.swap_reviews r where r.reviewee = m.id)
  from public.members m where m.id = any(p_ids) and cardinality(p_ids) <= 50;
$$;
revoke all on function public.member_names(uuid[]) from public;
grant execute on function public.member_names(uuid[]) to anon, authenticated;

create or replace function public.member_profile(p_id uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'id', m.id, 'display_name', m.display_name,
    'area', case when m.hide_area and m.id <> coalesce((select auth.uid()), '00000000-0000-0000-0000-000000000000'::uuid) then null else m.area end,
    'founder', m.founder, 'verified_local', m.verified_local, 'established', m.established,
    'member_since', to_char(m.created_at, 'Mon YYYY'),
    'swaps_completed', (select count(distinct s.id) from public.swaps s join public.swap_legs l on l.swap_id = s.id
                         where s.status = 'completed' and m.id in (l.from_member, l.to_member)),
    'rating', (select round(avg(r.rating), 1) from public.swap_reviews r where r.reviewee = m.id),
    'review_count', (select count(*) from public.swap_reviews r where r.reviewee = m.id),
    'reviews', coalesce((select jsonb_agg(x order by x.created_at desc) from (
        select r.rating, r.note, r.created_at, w.display_name as by_name
        from public.swap_reviews r join public.members w on w.id = r.reviewer
        where r.reviewee = m.id order by r.created_at desc limit 10) x), '[]'::jsonb),
    'listed', (select count(*) from public.items i where i.owner_id = m.id and i.status = 'listed'),
    'blocked_by_me', exists (select 1 from public.member_blocks b where b.blocker = (select auth.uid()) and b.blocked = m.id),
    'is_me', m.id = (select auth.uid()))
  from public.members m
  where m.id = p_id and (m.status = 'active' or m.id = (select auth.uid()));
$$;
revoke all on function public.member_profile(uuid) from public;
grant execute on function public.member_profile(uuid) to anon, authenticated;

-- Browse hides hidden areas and anyone you have blocked (or who blocked you).
create or replace function public.browse_items(p_search text default null, p_category text default null, p_kind text default 'have', p_limit integer default 60)
returns table(id bigint, kind text, title text, description text, category text, condition text, asking_credits integer, price_rating text, price_rating_note text, photo_paths text[], owner_id uuid, owner_name text, owner_area text, created_at timestamptz)
language sql stable security definer set search_path = '' as $function$
  select i.id, i.kind, i.title, i.description, i.category, i.condition, i.asking_credits,
         i.price_rating, i.price_rating_note, i.photo_paths, i.owner_id, m.display_name,
         case when m.hide_area then null else m.area end, i.created_at
  from public.items i join public.members m on m.id = i.owner_id and m.status = 'active'
  where i.status = 'listed' and i.kind = coalesce(p_kind, 'have')
    and (p_category is null or i.category = p_category)
    and (p_search is null or i.title ilike '%' || p_search || '%' or i.description ilike '%' || p_search || '%')
    and not private.blocked_between((select auth.uid()), i.owner_id)
  order by i.created_at desc
  limit least(coalesce(p_limit, 60), 200);
$function$;

-- my_summary also returns the new profile settings.
create or replace function public.my_summary()
returns jsonb language sql stable security definer set search_path = '' as $function$
  select jsonb_build_object(
    'display_name', m.display_name, 'area', m.area, 'area_id', m.area_id, 'hide_area', m.hide_area,
    'verified_local', m.verified_local, 'founder', m.founder,
    'balance', m.token_balance, 'limit', m.token_limit,
    'room', private.credit_room(m.id),
    'established', m.established,
    'free_credits_held', private.granted_credits_held(m.id),
    'tier', private.tier_of(m.id),
    'trial_ends', (select max(ends_at) from public.memberships where member_id = m.id and tier = 'trial' and ends_at > now()))
  from public.members m where m.id = (select auth.uid());
$function$;
