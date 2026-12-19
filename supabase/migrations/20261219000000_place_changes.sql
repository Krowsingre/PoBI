-- Place changes (D23): players report that a place closed, or that it's now a different
-- place. A reviewer confirms, or a second player's matching report does. Then the old place
-- closes (it disappears from the map, its owner loses it, and it takes no new ratings or
-- check-ins) and a replacement becomes a new place at the same spot, starting unclaimed.
-- The app downloads only the changed places (see place_changes), not the whole catalogue.

alter table public.places
  add column name text,
  add column category text,
  -- 'overture' for the catalogue, 'player' for a place added through a report.
  add column source text not null default 'overture' check (source in ('overture', 'player')),
  add column closed_at timestamptz,
  add column replaced_by text references public.places (id),
  -- The catalogue load that last listed this place (see close_missing_places).
  add column catalogue_run text,
  add column changed_at timestamptz;

-- The app's change list: only closed or player-added places, which stays small.
create index places_changed on public.places (changed_at) where changed_at is not null;

create table public.place_reports (
  id uuid primary key,
  player_id uuid not null default auth.uid() references public.players (id) on delete cascade,
  place_id text not null references public.places (id),
  kind text not null check (kind in ('closed', 'replaced')),
  -- For 'replaced': the business that's there now.
  new_name text check (new_name is null or length(btrim(new_name)) between 2 and 80),
  new_category text check (new_category is null or length(btrim(new_category)) between 2 and 40),
  latitude double precision not null,
  longitude double precision not null,
  accuracy double precision not null check (accuracy >= 0),
  -- Set when the phone uploaded the storefront photo (private "place-photos" bucket).
  photo boolean not null default false,
  reported_at timestamptz not null default now(),
  status text not null default 'pending' check (status in ('pending', 'confirmed', 'rejected')),
  decided_at timestamptz,
  decided_by uuid,
  review_note text,
  photo_deleted_at timestamptz,
  check (kind = 'closed' or new_name is not null)
);

-- One open report per player per place.
create unique index place_reports_one_open on public.place_reports (player_id, place_id) where status = 'pending';
create index place_reports_place on public.place_reports (place_id) where status = 'pending';

-- The server decides the time, the status, and whether the reporter is at the place (D12 reach).
create function public.stamp_place_report() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  place record;
begin
  new.reported_at := now();
  new.status := 'pending';
  new.decided_at := null;
  new.decided_by := null;
  new.review_note := null;
  new.photo_deleted_at := null;
  new.new_name := nullif(btrim(new.new_name), '');
  new.new_category := nullif(btrim(new.new_category), '');
  if new.kind = 'closed' then
    new.new_name := null;
    new.new_category := null;
  end if;
  select p.latitude, p.longitude, p.closed_at into place from public.places p where p.id = new.place_id;
  if not found then
    raise exception 'Unknown place.' using errcode = 'P0001';
  end if;
  if place.closed_at is not null then
    raise exception 'This place is already marked closed.' using errcode = 'P0001';
  end if;
  if new.accuracy > 100 then
    raise exception 'Location is too rough to report a change.' using errcode = 'P0001';
  end if;
  if public.distance_m(new.latitude, new.longitude, place.latitude, place.longitude) > 80 then
    raise exception 'Report a change at the place, within 80 m.' using errcode = 'P0001';
  end if;
  return new;
end $$;

create trigger place_reports_stamp before insert on public.place_reports
  for each row execute function public.stamp_place_report();

-- Closes the place and, for a replacement, adds the new place at the same spot.
-- Every open report for the place is settled with it.
create function public.apply_place_report(report uuid, decider uuid, note text default null)
returns text
language plpgsql security definer set search_path = '' as $$
declare
  r public.place_reports;
  old public.places;
  new_id text;
begin
  select * into r from public.place_reports where id = report;
  select * into old from public.places where id = r.place_id for update;
  if old.closed_at is null then
    if r.kind = 'replaced' then
      new_id := 'pobi-' || r.id::text;
      insert into public.places (id, latitude, longitude, area, name, category, source, changed_at)
        values (new_id, old.latitude, old.longitude, old.area, r.new_name,
                coalesce(r.new_category, 'Restaurant'), 'player', now());
    end if;
    update public.places set closed_at = now(), replaced_by = new_id, changed_at = now() where id = old.id;
  end if;
  update public.place_reports
     set status = 'confirmed', decided_at = now(), decided_by = decider, review_note = note
   where place_id = r.place_id and status = 'pending';
  return new_id;
end $$;

-- A second player reporting the same kind of change confirms it without a reviewer.
create function public.confirm_matching_reports() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if exists (select 1 from public.place_reports o
              where o.place_id = new.place_id and o.kind = new.kind and o.status = 'pending'
                and o.player_id <> new.player_id and o.id <> new.id) then
    -- The earliest report names the replacement.
    perform public.apply_place_report(
      (select o.id from public.place_reports o
        where o.place_id = new.place_id and o.kind = new.kind and o.status = 'pending'
        order by o.reported_at limit 1),
      null, 'Two players reported it');
  end if;
  return new;
end $$;

create trigger place_reports_confirm after insert on public.place_reports
  for each row execute function public.confirm_matching_reports();

