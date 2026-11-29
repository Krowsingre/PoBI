-- Home tab: this month's team standings, where each nearby area stands, what it takes
-- to steal a place, weekly check-ins at unrated places, Most Plated and friends' picks.
-- The runner (server/runner) writes the standings with the owners, in one swap.

-- One row per team: this month's counted ratings and the areas it owns.
create table public.team_standings (
  team text primary key check (team in ('team1', 'team2', 'team3')),
  month text not null,
  ratings integer not null,
  areas integer not null,
  updated_at timestamptz not null default now()
);

-- Only areas that are owned, have new ratings this month, or have an open Counterplate.
-- ratings: this month's new ratings by team, {"team1": 3, ...}.
-- previous_owner: set while an early turnover holds the area (the team it was taken from).
-- counterplate: open Counterplates by team, {"team2": {"status": "won", "multiplier": 1.5, "battle_ends_at": ...}}.
create table public.area_standings (
  area text primary key,
  owner text check (owner in ('team1', 'team2', 'team3')),
  latitude double precision not null,
  longitude double precision not null,
  ratings jsonb not null default '{}',
  previous_owner text,
  counterplate jsonb
);

-- Stealing a place: the owner's check-ins over 30 days, and each other team's this month.
alter table public.place_owners add column defense integer not null default 0;
alter table public.place_owners add column challengers jsonb not null default '{}';

alter table public.team_standings enable row level security;
alter table public.area_standings enable row level security;
create policy "read team standings" on public.team_standings for select to authenticated using (true);
create policy "read area standings" on public.area_standings for select to authenticated using (true);
revoke insert, update, delete on public.team_standings, public.area_standings from authenticated, anon;
revoke all on public.team_standings, public.area_standings from anon;

drop function public.replace_owners(jsonb, jsonb, jsonb);
create function public.replace_owners(areas jsonb, places jsonb, run jsonb,
                                      teams jsonb default '[]', standings jsonb default '[]')
returns void
language plpgsql security definer set search_path = '' as $$
begin
  delete from public.area_owners where true;
  insert into public.area_owners (area, team, boundary)
    select a->>'area', a->>'team', a->'boundary' from jsonb_array_elements(areas) a;
  delete from public.place_owners where true;
  insert into public.place_owners (place_id, team, area, defense, challengers)
    select p->>'place_id', p->>'team', p->>'area',
           coalesce((p->>'defense')::int, 0), coalesce(p->'challengers', '{}')
    from jsonb_array_elements(places) p;
  delete from public.team_standings where true;
  insert into public.team_standings (team, month, ratings, areas)
    select t->>'team', t->>'month', (t->>'ratings')::int, (t->>'areas')::int from jsonb_array_elements(teams) t;
  delete from public.area_standings where true;
  insert into public.area_standings (area, owner, latitude, longitude, ratings, previous_owner, counterplate)
    select s->>'area', s->>'owner', (s->>'latitude')::double precision, (s->>'longitude')::double precision,
           coalesce(s->'ratings', '{}'), s->>'previous_owner', s->'counterplate'
    from jsonb_array_elements(standings) s;
  insert into public.game_runs (ratings, check_ins, skipped)
    values ((run->>'ratings')::int, (run->>'check_ins')::int, coalesce(run->'skipped', '{}'));
end $$;

revoke execute on function public.replace_owners(jsonb, jsonb, jsonb, jsonb, jsonb) from public, anon, authenticated;

-- Check-ins (D10, D12): daily at places you've rated, and once a week (Sunday to Saturday,
-- New Jersey time) at a place you haven't rated, if your team owns its area.
create or replace function public.stamp_check_in() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  place record;
  week_start date;
begin
  new.checked_at := now();
  new.game_day := (now() at time zone 'America/New_York')::date;
  select r.latitude, r.longitude into place from public.ratings r
   where r.player_id = new.player_id and r.place_id = new.place_id and not r.rejected;
  if not found then
    select p.latitude, p.longitude into place
      from public.places p
      join public.area_owners a on a.area = p.area
      join public.players me on me.id = new.player_id and me.team = a.team
     where p.id = new.place_id;
    if not found then
      raise exception 'Rate this place before checking in. Places you haven''t rated take a weekly check-in only in areas your team owns.'
        using errcode = 'P0001';
    end if;
    week_start := new.game_day - extract(dow from new.game_day)::int;
    if exists (select 1 from public.check_ins c
                where c.player_id = new.player_id and c.place_id = new.place_id and c.game_day >= week_start) then
      raise exception 'You''ve used this week''s check-in here. Rate it to check in every day.' using errcode = 'P0001';
    end if;
  end if;
  -- Same reach as the app (D12): a usable fix within 80 m of the place.
  if new.accuracy > 100 then
    raise exception 'Location is too rough to check in.' using errcode = 'P0001';
  end if;
  if public.distance_m(new.latitude, new.longitude, place.latitude, place.longitude) > 80 then
    raise exception 'Check in at the place, within 80 m.' using errcode = 'P0001';
  end if;
  return new;
end $$;

-- Most Plated near a point: places by share of Plate It ratings, then by how many.
create function public.most_plated(lat double precision, lon double precision, radius_m double precision default 8000)
returns table (place_id text, plate bigint, total bigint)
language sql stable security definer set search_path = '' as $$
  select r.place_id, count(*) filter (where r.verdict = 'plateIt'), count(*)
  from public.counted_ratings() r
  join public.places p on p.id = r.place_id
  where p.latitude between lat - radius_m / 111000.0 and lat + radius_m / 111000.0
    and p.longitude between lon - radius_m / (111000.0 * cos(radians(lat))) and lon + radius_m / (111000.0 * cos(radians(lat)))
  group by r.place_id
  having count(*) filter (where r.verdict = 'plateIt') > 0
  order by count(*) filter (where r.verdict = 'plateIt')::float / count(*) desc, count(*) desc
  limit 50
$$;

-- Places your friends Plated, with how many of them did.
create function public.friends_plated() returns table (place_id text, friends bigint, stars numeric)
language sql stable security definer set search_path = '' as $$
  select r.place_id, count(*), round(avg(r.stars), 1)
  from public.counted_ratings() r
  where r.verdict = 'plateIt' and r.player_id <> auth.uid() and public.are_friends(auth.uid(), r.player_id)
  group by r.place_id
  order by count(*) desc
  limit 200
$$;

revoke execute on function public.most_plated(double precision, double precision, double precision), public.friends_plated()
  from public, anon;
grant execute on function public.most_plated(double precision, double precision, double precision), public.friends_plated()
  to authenticated;
