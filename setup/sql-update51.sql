-- =====================================================================
--  SHIFTORA — DATABASE STEP AY: merges that catch new clock-ins, Completed only when the crew moves on, "Fixed"
--  Run AFTER step AX. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  1. Merged job sites (Job sites → Merge): new clock-ins at the merged site's address go to the site you kept.
--     Before, only a clock-in with exactly the same street text was caught, and a job site from IncAtor could come
--     back the next day. Now the merged address is remembered: the same street however the phone writes it
--     (Dr / Drive), the same town, and the same house number, or one within 20 in the year after the merge (GPS can land a few houses away).
--     Merges you made before this step are remembered too. IncAtor's daily look sends that job to the site you kept.
--  2. A job site is marked Completed automatically only when its whole crew has moved on: everyone from its last
--     work day who has worked since has clocked in at other sites (for the work days set in Admin settings), and
--     nobody is clocked in there. One person moving to another job no longer completes it. Otherwise only you
--     mark a site Completed.
--  3. Shifts to check: "Fixed" marks a shift as checked without changing anything (who and when is kept).
--  4. Stat holiday pay goes into the job site the employee works at (the Active site they last worked at), not a
--     separate "Stat holiday pay" job site. Stat pay already added there is moved into each employee's job site
--     (paid and submitted status stay the same), and the "Stat holiday pay" job site goes away.
--  Nothing else changes: IncAtor instant (incator_push, incator_check), incator_worksites, the IncAtor photos
--  (step AX) and everything from earlier steps stay as they are.
--  Safe to run again. The whole script runs as one transaction. Supabase shows "Success. No rows returned".
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. Merged job sites remember their address
-- ---------------------------------------------------------------------
alter table public.worksite_aliases add column if not exists street_norm text;
alter table public.worksite_aliases add column if not exists locality_norm text;
alter table public.worksite_aliases add column if not exists house_num text;
alter table public.worksite_aliases add column if not exists incator_key text;
alter table public.worksite_aliases add column if not exists from_label text;
create index if not exists worksite_aliases_street_idx on public.worksite_aliases (street_norm);
create index if not exists worksite_aliases_incator_idx on public.worksite_aliases (incator_key);

-- merges made before this step: the address comes from the merged site's key
update public.worksite_aliases a
   set street_norm = private.street_norm(x.st), locality_norm = x.loc, house_num = private.house_num(x.st)
  from (select site_key, split_part(substr(site_key, 8), '|', 1) as st, nullif(btrim(split_part(substr(site_key, 8), '|', 2)), '') as loc
          from public.worksite_aliases where site_key like 'street:%') x
 where a.site_key = x.site_key and a.street_norm is null;
update public.worksite_aliases a
   set incator_key = substr(a.site_key, 9), street_norm = nullif(split_part(substr(a.site_key, 9), '|', 2), ''),
       locality_norm = nullif(split_part(substr(a.site_key, 9), '|', 3), ''), house_num = nullif(split_part(substr(a.site_key, 9), '|', 1), '')
 where a.site_key like 'incator:%' and a.street_norm is null;

-- the site a merged address now belongs to (or null): its IncAtor job, or the same street (however written), the same
-- town (when both are known), and the same house number (or either has none), or one within 20 for a year after the merge
create or replace function private.merged_site_for(p_street text, p_locality text, p_incator_key text default null)
returns uuid
language sql stable set search_path = ''
as $$
  with q as (select private.street_norm(p_street) as st, nullif(lower(btrim(coalesce(p_locality, ''))), '') as loc, private.house_num(p_street) as num)
  select a.worksite_id
    from public.worksite_aliases a, q
   where (p_incator_key is not null and a.incator_key = p_incator_key)
      or (q.st is not null and a.street_norm = q.st
          and (a.locality_norm is null or q.loc is null or a.locality_norm = q.loc)
          and (a.house_num is null or q.num is null or a.house_num = q.num
               or (a.house_num ~ '^[0-9]{1,9}$' and q.num ~ '^[0-9]{1,9}$' and abs(a.house_num::bigint - q.num::bigint) <= 20
                   and a.merged_at > now() - interval '365 days')))
   order by (p_incator_key is not null and a.incator_key is not distinct from p_incator_key) desc,
            (a.house_num is not distinct from q.num) desc, a.merged_at desc
   limit 1;
$$;
revoke all on function private.merged_site_for(text, text, text) from public, anon, authenticated;

-- stat holiday pay is marked on the shift itself (it no longer needs a job site of its own; see part 4)
alter table public.shifts add column if not exists is_stat boolean not null default false;