-- A closed place takes no new ratings or check-ins.
create function public.refuse_closed_place() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if exists (select 1 from public.places p where p.id = new.place_id and p.closed_at is not null) then
    raise exception 'This place has closed.' using errcode = 'P0001';
  end if;
  return new;
end $$;

create trigger ratings_refuse_closed before insert on public.ratings
  for each row execute function public.refuse_closed_place();
create trigger check_ins_refuse_closed before insert on public.check_ins
  for each row execute function public.refuse_closed_place();

alter table public.place_reports enable row level security;
create policy "read own place reports" on public.place_reports
  for select to authenticated using (player_id = auth.uid());
create policy "add own place reports" on public.place_reports
  for insert to authenticated with check (player_id = auth.uid());
-- The phone marks its storefront photo as uploaded (the only column it may change).
create policy "mark own report photo uploaded" on public.place_reports
  for update to authenticated using (player_id = auth.uid()) with check (player_id = auth.uid());
revoke update, delete on public.place_reports from authenticated, anon;
grant update (photo) on public.place_reports to authenticated;
revoke all on public.place_reports from anon;

-- The app's change list: closed and player-added places changed since `since`.
create function public.place_changes(since timestamptz default '-infinity')
returns table (id text, latitude double precision, longitude double precision, name text,
               category text, closed boolean, replaced_by text, changed_at timestamptz)
language sql stable security definer set search_path = '' as $$
  select p.id, p.latitude, p.longitude, p.name, p.category,
         p.closed_at is not null, p.replaced_by, p.changed_at
    from public.places p
   where p.changed_at is not null and p.changed_at > since
   order by p.changed_at
$$;

-- Reviewers: open reports, oldest first.
create function public.place_report_queue()
returns table (id uuid, place_id text, kind text, new_name text, new_category text,
               reported_at timestamptz, photo_path text, reports bigint)
language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.is_reviewer() then
    raise exception 'Only reviewers can see place reports.' using errcode = '42501';
  end if;
  return query
    select r.id, r.place_id, r.kind, r.new_name, r.new_category, r.reported_at,
           case when r.photo and r.photo_deleted_at is null
                then r.player_id::text || '/' || r.id::text || '.jpg' end,
           (select count(*) from public.place_reports o where o.place_id = r.place_id and o.status = 'pending')
      from public.place_reports r
     where r.status = 'pending'
     order by r.reported_at;
end $$;

-- Confirm: the change happens now. Reject: only this report is turned down.
create function public.review_place_report(report uuid, approve boolean, note text default null)
returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not public.is_reviewer() then
    raise exception 'Only reviewers can review place reports.' using errcode = '42501';
  end if;
  if not exists (select 1 from public.place_reports where id = report and status = 'pending') then
    raise exception 'No such open report.' using errcode = 'P0002';
  end if;
  if approve then
    perform public.apply_place_report(report, auth.uid(), note);
  else
    update public.place_reports
       set status = 'rejected', decided_at = now(), decided_by = auth.uid(), review_note = note
     where id = report;
  end if;
end $$;

revoke execute on function public.apply_place_report(uuid, uuid, text) from public, anon, authenticated;
revoke execute on function public.place_changes(timestamptz), public.place_report_queue(),
  public.review_place_report(uuid, boolean, text) from public, anon;
grant execute on function public.place_changes(timestamptz), public.place_report_queue(),
  public.review_place_report(uuid, boolean, text) to authenticated;

-- Monthly catalogue refresh: an Overture place the new catalogue no longer lists has
-- closed. Refuses to act on a load that looks partial (fewer than 30,000 places listed).
create function public.close_missing_places(run text) returns integer
language plpgsql security definer set search_path = '' as $$
declare
  closed integer;
begin
  if (select count(*) from public.places where catalogue_run = run) < 30000 then
    raise exception 'Catalogue load % looks partial; not closing anything.', run;
  end if;
  update public.places
     set closed_at = now(), changed_at = now()
   where source = 'overture' and closed_at is null and catalogue_run is distinct from run;
  get diagnostics closed = row_count;
  -- Back in the catalogue after being dropped: open again, unless players reported it closed.
  update public.places p
     set closed_at = null, changed_at = now()
   where p.source = 'overture' and p.closed_at is not null and p.catalogue_run = run
     and not exists (select 1 from public.place_reports r where r.place_id = p.id and r.status = 'confirmed');
  return closed;
end $$;
revoke execute on function public.close_missing_places(text) from public, anon, authenticated;

-- Storefront photos for reports: a player uploads into their own folder; reviewers can read.
-- Deleted by the runner 30 days after the report is decided.
do $$
begin
  if exists (select 1 from pg_namespace where nspname = 'storage') then
    insert into storage.buckets (id, name, public) values ('place-photos', 'place-photos', false)
      on conflict (id) do nothing;
    execute $p$create policy "upload own place photos" on storage.objects for insert to authenticated
      with check (bucket_id = 'place-photos' and (storage.foldername(name))[1] = auth.uid()::text)$p$;
    execute $p$create policy "reviewers read place photos" on storage.objects for select to authenticated
      using (bucket_id = 'place-photos' and public.is_reviewer())$p$;
  end if;
end $$;
