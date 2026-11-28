-- 021: visitor flow. Adds an `app_opened` event (the site opened as an installed app, so iPhone
-- "Add to Home Screen" installs and repeat opens can be seen) and stats_flow(): what a group of new visitors
-- did after the landing page, where they left, whether they came back, and how many installed.
--
-- Visitors are credited to the source of their very FIRST event (first touch), so someone who arrives from a
-- Facebook group and later returns by typing the address still counts for Facebook.
-- Cohort = visitors whose first event is inside the date range (and, optionally, from p_source).

alter table public.events drop constraint if exists events_name_check;
alter table public.events add constraint events_name_check check (name in
  ('page_view','explore_map_click','how_it_works_click','install_click','app_installed','app_opened','tour_started','favourite_saved','map_pin_tapped','directions_tapped'));

create or replace function public.stats_flow(p_days int default 7, p_source text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_days  int := greatest(1, least(p_days, 365));
  v_since timestamptz := now() - make_interval(days => greatest(1, least(p_days, 365)));
  res jsonb;
begin
  if not public.is_admin() then raise exception 'not allowed'; end if;

  with first_touch as (
    select distinct on (visitor_id) visitor_id, source, created_at,
           (created_at at time zone 'America/Cancun')::date as first_day
    from public.events order by visitor_id, created_at
  ),
  cohort as (
    select visitor_id, first_day from first_touch
    where created_at >= v_since and (p_source is null or source = p_source)
  ),
  ev as (   -- everything the cohort ever did, so later returns are included
    select e.visitor_id, e.name, e.path, e.created_at,
           (e.created_at at time zone 'America/Cancun')::date as day, c.first_day
    from public.events e join cohort c using (visitor_id)
  ),
  first_visit as (select * from ev where day = first_day and name = 'page_view'),
  nxt as (    -- first page after the landing page, on the first day
    select distinct on (visitor_id) visitor_id,
           case when path like '/gallery/%' then '/gallery/*' else path end as p
    from first_visit where path <> '/' order by visitor_id, created_at
  ),
  last_pg as (  -- last page of the first day: where they dropped off
    select distinct on (visitor_id) visitor_id,
           case when path like '/gallery/%' then '/gallery/*' else path end as p
    from first_visit order by visitor_id, created_at desc
  ),
  back as (select visitor_id from ev group by visitor_id having count(distinct day) >= 2)
  select jsonb_build_object(
    'days', v_days,
    'source', p_source,
    'visitors', (select count(*) from cohort),
    'sources', (select coalesce(jsonb_agg(r order by r.visitors desc), '[]'::jsonb) from (
        select source, count(*) as visitors from first_touch where created_at >= v_since group by source) r),
    'steps', (select jsonb_build_object(
        'gallery_or_map', count(distinct visitor_id) filter (where name = 'page_view' and path in ('/gallery','/map')),
        'mural_page',     count(distinct visitor_id) filter (where name = 'page_view' and path like '/gallery/%'),
        'pin_tapped',     count(distinct visitor_id) filter (where name = 'map_pin_tapped'),
        'directions',     count(distinct visitor_id) filter (where name = 'directions_tapped'),
        'tour_started',   count(distinct visitor_id) filter (where name = 'tour_started'),
        'favourite',      count(distinct visitor_id) filter (where name = 'favourite_saved'),
        'install_click',  count(distinct visitor_id) filter (where name = 'install_click'),
        'installed',      count(distinct visitor_id) filter (where name in ('app_installed','app_opened')),
        'app_opened',     count(distinct visitor_id) filter (where name = 'app_opened')) from ev),
    'next_page', (select coalesce(jsonb_agg(r order by r.visitors desc), '[]'::jsonb) from (
        select p as path, count(*) as visitors from nxt group by p) r),
    'left_at', (select coalesce(jsonb_agg(r order by r.visitors desc), '[]'::jsonb) from (
        select p as path, count(*) as visitors from last_pg group by p) r),
    'came_back', (select count(*) from back)
  ) into res;
  return res;
end $$;

revoke all on function public.stats_flow(int, text) from public, anon;
grant execute on function public.stats_flow(int, text) to authenticated;