-- clock-in by location (the same as before, plus the merged-address check)
CREATE OR REPLACE FUNCTION public.clock_in(p_request_id uuid, p_method text, p_worksite_id uuid DEFAULT NULL::uuid, p_location jsonb DEFAULT NULL::jsonb, p_custom_label text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_me    uuid := private.current_employee_id();
  v_cs    public.company_settings := private.settings();
  v_shift public.shifts;
  v_site  uuid;
  v_group uuid;
  v_street text; v_loc text; v_key text; v_label text;
  v_lat numeric; v_lon numeric; v_acc numeric;
  v_waived boolean := false;
begin
  if v_me is null then raise exception 'Access denied' using errcode = '42501'; end if;
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;

  -- One clock action at a time per employee (double taps, two devices).
  perform pg_advisory_xact_lock(hashtextextended('timeclock:' || v_me::text, 0));

  -- Same request repeated (e.g. network dropped after saving): return the saved shift.
  select * into v_shift from public.shifts where clock_in_request_id = p_request_id;
  if found then
    if v_shift.employee_id <> v_me then raise exception 'Access denied' using errcode = '42501'; end if;
    return private.shift_json(v_shift.id) || jsonb_build_object('repeated_request', true);
  end if;

  if exists (select 1 from public.shifts where employee_id = v_me and clock_out_at is null) then
    raise exception 'You are already clocked in. Clock out first.' using errcode = 'P0001', hint = 'ALREADY_CLOCKED_IN';
  end if;

  if p_method = 'device' then
    if v_cs.location_mode = 'manual_only' then
      raise exception 'Location clock-in is turned off. Please choose a worksite.' using errcode = '22023';
    end if;
    begin
      v_lat := (p_location ->> 'latitude')::numeric;
      v_lon := (p_location ->> 'longitude')::numeric;
      v_acc := nullif(p_location ->> 'accuracy', '')::numeric;
    exception when others then
      raise exception 'Invalid location data' using errcode = '22023';
    end;
    if v_lat is null or v_lon is null or v_lat not between -90 and 90 or v_lon not between -180 and 180 then
      raise exception 'Invalid location data' using errcode = '22023';
    end if;
    v_street := nullif(btrim(regexp_replace(coalesce(p_location ->> 'street', ''), '\s+', ' ', 'g')), '');
    v_loc    := nullif(btrim(regexp_replace(coalesce(p_location ->> 'locality', ''), '\s+', ' ', 'g')), '');
    if v_street is null then
      raise exception 'The street could not be determined from your location.' using errcode = '22023', hint = 'NO_STREET';
    end if;
    if length(v_street) > 120 or length(coalesce(v_loc, '')) > 120 then
      raise exception 'Location text is too long' using errcode = '22023';
    end if;
    v_key := 'street:' || lower(v_street)
             || case when v_cs.grouping_mode = 'street_locality' then '|' || lower(coalesce(v_loc, '')) else '' end;
    v_label := v_street || coalesce(', ' || v_loc, '');
    -- a job address from IncAtor on this street (Admin settings → Location and worksites): the hours go there
    -- a street whose job site you merged into another one (Job sites → Merge): the hours go to the site you kept,
    -- however the phone writes the street (Dr / Drive) and even if GPS lands a few house numbers away
    v_site := private.merged_site_for(v_street, v_loc);
    if v_site is null and v_cs.incator_sites then
      select w.id into v_site from public.worksites w
       where w.incator_key is not null and w.is_active and w.street_norm = private.street_norm(v_street)
         and (w.locality_norm is null or w.locality_norm = lower(coalesce(v_loc, '')))
         and (coalesce(w.incator_linked_at, w.created_at) > now() - interval '60 days'
              or exists (select 1 from public.shifts s where s.worksite_id = w.id and s.clock_in_at > now() - interval '30 days'))
       order by coalesce(w.incator_linked_at, w.created_at) desc limit 1;
    end if;
    if v_site is null then
    -- a street whose site was merged into another one by the administrator goes to that site
    select w.id into v_site from public.worksite_aliases al join public.worksites w on w.id = al.worksite_id
     where al.site_key = v_key;
    if v_site is null and not exists (select 1 from public.worksite_aliases where site_key = v_key) then
      insert into public.worksites (site_key, label, street, locality, region, postal_code, country, latitude, longitude, source, created_by)
      values (v_key, v_label, v_street, v_loc, left(p_location ->> 'region', 80), left(p_location ->> 'postal_code', 20),
              left(p_location ->> 'country', 80), round(v_lat, 6), round(v_lon, 6), 'device', v_me)
      on conflict (site_key) do nothing;
      select id into v_site from public.worksites where site_key = v_key;
    end if;
    end if;
    if v_site is null then
      raise exception 'This worksite has been deactivated by your administrator.' using errcode = '22023';
    end if;
    -- working at a Completed site again makes it Active
    update public.worksites set is_active = true where id = v_site and not is_active;

  elsif p_method = 'manual' then
    if v_cs.location_mode = 'device_only' then
      v_waived := private.take_location_waiver(v_me, 'clock_in');
      if not v_waived then
        raise exception 'Manual worksite selection is turned off. Please allow location access.' using errcode = '22023';
      end if;
    end if;
    if p_worksite_id is not null then
      select id into v_site from public.worksites where id = p_worksite_id and is_active and available_for_manual;
      if v_site is null then
        raise exception 'That worksite is not available for manual selection.' using errcode = '22023';
      end if;
    elsif (v_cs.allow_custom_manual_sites or v_waived) and length(btrim(coalesce(p_custom_label, ''))) between 2 and 120 then
      v_label := btrim(regexp_replace(p_custom_label, '\s+', ' ', 'g'));
      v_key := 'manual:' || lower(v_label);
      insert into public.worksites (site_key, label, source, created_by)
      values (v_key, v_label, 'employee_manual', v_me)
      on conflict (site_key) do nothing;
      select id into v_site from public.worksites where site_key = v_key and is_active;
      if v_site is null then
        raise exception 'This worksite has been deactivated by your administrator.' using errcode = '22023';
      end if;
    else
      raise exception 'Please choose a worksite.' using errcode = '22023';
    end if;
  else
    raise exception 'Unknown clock-in method' using errcode = '22023';
  end if;

  perform set_config('app.audit_action', 'clock_in', true);
  v_group := private.open_group_for(v_me, v_site);
  insert into public.shifts (employee_id, work_group_id, worksite_id, clock_in_method,
                             clock_in_latitude, clock_in_longitude, clock_in_accuracy_m, clock_in_request_id, source)
  values (v_me, v_group, v_site, case when p_method = 'device' then 'device' else 'manual' end,
          round(v_lat, 6), round(v_lon, 6), v_acc, p_request_id, 'employee')
  returning * into v_shift;
  if v_waived then perform private.note_location_waiver(v_me, 'clock_in', v_shift.id); end if;
  return private.shift_json(v_shift.id);
exception
  when exclusion_violation then
    raise exception 'This would overlap another recorded shift. Contact your administrator.' using errcode = '23P01';
end;
$function$;

-- IncAtor's daily look (the same as before, plus: a merged job site isn't made again)
CREATE OR REPLACE FUNCTION private.incator_check(p_manual boolean, p_new text[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_cs      public.company_settings;
  v_at      timestamptz := (select incator_shared_at from private.smart_state where id);
  j         private.incator_jobs;
  v_key     text;
  v_site    uuid;
  v_label   text;
  v_now     text;
  v_created jsonb := '[]'::jsonb;
  v_linked  jsonb := '[]'::jsonb;
  v_n       int := 0;
  v_streetn text;
  v_num     text;
  v_loc     text;
begin
  select * into v_cs from public.company_settings where id;
  update private.smart_state set incator_last_check = now() where id;
  if v_at is null then return jsonb_build_object('looked', 0, 'created', v_created, 'linked', v_linked, 'shared', false); end if;
  perform set_config('app.audit_action', 'incator_check', true);
  -- the latest jobs (how many you chose), and any job IncAtor just added (sent straight away by IncAtor's server)
  for j in select * from private.incator_jobs
            where shared_at = v_at and (rank <= least(v_cs.incator_jobs, 10) or job_key = any (coalesce(p_new[1:10], '{}')))
            order by rank loop
    v_n := v_n + 1;
    v_streetn := private.street_norm(j.street);
    if v_streetn is null then
      update private.incator_jobs set checked_at = now(), note = 'no street in the address' where job_key = j.job_key; continue;
    end if;
    v_num := nullif(lower(regexp_replace(coalesce(j.num, ''), '\s', '', 'g')), '');
    v_loc := nullif(lower(btrim(coalesce(j.locality, ''))), '');
    v_key := coalesce(v_num, '') || '|' || v_streetn || '|' || coalesce(v_loc, '');
    v_label := left(concat_ws(' ', j.num, j.street) || coalesce(', ' || j.locality, ''), 160);
    -- this job's site was merged into another one (Job sites → Merge): the site you kept (it isn't made again)
    select a.worksite_id into v_site from public.worksite_aliases a where a.incator_key = v_key order by a.merged_at desc limit 1;
    if v_site is null then
      select id into v_site from public.worksites where incator_key = v_key;
    end if;
    if v_site is null then
      -- an address whose job site you merged into another one: the site you kept
      v_site := private.merged_site_for(concat_ws(' ', j.num, j.street), j.locality);
    end if;
    if v_site is null then
      -- a job site you already have at this address: use it (no new one)
      v_site := private.incator_match(v_num, v_streetn, v_loc);
      if v_site is not null then
        v_now := private.incator_attach(v_site, v_key, j.address, v_label, v_num, j.street, j.locality, j.region, j.postal, now());
        if v_now is not null then
          v_linked := v_linked || jsonb_build_array(jsonb_build_object('worksite_id', v_site, 'label', v_now, 'address', j.address, 'kind', j.kind));
          perform private.add_notification('incator', null, 'IncAtor job at a job site you already have: ' || v_now,
            format('The %s for %s goes to your job site %s (no new job site was made). Anyone who clocks in on %s%s goes there and sees the full address.',
                   case when j.kind = 'work order' then 'work order' else 'job' end, j.address, v_now, j.street, coalesce(', ' || j.locality, '')),
            'admin/groups', jsonb_build_object('worksite_id', v_site, 'address', j.address));
        end if;
      end if;
    end if;
    if v_site is null then
      insert into public.worksites (site_key, label, street, locality, region, postal_code, source, available_for_manual, is_active,
                                    incator_key, incator_address, incator_linked_at)
      values ('incator:' || v_key, v_label, left(j.street, 120), left(j.locality, 120), left(j.region, 80), left(j.postal, 20), 'incator', true, true,
              v_key, left(j.address, 200), now())
      on conflict (site_key) do nothing
      returning id into v_site;
      if v_site is not null then
        v_created := v_created || jsonb_build_array(jsonb_build_object('worksite_id', v_site, 'label', v_label, 'address', j.address, 'kind', j.kind));
        perform private.add_notification('incator', null, 'New job site from IncAtor: ' || v_label,
          format('From the %s for %s. Anyone who clocks in on %s%s goes to this job site and sees the full address.',
                 case when j.kind = 'work order' then 'work order' else 'job' end, j.address, j.street, coalesce(', ' || j.locality, '')),
          'admin/groups', jsonb_build_object('worksite_id', v_site, 'address', j.address));
      else
        select id into v_site from public.worksites where site_key = 'incator:' || v_key;
      end if;
    end if;
    update private.incator_jobs set worksite_id = v_site, checked_at = now(), note = null where job_key = j.job_key;
  end loop;
  return jsonb_build_object('looked', v_n, 'created', v_created, 'linked', v_linked, 'shared', true, 'shared_at', v_at);
end;
$function$;

-- Merge (the same as before, plus: the merged site's address is remembered)
CREATE OR REPLACE FUNCTION public.admin_merge_worksites(p_from uuid, p_into uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_admin  uuid := private.require_admin();
  v_from   public.worksites;
  v_into   public.worksites;
  g        public.work_groups;
  v_target uuid;
  v_cycle  integer;
  v_groups integer := 0;
  v_shifts integer := 0;
  v_n      integer;
begin
  if p_from is null or p_into is null or p_from = p_into then raise exception 'Choose two different job sites' using errcode = '22023'; end if;
  select * into v_from from public.worksites where id = p_from for update;
  select * into v_into from public.worksites where id = p_into for update;
  if v_from.id is null or v_into.id is null then raise exception 'Job site not found' using errcode = 'P0002'; end if;
  if exists (select 1 from public.shifts where worksite_id = p_from and clock_out_at is null) then
    raise exception 'Someone is clocked in at % right now. Merge after they clock out.', v_from.label using errcode = 'P0001', hint = 'ACTIVE_SHIFT';
  end if;
  perform set_config('app.audit_action', 'admin_merge_worksites', true);
  for g in select * from public.work_groups where worksite_id = p_from order by employee_id, cycle_number loop
    perform pg_advisory_xact_lock(hashtextextended('timeclock:' || g.employee_id::text, 0));
    v_target := null;
    if g.status = 'open' then
      select id into v_target from public.work_groups where employee_id = g.employee_id and worksite_id = p_into and status = 'open';
    end if;
    if v_target is null then
      select coalesce(max(cycle_number), 0) + 1 into v_cycle from public.work_groups where employee_id = g.employee_id and worksite_id = p_into;
      insert into public.work_groups (employee_id, worksite_id, cycle_number, status, opened_at, closed_at)
      values (g.employee_id, p_into, v_cycle, g.status, g.opened_at, g.closed_at)
      returning id into v_target;
    end if;
    update public.shifts set work_group_id = v_target, worksite_id = p_into where work_group_id = g.id;
    get diagnostics v_n = row_count; v_shifts := v_shifts + v_n;
    update public.reports set work_group_id = v_target where work_group_id = g.id;
    update public.notes set work_group_id = v_target where work_group_id = g.id;
    update public.correction_requests set work_group_id = v_target where work_group_id = g.id;
    perform set_config('timeclock.admin_delete', 'on', true);
    delete from public.work_groups where id = g.id;
    perform set_config('timeclock.admin_delete', 'off', true);
    v_groups := v_groups + 1;
  end loop;
  -- shifts without a group at that site (should not exist) follow too
  update public.shifts set worksite_id = p_into where worksite_id = p_from;
  update public.worksite_aliases set worksite_id = p_into where worksite_id = p_from;
  -- remember the merged site's address too (street however written, town, house number, IncAtor job), so later
  -- clock-ins there and IncAtor's daily look go to the site you kept
  insert into public.worksite_aliases (site_key, worksite_id, merged_by, street_norm, locality_norm, house_num, incator_key, from_label)
  select v_from.site_key, p_into, v_admin, private.street_norm(a.st), a.loc,
         coalesce(private.house_num(v_from.street), private.house_num(v_from.label), nullif(split_part(coalesce(v_from.incator_key, ''), '|', 1), '')),
         v_from.incator_key, v_from.label
    from (select coalesce(nullif(btrim(v_from.street), ''), split_part(v_from.label, ',', 1)) as st,
                 lower(nullif(btrim(coalesce(nullif(btrim(v_from.locality), ''),
                       case when nullif(btrim(v_from.street), '') is null then nullif(btrim(split_part(v_from.label, ',', 2)), '') end)), '')) as loc) a
  on conflict (site_key) do update set worksite_id = excluded.worksite_id, merged_at = now(), merged_by = excluded.merged_by,
     street_norm = excluded.street_norm, locality_norm = excluded.locality_norm, house_num = excluded.house_num,
     incator_key = excluded.incator_key, from_label = excluded.from_label;
  update public.worksites set available_for_manual = available_for_manual or v_from.available_for_manual where id = p_into;
  delete from public.worksites where id = p_from;
  return jsonb_build_object('into', p_into, 'label', v_into.label, 'groups', v_groups, 'shifts', v_shifts);
end;
$function$;

-- ---------------------------------------------------------------------
-- 2. Completed automatically only when the whole crew has moved on
-- ---------------------------------------------------------------------
-- The crew = everyone who worked the site's last work day (stat holiday pay isn't work, so it doesn't count). The site is Completed when nobody is clocked in there,
-- at least one of the crew has clocked in elsewhere on N work days (Admin settings), and everyone in the crew who has
-- worked since has done so too (someone off sick doesn't hold it open; one person moving on doesn't close it).
-- p_employee: only the sites whose crew that person was in (checked when they clock in somewhere).
create or replace function private.auto_complete_sites(p_employee uuid default null)
returns integer
language plpgsql volatile security definer set search_path = ''
as $$
declare v_cs public.company_settings := private.settings(); v_n integer;
begin
  if not v_cs.site_auto_complete then return 0; end if;
  perform set_config('timeclock.site_auto', 'on', true);
  with last_day as (
    select s.worksite_id, max(private.local_date(s.clock_in_at)) as d
      from public.shifts s join public.worksites w on w.id = s.worksite_id and w.is_active
     where not s.is_stat
     group by s.worksite_id),
  crew as (
    select l.worksite_id, c.employee_id,
           (select count(distinct private.local_date(x.clock_in_at)) from public.shifts x
             where x.employee_id = c.employee_id and x.worksite_id <> l.worksite_id and not x.is_stat
               and private.local_date(x.clock_in_at) > greatest(l.d, coalesce(private.local_date(w.activated_at), l.d))) as away_days,
           exists (select 1 from public.shifts y
                    where y.employee_id = c.employee_id and not y.is_stat
                      and private.local_date(y.clock_in_at) > greatest(l.d, coalesce(private.local_date(w.activated_at), l.d))) as worked_since
      from last_day l
      join public.worksites w on w.id = l.worksite_id
      join (select distinct s.worksite_id, s.employee_id, private.local_date(s.clock_in_at) as d from public.shifts s where not s.is_stat) c
        on c.worksite_id = l.worksite_id and c.d = l.d)
  update public.worksites w
     set is_active = false
   where w.is_active
     and not exists (select 1 from public.shifts o where o.worksite_id = w.id and o.clock_out_at is null)
     and (p_employee is null or exists (select 1 from crew k where k.worksite_id = w.id and k.employee_id = p_employee))
     and exists (select 1 from crew k where k.worksite_id = w.id and k.away_days >= v_cs.site_complete_days)
     and not exists (select 1 from crew k where k.worksite_id = w.id and k.worked_since and k.away_days < v_cs.site_complete_days);
  get diagnostics v_n = row_count;
  perform set_config('timeclock.site_auto', 'off', true);
  return v_n;
end;
$$;
revoke all on function private.auto_complete_sites(uuid) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 3. Shifts to check: "Fixed"
-- ---------------------------------------------------------------------
alter table public.shifts add column if not exists review_cleared_at timestamptz;
alter table public.shifts add column if not exists review_cleared_by uuid references public.employees(id) on delete set null;

-- marks shifts as checked without changing them; returns how many were still waiting
create or replace function public.admin_mark_shifts_fixed(p_shift_ids uuid[])
returns integer
language plpgsql volatile security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin(); v_n integer;
begin
  if coalesce(array_length(p_shift_ids, 1), 0) = 0 then return 0; end if;
  if array_length(p_shift_ids, 1) > 500 then raise exception 'At most 500 shifts at a time' using errcode = '22023'; end if;
  perform set_config('app.audit_action', 'admin_mark_shifts_fixed', true);
  update public.shifts set needs_review = false, review_cleared_at = now(), review_cleared_by = v_admin
   where id = any (p_shift_ids) and needs_review;
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;
revoke all on function public.admin_mark_shifts_fixed(uuid[]) from public, anon;
grant execute on function public.admin_mark_shifts_fixed(uuid[]) to authenticated;

-- the merges before this step: job sites from IncAtor that came back after being merged are put right
-- (an empty copy — no hours, messages, safety checks, receipts or auto clock-ins — goes away; any other stays for you to merge)
do $$
declare d record; v_n int := 0;
begin
  for d in select w.id, w.label from public.worksites w
            where w.incator_key is not null
              and exists (select 1 from public.worksite_aliases a where a.incator_key = w.incator_key and a.worksite_id <> w.id)
              and not exists (select 1 from public.shifts s where s.worksite_id = w.id)
              and not exists (select 1 from public.work_groups g where g.worksite_id = w.id)
              and not exists (select 1 from public.worksite_aliases a where a.worksite_id = w.id)
              and not exists (select 1 from public.crew_messages m where m.worksite_id = w.id)
              and not exists (select 1 from public.safety_checks k where k.worksite_id = w.id)
              and not exists (select 1 from public.expenses e where e.worksite_id = w.id)
              and not exists (select 1 from public.auto_clock c where c.schedule_worksite_id = w.id) loop
    begin
      update private.incator_jobs j set worksite_id = (select a.worksite_id from public.worksite_aliases a join public.worksites x on x.id = a.worksite_id
                                                         where a.incator_key = (select incator_key from public.worksites where id = d.id) limit 1)
       where j.worksite_id = d.id;
      delete from public.worksites where id = d.id;
      v_n := v_n + 1;
    exception when others then null;   -- something else uses it: left as it is
    end;
  end loop;
  if v_n > 0 then raise notice '% job site(s) from IncAtor that came back after a merge were removed', v_n; end if;
end $$;

-- ---------------------------------------------------------------------
-- 4. Stat holiday pay goes into the job site the employee works at (no "Stat holiday pay" job site)
-- ---------------------------------------------------------------------
-- The job site for an employee's stat pay: the Active job site they last worked at (on or before the holiday, else
-- after it); if none is Active, the job site they last worked at; only someone who has never worked anywhere uses
-- the old "Stat holiday pay" site.
create or replace function private.stat_site_for(p_emp uuid, p_day date)
returns uuid
language plpgsql volatile security definer set search_path = ''
as $$
declare v_site uuid;
begin
  select s.worksite_id into v_site from public.shifts s join public.worksites w on w.id = s.worksite_id
   where s.employee_id = p_emp and not s.is_stat and w.source <> 'stat'
   order by w.is_active desc, (private.local_date(s.clock_in_at) <= p_day) desc,
            case when private.local_date(s.clock_in_at) <= p_day then s.clock_in_at end desc nulls last, s.clock_in_at
   limit 1;
  return coalesce(v_site, private.stat_site());
end;
$$;
revoke all on function private.stat_site_for(uuid, date) from public, anon, authenticated;

-- the employees' hours list shows which shifts are stat holiday pay (is_stat, at the end)
create or replace view public.shift_details with (security_invoker = true) as
 SELECT s.id AS shift_id,
    s.employee_id,
    e.employee_number,
    e.full_name,
    COALESCE(e.display_name, e.full_name) AS display_name,
    s.work_group_id,
    g.cycle_number,
    g.status AS group_status,
    s.worksite_id,
    w.label AS worksite_label,
    w.street,
    w.locality,
    w.source AS worksite_source,
    s.clock_in_method,
    s.clock_in_at,
    s.clock_out_at,
    (s.clock_out_at IS NULL) AS is_active,
    ((s.clock_in_at AT TIME ZONE cs.time_zone))::date AS work_date,
    s.lunch_minutes,
    s.gross_minutes,
    s.net_minutes,
    r.hourly_rate,
    round(((s.net_minutes / 60.0) * r.hourly_rate), 2) AS estimated_amount,
    rep.id AS report_id,
    rep.status AS report_status,
    rep.payment_status,
    s.needs_review,
    s.review_reason,
    s.source,
    s.clock_in_latitude,
    s.clock_in_longitude,
    s.clock_in_accuracy_m,
    ( SELECT count(*) AS count
           FROM public.shift_revisions sr
          WHERE (sr.shift_id = s.id)) AS revision_count,
    cs.time_zone,
    cs.currency_code,
    s.clock_out_latitude,
    s.clock_out_longitude,
    s.clock_out_street,
    s.clock_out_distance_m,
    s.location_mismatch,
    s.hours_only,
    s.auto_kind,
    s.auto_punches,
    ( SELECT COALESCE(e2.display_name, e2.full_name) AS "coalesce"
           FROM (public.shifts s2
             JOIN public.employees e2 ON ((e2.id = s2.employee_id)))
          WHERE ((s2.id = s.auto_from_shift_id) AND (s2.employee_id <> s.employee_id))) AS auto_with,
    w.is_active AS worksite_active,
    s.is_stat
   FROM ((((((public.shifts s
     JOIN public.employees e ON ((e.id = s.employee_id)))
     JOIN public.work_groups g ON ((g.id = s.work_group_id)))
     JOIN public.worksites w ON ((w.id = s.worksite_id)))
     CROSS JOIN public.company_settings cs)
     LEFT JOIN public.reports rep ON ((rep.work_group_id = s.work_group_id)))
     LEFT JOIN LATERAL ( SELECT wr.hourly_rate
           FROM public.wage_rates wr
          WHERE ((wr.employee_id = s.employee_id) AND (wr.effective_from <= ((s.clock_in_at AT TIME ZONE cs.time_zone))::date))
          ORDER BY wr.effective_from DESC
         LIMIT 1) r ON (true));

-- the same as before; stat pay is found by its own mark instead of by its job site
CREATE OR REPLACE FUNCTION private.auto_paystub(p_submission uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_cs    public.company_settings := private.settings();
  v_sub   public.hour_submissions;
  v_e     public.employees;
  v_dates date[];
  v_earn  jsonb;
  v_gross numeric;
  v_pay   date := private.local_date(now());
  v_row   public.paystubs;
  v_x     text;
  v_ded   jsonb := '[]'::jsonb;
  v_dsum  numeric := 0;
  v_amt   numeric;
  v_d     record;
begin
  if not coalesce(v_cs.auto_paystubs, true) then return null; end if;
  select * into v_sub from public.hour_submissions where id = p_submission;
  if v_sub.id is null or v_sub.period_start is null then return null; end if;
  if exists (select 1 from public.paystubs where submission_id = p_submission and voided_at is null) then return null; end if;
  select * into v_e from public.employees where id = v_sub.employee_id;
  if v_e.id is null then return null; end if;
  -- the days with hours in this submission
  select array_agg(distinct private.local_date(s.clock_in_at)) into v_dates
    from public.shifts s
   where s.clock_out_at is not null
     and s.work_group_id in (select r.work_group_id from public.reports r where r.submission_id = p_submission);
  if v_dates is null then return null; end if;
  -- someone without a wage rate: no automatic stub
  if exists (select 1 from public.daily_hours(v_sub.period_start, v_sub.period_end, v_sub.employee_id) d
              where d.work_date = any (v_dates) and (d.missing_rate or d.hourly_rate is null)) then return null; end if;
  v_x := trim(trailing '.' from trim(trailing '0' from to_char(v_cs.ot_multiplier, 'FM990.00')));
  with d as (
    select d.work_date, d.hourly_rate as rate, d.regular_minutes, d.overtime_minutes, d.double_time_minutes,
           coalesce((select sum(sd.net_minutes) from public.shift_details sd
                      where sd.employee_id = v_sub.employee_id and sd.work_date = d.work_date and not sd.is_active and sd.is_stat), 0) as stat
      from public.daily_hours(v_sub.period_start, v_sub.period_end, v_sub.employee_id) d
     where d.work_date = any (v_dates)),
  lines as (
    select 1 as ord, 'Regular hours' as label, rate, sum(regular_minutes - stat) as minutes, 1.0::numeric as mult from d group by rate
    union all
    select 2, 'Overtime (' || v_x || '×)', rate, sum(overtime_minutes), v_cs.ot_multiplier from d group by rate
    union all
    select 3, 'Double time (' || trim(trailing '.' from trim(trailing '0' from to_char(v_cs.dt_multiplier, 'FM990.00'))) || '×)', rate, sum(double_time_minutes), v_cs.dt_multiplier from d group by rate
    union all
    select 4, 'Statutory holiday pay', rate, sum(stat), 1.0 from d group by rate)
  select coalesce(jsonb_agg(jsonb_build_object('label', label, 'hours', round(minutes / 60.0, 2), 'rate', round(rate * mult, 4),
                                               'amount', round(minutes / 60.0 * rate * mult, 2)) order by ord, rate), '[]'::jsonb)
    into v_earn
    from lines where minutes > 0;
  if jsonb_array_length(v_earn) = 0 then return null; end if;
  select sum((x ->> 'amount')::numeric) into v_gross from jsonb_array_elements(v_earn) x;
  -- this person's deductions (Admin settings → Pay stubs): a percentage of the gross pay, or a fixed amount.
  -- They never take the net pay below zero.
  for v_d in select * from public.employee_deductions x where x.employee_id = v_e.id and x.value > 0 order by x.sort, x.created_at loop
    v_amt := case when v_d.kind = 'percent' then round(v_gross * v_d.value / 100.0, 2) else round(v_d.value, 2) end;
    v_amt := least(v_amt, greatest(v_gross - v_dsum, 0));
    if v_amt > 0 then
      v_ded := v_ded || jsonb_build_array(jsonb_build_object('label', v_d.label, 'amount', v_amt,
                 'basis', case when v_d.kind = 'percent' then trim(trailing '.' from trim(trailing '0' from to_char(v_d.value, 'FM990.0000'))) || '%' else null end));
      v_dsum := v_dsum + v_amt;
    end if;
  end loop;

  perform set_config('app.audit_action', 'auto_paystub', true);
  insert into public.paystubs (employee_id, employee, company, period_start, period_end, pay_date, earnings, deductions, gross, total_deductions, net,
                               note, currency_code, show_employee, created_by, submission_id, is_auto)
  values (v_e.id,
          jsonb_build_object('name', v_e.full_name, 'number', v_e.employee_number, 'payroll_id', v_e.payroll_id, 'address', nullif(btrim(coalesce(v_e.residential_address, '')), '')),
          jsonb_build_object('name', v_cs.company_name, 'address', v_cs.company_address, 'phone', v_cs.contact_phone, 'email', v_cs.contact_email),
          v_sub.period_start, v_sub.period_end, v_pay, v_earn, v_ded, v_gross, v_dsum, v_gross - v_dsum,
          case when jsonb_array_length(v_ded) > 0
               then 'Made automatically when the hours were submitted. Deductions are the percentages and amounts set for this employee.'
               else 'Made automatically when the hours were submitted. Deductions (income tax, CPP, EI) are not included.' end,
          v_cs.currency_code, true, null, p_submission, true)
  returning * into v_row;
  update public.paystubs set ytd = private.paystub_ytd(v_e.id, v_pay) where id = v_row.id returning * into v_row;
  -- hours sent back and submitted again: the automatic stub of the earlier submission no longer counts
  update public.paystubs p set voided_at = now(), void_reason = 'Replaced by No. ' || lpad(v_row.number::text, 5, '0') || ' (the hours were submitted again)'
   where p.employee_id = v_e.id and p.is_auto and p.voided_at is null and p.id <> v_row.id and p.submission_id is not null
     and not exists (select 1 from public.reports r where r.submission_id = p.submission_id);
  perform private.notify_employee(v_e.id, 'hours', 'Your pay stub is ready',
    format('Pay stub No. %s for %s – %s: %s %s. Open Earnings & payments to see or save it.', lpad(v_row.number::text, 5, '0'),
           to_char(v_row.period_start, 'Mon FMDD'), to_char(v_row.period_end, 'Mon FMDD, YYYY'), to_char(v_row.net, 'FM999,999,990.00'), v_row.currency_code),
    'earnings', null, jsonb_build_object('paystub', v_row.id));
  return v_row.id;
end;
$function$;

CREATE OR REPLACE FUNCTION public.daily_hours(p_from date, p_to date, p_employee_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(employee_id uuid, employee_number integer, full_name text, work_date date, week_start date, shift_count bigint, worksites text, first_clock_in timestamp with time zone, last_clock_out timestamp with time zone, lunch_minutes bigint, net_minutes numeric, regular_minutes numeric, overtime_minutes numeric, double_time_minutes numeric, hourly_rate numeric, estimated_amount numeric, missing_rate boolean)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  with cs as (select * from public.company_settings where id),
  d as (
    select sd.employee_id, sd.employee_number, sd.full_name, sd.work_date,
           count(*) as shift_count, string_agg(distinct sd.worksite_label, '; ') as worksites,
           min(sd.clock_in_at) as first_in, max(sd.clock_out_at) as last_out,
           sum(sd.lunch_minutes)::bigint as lunch, sum(sd.net_minutes) as net,
           coalesce(sum(sd.net_minutes) filter (where sd.is_stat), 0) as stat,   -- stat holiday pay: paid, but not time worked
           max(sd.hourly_rate) as rate, bool_or(sd.hourly_rate is null) as missing
    from public.shift_details sd
    where not sd.is_active
      and sd.work_date between p_from - 6 and p_to
      and (p_employee_id is null or sd.employee_id = p_employee_id)
    group by sd.employee_id, sd.employee_number, sd.full_name, sd.work_date),
  t as (
    select d.*, cs.overtime_enabled as oe, cs.daily_ot_after_hours * 60 as dot, cs.daily_dt_after_hours * 60 as ddt,
           cs.weekly_ot_after_hours * 60 as wot, cs.ot_multiplier as om, cs.dt_multiplier as dm,
           d.work_date - ((extract(dow from d.work_date)::int - cs.week_starts_on + 7) % 7) as wk
    from d cross join cs),
  u as (
    select t.*,
           case when oe then least(net - stat, dot) else net - stat end                    as reg0,
           case when oe then greatest(0, least(net - stat, ddt) - dot) else 0 end         as ot0,
           case when oe then greatest(0, net - stat - ddt) else 0 end                     as dt0
    from t),
  w as (
    select u.*, sum(reg0) over (partition by u.employee_id, wk order by work_date) as cum from u),
  f as (
    select w.*, case when oe then greatest(0, cum - wot) - greatest(0, cum - reg0 - wot) else 0 end as wex from w)
  select f.employee_id, f.employee_number, f.full_name, f.work_date, f.wk, f.shift_count, f.worksites,
         f.first_in, f.last_out, f.lunch, f.net,
         f.reg0 - f.wex + f.stat, f.ot0 + f.wex, f.dt0, f.rate,
         round(((f.reg0 - f.wex + f.stat) * coalesce(f.rate, 0) + (f.ot0 + f.wex) * coalesce(f.rate, 0) * f.om
                + f.dt0 * coalesce(f.rate, 0) * f.dm) / 60.0, 2),
         f.missing
  from f
  where f.work_date between p_from and p_to
  order by f.employee_number, f.work_date;
$function$;

CREATE OR REPLACE FUNCTION private.stat_pay_calc(p_emp uuid, p_day date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_from   date := p_day - 30;
  v_to     date := p_day - 1;
  v_start  date;
  v_days   int;
  v_min    numeric;
  v_amt    numeric;
  v_rated  boolean;
  v_emp30  boolean;
  v_ok     boolean;
begin
  -- employed since: the start date on their profile, or else when they were added / first worked
  select coalesce(e.employment_start_date,
                  least((e.created_at at time zone cs.time_zone)::date,
                        (select min(sd.work_date) from public.shift_details sd where sd.employee_id = p_emp and not sd.is_stat)))
    into v_start
    from public.employees e cross join public.company_settings cs where e.id = p_emp and cs.id;
  select count(distinct sd.work_date), coalesce(sum(sd.net_minutes), 0), sum(sd.estimated_amount), coalesce(bool_and(sd.hourly_rate is not null), false)
    into v_days, v_min, v_amt, v_rated
    from public.shift_details sd
   where sd.employee_id = p_emp and not sd.is_active and not sd.is_stat
     and sd.work_date between v_from and v_to and sd.net_minutes > 0;
  v_emp30 := v_start is not null and v_start <= p_day - 30;
  v_ok := v_emp30 and v_days >= 15;
  return jsonb_build_object(
    'eligible', v_ok, 'employed_30_days', v_emp30, 'days_worked', v_days, 'total_minutes', v_min,
    'avg_minutes', case when v_days > 0 then round(v_min / v_days) end,
    'avg_pay', case when v_days > 0 and v_rated then round(v_amt / v_days, 2) end,
    'from', v_from, 'to', v_to,
    'reason', case when v_ok then format('Worked %s of the 30 days before', v_days)
                   when not v_emp30 then 'Employed less than 30 days before the holiday'
                   else format('Worked %s of the 30 days before (needs 15)', v_days) end);
end;
$function$;

CREATE OR REPLACE FUNCTION public.admin_stat_pay_overview()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_admin uuid := private.require_admin();
  v_cs    public.company_settings := private.settings();
  v_today date := (now() at time zone v_cs.time_zone)::date;
begin
  perform private.seed_stat_holidays(extract(year from v_today)::int);
  perform private.seed_stat_holidays(extract(year from v_today)::int + 1);
  return jsonb_build_object(
    'auto', v_cs.stat_pay_auto, 'today', v_today,
    'holidays', (select coalesce(jsonb_agg(jsonb_build_object('date', h.holiday_date, 'name', h.name, 'is_custom', h.is_custom, 'removed', h.removed,
                                                              'auto_done_at', h.auto_done_at, 'auto_result', h.auto_result,
                                                              'given', (select count(*) from public.shifts s
                                                                         where s.is_stat and s.hours_only and private.local_date(s.clock_in_at) = h.holiday_date))
                                           order by h.holiday_date), '[]'::jsonb)
                   from public.stat_holidays h where h.holiday_date between v_today - 366 and v_today + 400),
    'employees', (select coalesce(jsonb_agg(jsonb_build_object('employee_id', e.id, 'name', coalesce(e.display_name, e.full_name), 'auto', e.stat_pay_auto)
                                            order by coalesce(e.display_name, e.full_name)), '[]'::jsonb)
                    from public.employees e join public.employee_access a on a.employee_id = e.id where a.status = 'active'));
end;
$function$;

CREATE OR REPLACE FUNCTION private.stat_entry(p_emp uuid, p_day date)
 RETURNS public.shifts
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select s.* from public.shifts s
   where s.employee_id = p_emp and s.is_stat and s.hours_only and private.local_date(s.clock_in_at) = p_day
   limit 1;
$function$;

CREATE OR REPLACE FUNCTION private.add_stat_entry(p_emp uuid, p_day date, p_minutes integer, p_why text, p_by uuid, p_request_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_cs    public.company_settings := private.settings();
  v_site  uuid := private.stat_site_for(p_emp, p_day);   -- the job site they work at (no separate stat site)
  v_by    uuid := coalesce(p_by, (select employee_id from public.employee_access where role = 'admin' and status = 'active' order by approved_at limit 1));
  v_in    timestamptz;
  v_group uuid;
  v_id    uuid;
  v_name  text := coalesce((select name from public.stat_holidays where holiday_date = p_day), 'Stat holiday');
begin
  if (private.stat_entry(p_emp, p_day)).id is not null then return null; end if;
  perform private.check_hours_only(p_day, p_minutes);
  v_in := p_day::timestamp at time zone v_cs.time_zone;
  perform set_config('app.audit_action', 'stat_pay', true);
  v_group := private.open_group_for(p_emp, v_site);
  insert into public.shifts (employee_id, work_group_id, worksite_id, clock_in_at, clock_out_at, lunch_minutes,
                             clock_in_method, clock_in_request_id, source, hours_only, is_stat)
  values (p_emp, v_group, v_site, v_in, v_in + make_interval(mins => p_minutes), 0, 'admin', coalesce(p_request_id, gen_random_uuid()), 'admin_added', true, true)
  returning id into v_id;
  insert into public.shift_revisions (shift_id, revision_no, change_kind, old_values, new_values, reason, changed_by)
  values (v_id, 1, 'admin_add', null,
          jsonb_build_object('hours_only', true, 'work_date', p_day, 'net_minutes', p_minutes, 'clock_in_at', v_in,
                             'clock_out_at', v_in + make_interval(mins => p_minutes), 'lunch_minutes', 0, 'worksite_id', v_site,
                             'work_group_id', v_group, 'stat_holiday', v_name),
          left('Stat holiday pay: ' || v_name || coalesce(' — ' || nullif(btrim(p_why), ''), ''), 1000), v_by);
  perform private.notify_employee(p_emp, 'hours', 'Stat holiday pay added',
    format('%s (%s): %s.', v_name, to_char(p_day, 'Mon DD'), private.hm(p_minutes)), 'hours');
  return v_id;
end;
$function$;

-- stat pay already added: marked, and moved from the "Stat holiday pay" site into each employee's own job site
-- (each pay group moves whole: its hours, reports, notes, and paid/submitted status stay exactly as they were)
update public.shifts s set is_stat = true
  from public.worksites w where w.id = s.worksite_id and w.source = 'stat' and not s.is_stat;
do $$
declare g public.work_groups; v_into uuid; v_target uuid; v_cycle int; v_moved int := 0;
begin
  perform set_config('app.audit_action', 'stat_pay_moved', true);
  for g in select wg.* from public.work_groups wg join public.worksites w on w.id = wg.worksite_id and w.source = 'stat'
            order by wg.employee_id, wg.cycle_number loop
    v_into := private.stat_site_for(g.employee_id, (select max(private.local_date(s.clock_in_at)) from public.shifts s where s.work_group_id = g.id));
    if v_into is null or exists (select 1 from public.worksites where id = v_into and source = 'stat') then continue; end if;
    v_target := null;
    if g.status = 'open' then
      select id into v_target from public.work_groups where employee_id = g.employee_id and worksite_id = v_into and status = 'open';
    end if;
    if v_target is null then
      select coalesce(max(cycle_number), 0) + 1 into v_cycle from public.work_groups where employee_id = g.employee_id and worksite_id = v_into;
      insert into public.work_groups (employee_id, worksite_id, cycle_number, status, opened_at, closed_at)
      values (g.employee_id, v_into, v_cycle, g.status, g.opened_at, g.closed_at)
      returning id into v_target;
    end if;
    update public.shifts set work_group_id = v_target, worksite_id = v_into where work_group_id = g.id;
    update public.reports set work_group_id = v_target where work_group_id = g.id;
    update public.notes set work_group_id = v_target where work_group_id = g.id;
    update public.correction_requests set work_group_id = v_target where work_group_id = g.id;
    perform set_config('timeclock.admin_delete', 'on', true);
    delete from public.work_groups where id = g.id;
    perform set_config('timeclock.admin_delete', 'off', true);
    v_moved := v_moved + 1;
  end loop;
  -- the "Stat holiday pay" job site goes away once nothing is left in it
  begin
    delete from public.worksites w where w.source = 'stat'
       and not exists (select 1 from public.shifts s where s.worksite_id = w.id)
       and not exists (select 1 from public.work_groups x where x.worksite_id = w.id);
  exception when others then null;
  end;
  if v_moved > 0 then raise notice '% stat holiday pay group(s) moved into the employees'' job sites', v_moved; end if;
end $$;

commit;

notify pgrst, 'reload schema';
