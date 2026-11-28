-- 022: hide link-scanner traffic from Stats.
-- When a post is published or approved, Facebook (and others) open the link in a real headless browser from data
-- centres: several "visitors" appear within seconds, each with one page view and nothing else.
-- Rule (deliberately narrow, so real people who bounce are NOT hidden):
--   a visitor is a likely scanner when their only event is a single page view AND at least 4 other visitors
--   made their first-ever visit within 15 seconds of theirs.
-- stats_summary / stats_flow hide these by default (p_hide_bots) and report how many were hidden.

create or replace function public.likely_scanner_visitors() returns setof text
language sql stable security definer set search_path = public as $$
  with firsts as (
    select distinct on (visitor_id) visitor_id, created_at from public.events order by visitor_id, created_at
  ),
  near as (
    select visitor_id,
           count(*) over (order by extract(epoch from created_at) range between 15 preceding and 15 following) - 1 as n
    from firsts
  )
  select visitor_id from near
  where n >= 4 and visitor_id in (select visitor_id from public.events group by visitor_id having count(*) = 1)
$$;
revoke all on function public.likely_scanner_visitors() from public, anon, authenticated;

drop function if exists public.stats_summary(int);
create or replace function public.stats_summary(p_days int default 7, p_hide_bots boolean default true) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_since timestamptz := now() - make_interval(days => greatest(1, least(p_days, 365)));
  res jsonb;
begin
  if not public.is_admin() then raise exception 'not allowed'; end if;
  with bots as (select visitor_id from public.likely_scanner_visitors() as visitor_id),
  e as (
    select * from public.events
    where created_at >= v_since and (not p_hide_bots or visitor_id not in (select visitor_id from bots))
  ),
  came_back as (
    select visitor_id from public.events
    where visitor_id in (select visitor_id from e)
    group by visitor_id
    having count(distinct (created_at at time zone 'America/Cancun')::date) >= 2
  )
  select jsonb_build_object(
    'days', greatest(1, least(p_days, 365)),
    'hide_bots', p_hide_bots,
    'hidden', (select count(distinct visitor_id) from public.events
               where created_at >= v_since and visitor_id in (select visitor_id from bots)),
    'visitors', (select count(distinct visitor_id) from e),
    'returning', (select count(*) from came_back),
    'pageviews', (select count(*) from e where name = 'page_view'),
    'by_day', (select coalesce(jsonb_agg(r order by r.day), '[]'::jsonb) from (
        select (created_at at time zone 'America/Cancun')::date as day, count(distinct visitor_id) as visitors from e group by 1) r),
    'by_source', (select coalesce(jsonb_agg(r order by r.visitors desc), '[]'::jsonb) from (
        select source,
          count(distinct visitor_id) as visitors,
          count(distinct visitor_id) filter (where name = 'page_view' and path in ('/gallery','/map')) as explored,
          count(distinct visitor_id) filter (where name = 'tour_started') as tours,
          count(distinct visitor_id) filter (where name = 'favourite_saved') as favourites,
          count(distinct visitor_id) filter (where name in ('install_click','app_installed')) as installs
        from e group by source) r),
    'by_country', (select coalesce(jsonb_agg(r order by r.visitors desc), '[]'::jsonb) from (
        select coalesce(country, '??') as country, count(distinct visitor_id) as visitors from e group by 1 order by 2 desc limit 15) r),
    'by_device', (select coalesce(jsonb_agg(r order by r.visitors desc), '[]'::jsonb) from (
        select coalesce(device, 'other') as device, count(distinct visitor_id) as visitors from e group by 1) r),
    'by_os', (select coalesce(jsonb_agg(r order by r.visitors desc), '[]'::jsonb) from (
        select coalesce(os, 'other') as os, count(distinct visitor_id) as visitors from e group by 1 order by 2 desc limit 8) r),
    'by_page', (select coalesce(jsonb_agg(r order by r.views desc), '[]'::jsonb) from (
        select path, count(*) as views, count(distinct visitor_id) as visitors from e where name = 'page_view' group by path order by 2 desc limit 15) r),
    'by_mural', (select coalesce(jsonb_agg(r order by r.opened desc, r.pins desc), '[]'::jsonb) from (
        select path,
          count(*) filter (where name = 'page_view') as opened,
          count(distinct visitor_id) filter (where name = 'page_view') as visitors,
          count(*) filter (where name = 'map_pin_tapped') as pins,
          count(*) filter (where name = 'directions_tapped') as directions
        from e where path like '/gallery/%' group by path order by 2 desc, 4 desc limit 20) r),
    'actions', (select coalesce(jsonb_agg(r order by r.events desc), '[]'::jsonb) from (
        select name, count(*) as events, count(distinct visitor_id) as visitors from e where name <> 'page_view' group by name) r)
  ) into res;
  return res;
end $$;
revoke all on function public.stats_summary(int, boolean) from public, anon;
grant execute on function public.stats_summary(int, boolean) to authenticated;

drop function if exists public.stats_flow(int, text);
create or replace function public.stats_flow(p_days int default 7, p_source text default null, p_hide_bots boolean default true) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_days  int := greatest(1, least(p_days, 365));
  v_since timestamptz := now() - make_interval(days => greatest(1, least(p_days, 365)));
  res jsonb;
begin
  if not public.is_admin() then raise exception 'not allowed'; end if;

  with bots as (select visitor_id from public.likely_scanner_visitors() as visitor_id),
  clean as (
    select * from public.events where not p_hide_bots or visitor_id not in (select visitor_id from bots)
  ),
  first_touch as (
    select distinct on (visitor_id) visitor_id, source, created_at,
           (created_at at time zone 'America/Cancun')::date as first_day
    from clean order by visitor_id, created_at
  ),
  cohort as (
    select visitor_id, first_day from first_touch
    where created_at >= v_since and (p_source is null or source = p_source)
  ),
  ev as (
    select e.visitor_id, e.name, e.path, e.created_at,
           (e.created_at at time zone 'America/Cancun')::date as day, c.first_day
    from clean e join cohort c using (visitor_id)
  ),
  first_visit as (select * from ev where day = first_day and name = 'page_view'),
  nxt as (
    select distinct on (visitor_id) visitor_id,
           case when path like '/gallery/%' then '/gallery/*' else path end as p
    from first_visit where path <> '/' order by visitor_id, created_at
  ),
  last_pg as (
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
revoke all on function public.stats_flow(int, text, boolean) from public, anon;
grant execute on function public.stats_flow(int, text, boolean) to authenticated;
