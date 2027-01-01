-- =====================================================================
--  SHIFTORA — DATABASE STEP BB: planned access changes are for admins only
--  Run AFTER step BA. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  1. A planned suspension or deactivation (its day, return day and reason) can only be read by admins.
--     Before, an employee with programming skills could read their own planned date through the database.
--  2. Someone who is signed in but not approved by you no longer sees even how photos are stored.
--  Who can get in doesn't change: only people you add or approve. Everyone else sees nothing.
--  Nothing else changes: IncAtor instant (incator_push, incator_check), incator_worksites and the IncAtor photos
--  stay exactly as they are. Safe to run again. Supabase shows "Success. No rows returned".
-- =====================================================================
begin;

-- 1. employees may read their own access record, but not the planned change in it
do $$
declare v_cols text;
begin
  select string_agg(quote_ident(column_name), ', ' order by ordinal_position) into v_cols
    from information_schema.columns
   where table_schema = 'public' and table_name = 'employee_access'
     and column_name not like 'change\_%' and column_name not like 'resume\_%';
  execute 'revoke all on public.employee_access from anon';
  execute 'revoke select on public.employee_access from authenticated';
  execute format('grant select (%s) on public.employee_access to authenticated', v_cols);
end $$;

-- 2. photo settings only for people with access
create or replace function public.my_photo_access()
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('see_all', private.can_see_all_photos(), 'admin', private.is_admin(),
    'mode', case when private.current_employee_id() is not null then (private.settings()).photo_storage end,
    'drive_connected', case when private.is_admin() then (select drive_refresh_token is not null from private.backup_config where id) end,
    'total_bytes', case when private.is_admin() then (select coalesce(sum(size_bytes), 0) from public.job_photos) end,
    'total_photos', case when private.is_admin() then (select count(*) from public.job_photos) end,
    'in_drive', case when private.is_admin() then (select count(*) from public.job_photos where drive_file_id is not null) end,
    'waiting', case when private.is_admin() then (select count(*) from public.job_photos where drive_file_id is null) end,
    'drive_errors', case when private.is_admin() then (select count(*) from public.job_photos where drive_error is not null) end);
$$;

commit;

notify pgrst, 'reload schema';
