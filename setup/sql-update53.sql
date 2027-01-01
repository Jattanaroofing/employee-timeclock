-- =====================================================================
--  SHIFTORA — DATABASE STEP BA: advances, planned suspensions, employee ID numbers
--  Run AFTER step AZ. SQL Editor -> New query -> paste -> Run.
--  (If Supabase shows a warning pop-up, choose "Run without RLS".)
--
--  1. Advances (Employees → Advances): money you give an employee before payday. Each advance is paid back
--     by itself from the next pay (all of it, or a set amount each pay), oldest advance first. Several advances
--     per person. The pay stub shows "Advance repayment", and Summary shows what is left to pay.
--  2. Planned suspension or deactivation (Employees → Suspend / Deactivate → "At the end of a day"):
--     the person keeps access until the end of the day you choose, then loses it by itself. A suspension can
--     also have a day they get access back.
--  3. Employee ID numbers (Admin settings → Employee ID numbers): choose the number IDs start from. With 1000,
--     the first employee is 10001, the next 10002, and so on. Nothing changes until you choose a number.
--  Nothing else changes: IncAtor instant (incator_push, incator_check), incator_worksites, the IncAtor photos and
--  everything from earlier steps stay as they are.
--  Safe to run again. Supabase shows "Success. No rows returned".
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1. Advances
-- ---------------------------------------------------------------------
create table if not exists public.employee_advances (
  id             uuid primary key default gen_random_uuid(),
  employee_id    uuid not null references public.employees(id) on delete cascade,
  amount         numeric(12, 2) not null check (amount > 0 and amount <= 1000000),
  given_on       date not null,
  per_pay        numeric(12, 2) check (per_pay is null or per_pay > 0),   -- empty: all of it from the next pay
  note           text check (note is null or length(note) <= 300),
  request_id     uuid unique,
  created_at     timestamptz not null default now(),
  created_by     uuid references public.employees(id) on delete set null,
  cancelled_at   timestamptz,
  cancelled_by   uuid references public.employees(id) on delete set null,
  cancel_reason  text check (cancel_reason is null or length(cancel_reason) <= 300),
  cancelled_left numeric(12, 2)
);
create index if not exists employee_advances_emp_idx on public.employee_advances (employee_id, given_on, created_at);
alter table public.employee_advances enable row level security;
revoke all on public.employee_advances from anon, authenticated;
drop trigger if exists audit_employee_advances on public.employee_advances;
create trigger audit_employee_advances after insert or update or delete on public.employee_advances
  for each row execute function private.audit_row_change('id');

-- paid back some other way (cash, transfer …)
create table if not exists public.advance_paybacks (
  id          uuid primary key default gen_random_uuid(),
  advance_id  uuid not null references public.employee_advances(id) on delete cascade,
  employee_id uuid not null references public.employees(id) on delete cascade,
  amount      numeric(12, 2) not null check (amount > 0),
  paid_on     date not null,
  note        text check (note is null or length(note) <= 300),
  request_id  uuid unique,
  created_at  timestamptz not null default now(),
  created_by  uuid references public.employees(id) on delete set null,
  voided_at   timestamptz,
  voided_by   uuid references public.employees(id) on delete set null,
  void_reason text check (void_reason is null or length(void_reason) <= 300)
);
create index if not exists advance_paybacks_adv_idx on public.advance_paybacks (advance_id);
alter table public.advance_paybacks enable row level security;
revoke all on public.advance_paybacks from anon, authenticated;
drop trigger if exists audit_advance_paybacks on public.advance_paybacks;
create trigger audit_advance_paybacks after insert or update or delete on public.advance_paybacks
  for each row execute function private.audit_row_change('id');

-- the part of a payment that was kept to pay back an advance (no link rule, so backups restore in any order)
alter table public.payments add column if not exists advance_id uuid;
create index if not exists payments_advance_idx on public.payments (advance_id) where advance_id is not null;

-- backups include the advances
create or replace function private.backup_tables()
returns text[]
language sql immutable set search_path = ''
as $$
  select array['delete_actions', 'deleted_records', 'employees', 'employee_access', 'employee_google_accounts', 'employee_preferences', 'access_requests',
               'company_settings', 'worksites', 'work_groups', 'wage_rates', 'deleted_shifts', 'shifts', 'shift_breaks', 'hour_submissions',
               'reports', 'report_snapshots', 'correction_requests', 'shift_revisions', 'payments', 'notes', 'export_log',
               'restore_runs', 'audit_log', 'company_logo', 'photo_groups', 'job_photos',
               'worksite_aliases', 'photo_group_todos', 'message_templates', 'crew_messages', 'crew_message_recipients',
               'safety_checklist_items', 'safety_checks', 'expenses', 'time_off_requests',
               'employee_policies', 'policy_acceptances', 'auto_clock', 'paystubs',
               'employee_advances', 'advance_paybacks'];
$$;

-- what is still to be paid back of one advance
create or replace function private.advance_left(p_advance uuid)
returns numeric
language sql stable security definer set search_path = ''
as $$
  select case when a.cancelled_at is not null then 0::numeric else greatest(a.amount
           - coalesce((select sum(p.amount) from public.payments p where p.advance_id = a.id and p.voided_at is null), 0)
           - coalesce((select sum(b.amount) from public.advance_paybacks b where b.advance_id = a.id and b.voided_at is null), 0), 0) end
    from public.employee_advances a where a.id = p_advance;
$$;

-- this person's pay stub deductions (Admin settings → Pay stubs) on an amount, worked out like the pay stub does
create or replace function private.other_deductions(p_employee uuid, p_gross numeric)
returns numeric
language plpgsql stable security definer set search_path = ''
as $$
declare v_sum numeric := 0; v_amt numeric; v_d record;
begin
  if coalesce(p_gross, 0) <= 0 then return 0; end if;
  for v_d in select * from public.employee_deductions x where x.employee_id = p_employee and x.value > 0 order by x.sort, x.created_at loop
    v_amt := case when v_d.kind = 'percent' then round(p_gross * v_d.value / 100.0, 2) else round(v_d.value, 2) end;
    v_sum := v_sum + least(v_amt, greatest(p_gross - v_sum, 0));
  end loop;
  return v_sum;
end;
$$;

-- The plan: which unpaid hours pay back which advance, and how much. Oldest hours first, oldest advance first.
-- Each advance takes all that is left of it (or its set amount each pay), never more than the pay after deductions.
create or replace function private.advance_plan(p_employee uuid)
returns table (submission_id uuid, advance_id uuid, amount numeric)
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_ids  uuid[];
  v_left numeric[];
  v_per  numeric[];
  v_s    record;
  v_due  numeric;
  v_take numeric;
  i      int;
begin
  select array_agg(a.id order by a.given_on, a.created_at), array_agg(private.advance_left(a.id) order by a.given_on, a.created_at),
         array_agg(a.per_pay order by a.given_on, a.created_at)
    into v_ids, v_left, v_per
    from public.employee_advances a where a.employee_id = p_employee and a.cancelled_at is null;
  if v_ids is null then return; end if;
  for v_s in select s.id, s.current_estimated_amount - s.amount_paid_total as due, s.missing_rate, s.has_returned
               from public.submission_details s
              where s.employee_id = p_employee and s.status <> 'paid'
              order by s.period_start nulls last, s.submitted_at, s.id loop
    continue when v_s.missing_rate or v_s.has_returned;
    v_due := greatest(round(coalesce(v_s.due, 0), 2) - private.other_deductions(p_employee, round(coalesce(v_s.due, 0), 2)), 0);
    for i in 1 .. array_length(v_ids, 1) loop
      exit when v_due <= 0;
      continue when v_left[i] <= 0;
      v_take := least(v_left[i], coalesce(v_per[i], v_left[i]), v_due);
      if v_take > 0 then
        submission_id := v_s.id; advance_id := v_ids[i]; amount := v_take;
        return next;
        v_left[i] := v_left[i] - v_take;
        v_due := v_due - v_take;
      end if;
    end loop;
  end loop;
end;
$$;

-- what one batch of hours pays back: kept from its payment once paid, otherwise the plan. [{advance_id, amount}]
create or replace function private.submission_advance_lines(p_sub uuid)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare v_sub public.hour_submissions;
begin
  select * into v_sub from public.hour_submissions where id = p_sub;
  if v_sub.id is null then return '[]'::jsonb; end if;
  if v_sub.status = 'paid' then
    return coalesce((select jsonb_agg(jsonb_build_object('advance_id', x.advance_id, 'amount', x.amount) order by x.given_on, x.advance_id)
                       from (select p.advance_id, sum(p.amount) as amount, min(a.given_on) as given_on
                               from public.payments p
                               join public.reports r on r.id = p.report_id
                               left join public.employee_advances a on a.id = p.advance_id
                              where r.submission_id = p_sub and p.advance_id is not null and p.voided_at is null
                              group by p.advance_id) x), '[]'::jsonb);
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object('advance_id', x.advance_id, 'amount', x.amount))
                     from private.advance_plan(v_sub.employee_id) x where x.submission_id = p_sub), '[]'::jsonb);
end;
$$;

-- automatic pay stubs: the same as before, plus the advance paid back from this pay.
-- p_replace: make the stub of these hours again (the earlier one is then replaced).
CREATE OR REPLACE FUNCTION private.make_auto_paystub(p_submission uuid, p_replace uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $$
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
  v_adv   numeric := 0;
  v_given date;
  v_old   public.paystubs;
begin
  if not coalesce(v_cs.auto_paystubs, true) then return null; end if;
  select * into v_sub from public.hour_submissions where id = p_submission;
  if v_sub.id is null or v_sub.period_start is null then return null; end if;
  if p_replace is null and exists (select 1 from public.paystubs where submission_id = p_submission and voided_at is null) then return null; end if;
  if p_replace is not null then
    select * into v_old from public.paystubs where id = p_replace and submission_id = p_submission and is_auto and voided_at is null;
    if v_old.id is null then return null; end if;
  end if;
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
  -- advances (Employees → Advances): what is paid back from this pay. Never more than what is left of the pay.
  for v_d in select (x ->> 'advance_id')::uuid as advance_id, (x ->> 'amount')::numeric as amount
               from jsonb_array_elements(private.submission_advance_lines(p_submission)) x loop
    v_amt := least(round(v_d.amount, 2), greatest(v_gross - v_dsum, 0));
    if v_amt > 0 then
      select a.given_on into v_given from public.employee_advances a where a.id = v_d.advance_id;
      v_ded := v_ded || jsonb_build_array(jsonb_build_object('label', 'Advance repayment', 'amount', v_amt,
                 'basis', 'advance of ' || to_char(v_given, 'Mon FMDD, YYYY'), 'advance_id', v_d.advance_id));
      v_dsum := v_dsum + v_amt; v_adv := v_adv + v_amt;
    end if;
  end loop;

  perform set_config('app.audit_action', 'auto_paystub', true);
  -- made again: the earlier stub of these hours is set aside first (only one stub per batch of hours counts)
  if v_old.id is not null then
    update public.paystubs set voided_at = now(), void_reason = 'Replaced (the advance paid back from this pay changed)' where id = v_old.id;
  end if;
  insert into public.paystubs (employee_id, employee, company, period_start, period_end, pay_date, earnings, deductions, gross, total_deductions, net,
                               note, currency_code, show_employee, created_by, submission_id, is_auto)
  values (v_e.id,
          jsonb_build_object('name', v_e.full_name, 'number', v_e.employee_number, 'payroll_id', v_e.payroll_id, 'address', nullif(btrim(coalesce(v_e.residential_address, '')), '')),
          jsonb_build_object('name', v_cs.company_name, 'address', v_cs.company_address, 'phone', v_cs.contact_phone, 'email', v_cs.contact_email),
          v_sub.period_start, v_sub.period_end, v_pay, v_earn, v_ded, v_gross, v_dsum, v_gross - v_dsum,
          case when jsonb_array_length(v_ded) > 0 and v_adv = v_dsum
               then 'Made automatically when the hours were submitted. Deductions (income tax, CPP, EI) are not included. The advance repayment is part of an advance you were given.'
               when jsonb_array_length(v_ded) > 0
               then 'Made automatically when the hours were submitted. Deductions are the percentages and amounts set for this employee'
                    || case when v_adv > 0 then ', and the advance paid back from this pay.' else '.' end
               else 'Made automatically when the hours were submitted. Deductions (income tax, CPP, EI) are not included.' end,
          v_cs.currency_code, true, null, p_submission, true)
  returning * into v_row;
  -- a stub made again because the advance paid back from this pay changed: the earlier one no longer counts
  if v_old.id is not null then
    update public.paystubs set void_reason = 'Replaced by No. ' || lpad(v_row.number::text, 5, '0') || ' (the advance paid back from this pay changed)'
     where id = v_old.id;
  end if;
  update public.paystubs set ytd = private.paystub_ytd(v_e.id, v_pay) where id = v_row.id returning * into v_row;
  -- hours sent back and submitted again: the automatic stub of the earlier submission no longer counts
  update public.paystubs p set voided_at = now(), void_reason = 'Replaced by No. ' || lpad(v_row.number::text, 5, '0') || ' (the hours were submitted again)'
   where p.employee_id = v_e.id and p.is_auto and p.voided_at is null and p.id <> v_row.id and p.submission_id is not null
     and not exists (select 1 from public.reports r where r.submission_id = p.submission_id);
  perform private.notify_employee(v_e.id, 'hours', case when v_old.id is null then 'Your pay stub is ready' else 'Your pay stub was updated' end,
    format('Pay stub No. %s for %s – %s: %s %s. Open Earnings & payments to see or save it.', lpad(v_row.number::text, 5, '0'),
           to_char(v_row.period_start, 'Mon FMDD'), to_char(v_row.period_end, 'Mon FMDD, YYYY'), to_char(v_row.net, 'FM999,999,990.00'), v_row.currency_code),
    'earnings', null, jsonb_build_object('paystub', v_row.id));
  return v_row.id;
end;
$$;

create or replace function private.auto_paystub(p_submission uuid)
returns uuid
language sql security definer set search_path = ''
as $$ select private.make_auto_paystub(p_submission, null); $$;

-- after an advance changes: the automatic stubs of unpaid hours (and p_also) are made again where the advance part changed
create or replace function private.refresh_advance_stubs(p_employee uuid, p_also uuid default null)
returns integer
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_st   record;
  v_have numeric;
  v_want numeric;
  n      int := 0;
begin
  if not coalesce((private.settings()).auto_paystubs, true) then return 0; end if;
  for v_st in select p.* from public.paystubs p join public.hour_submissions s on s.id = p.submission_id
               where p.employee_id = p_employee and p.is_auto and p.voided_at is null and (s.status <> 'paid' or s.id = p_also) loop
    select coalesce(sum((d ->> 'amount')::numeric), 0) into v_have from jsonb_array_elements(v_st.deductions) d where d ? 'advance_id';
    select coalesce(sum((x ->> 'amount')::numeric), 0) into v_want from jsonb_array_elements(private.submission_advance_lines(v_st.submission_id)) x;
    v_want := least(round(v_want, 2), greatest(v_st.gross - (v_st.total_deductions - v_have), 0));
    if round(v_have, 2) <> round(v_want, 2) then
      if private.make_auto_paystub(v_st.submission_id, v_st.id) is not null then n := n + 1; end if;
    end if;
  end loop;
  return n;
exception when others then
  raise warning 'Pay stubs not updated for the advance (%)', sqlerrm;   -- an advance is never lost because of a pay stub
  return n;
end;
$$;

-- one advance, as the app shows it
create or replace function private.advance_json(p_advance uuid, p_for_admin boolean)
returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('id', a.id, 'amount', a.amount, 'given_on', a.given_on, 'per_pay', a.per_pay, 'note', a.note,
           'created_at', a.created_at, 'cancelled_at', a.cancelled_at, 'cancel_reason', a.cancel_reason, 'cancelled_left', a.cancelled_left,
           'left', private.advance_left(a.id),
           'paid', coalesce((select sum(p.amount) from public.payments p where p.advance_id = a.id and p.voided_at is null), 0)
                 + coalesce((select sum(b.amount) from public.advance_paybacks b where b.advance_id = a.id and b.voided_at is null), 0),
           'next', coalesce((select sum(x.amount) from private.advance_plan(a.employee_id) x where x.advance_id = a.id), 0),
           'history', coalesce((select jsonb_agg(h order by h ->> 'on', h ->> 'at') from (
               select jsonb_build_object('kind', 'pay', 'on', p.paid_on, 'at', p.created_at, 'amount', p.amount,
                        'from', s.period_start, 'to', s.period_end) as h
                 from public.payments p
                 join public.reports r on r.id = p.report_id
                 left join public.hour_submissions s on s.id = r.submission_id
                where p.advance_id = a.id and p.voided_at is null
               union all
               select jsonb_build_object('kind', 'other', 'id', b.id, 'on', b.paid_on, 'at', b.created_at, 'amount', b.amount, 'note', b.note)
                 from public.advance_paybacks b where b.advance_id = a.id and b.voided_at is null) q), '[]'::jsonb)
         ) || case when p_for_admin then jsonb_build_object('employee_id', a.employee_id) else '{}'::jsonb end
    from public.employee_advances a where a.id = p_advance;
$$;

-- Employees → Advances: one person's advances
create or replace function public.admin_advances(p_employee uuid)
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  if not exists (select 1 from public.employees where id = p_employee) then raise exception 'Employee not found' using errcode = 'P0002'; end if;
  return jsonb_build_object(
    'advances', coalesce((select jsonb_agg(private.advance_json(a.id, true) order by a.given_on desc, a.created_at desc)
                            from public.employee_advances a where a.employee_id = p_employee), '[]'::jsonb),
    'left', coalesce((select sum(private.advance_left(a.id)) from public.employee_advances a where a.employee_id = p_employee), 0),
    'next', coalesce((select sum(x.amount) from private.advance_plan(p_employee) x), 0));
end;
$$;

-- Summary: what each batch of unpaid hours pays back, and what is left for each person
create or replace function public.admin_advances_due()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin(); v_e uuid; v_due jsonb := '{}'::jsonb; v_left jsonb := '{}'::jsonb; v_l numeric;
begin
  for v_e in select distinct a.employee_id from public.employee_advances a where a.cancelled_at is null loop
    v_l := coalesce((select sum(private.advance_left(a.id)) from public.employee_advances a where a.employee_id = v_e), 0);
    continue when v_l <= 0;
    v_left := v_left || jsonb_build_object(v_e::text, v_l);
    v_due := v_due || coalesce((select jsonb_object_agg(x.submission_id::text, x.amount)
                                  from (select p.submission_id, sum(p.amount) as amount from private.advance_plan(v_e) p group by p.submission_id) x), '{}'::jsonb);
  end loop;
  return jsonb_build_object('due', v_due, 'left', v_left);
end;
$$;

create or replace function public.admin_add_advance(p_employee uuid, p_amount numeric, p_given_on date, p_per_pay numeric, p_note text, p_request_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_cs    public.company_settings := private.settings();
  v_a     public.employee_advances;
begin
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  if exists (select 1 from public.employee_advances where request_id = p_request_id) then return public.admin_advances(p_employee); end if;
  if not exists (select 1 from public.employees where id = p_employee) then raise exception 'Employee not found' using errcode = 'P0002'; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'Enter the amount of the advance.' using errcode = '22023'; end if;
  if p_amount > 1000000 then raise exception 'That amount is too large.' using errcode = '22023'; end if;
  if p_given_on is null or p_given_on > private.local_date(now()) then raise exception 'Enter the day you gave the advance (not in the future).' using errcode = '22023'; end if;
  if p_given_on < private.local_date(now()) - 3650 then raise exception 'That day is too long ago.' using errcode = '22023'; end if;
  if p_per_pay is not null and p_per_pay <= 0 then raise exception 'The amount each pay must be more than zero.' using errcode = '22023'; end if;
  perform set_config('app.audit_action', 'admin_add_advance', true);
  insert into public.employee_advances (employee_id, amount, given_on, per_pay, note, request_id, created_by)
  values (p_employee, round(p_amount, 2), p_given_on, case when p_per_pay is null or round(p_per_pay, 2) >= round(p_amount, 2) then null else round(p_per_pay, 2) end,
          nullif(btrim(left(p_note, 300)), ''), p_request_id, v_admin)
  returning * into v_a;
  perform private.notify_employee(p_employee, 'hours', 'Advance recorded',
    format('An advance of %s %s (%s) was recorded. It is paid back from your next pay%s. See Earnings & payments.',
           to_char(v_a.amount, 'FM999,999,990.00'), v_cs.currency_code, to_char(v_a.given_on, 'Mon FMDD'),
           case when v_a.per_pay is null then '' else format(', %s each pay', to_char(v_a.per_pay, 'FM999,999,990.00')) end),
    'earnings', null, jsonb_build_object('advance', v_a.id));
  perform private.refresh_advance_stubs(p_employee);
  return public.admin_advances(p_employee);
end;
$$;

create or replace function public.admin_change_advance(p_advance uuid, p_amount numeric, p_per_pay numeric, p_note text)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_a     public.employee_advances;
  v_paid  numeric;
begin
  select * into v_a from public.employee_advances where id = p_advance for update;
  if v_a.id is null then raise exception 'Advance not found' using errcode = 'P0002'; end if;
  if v_a.cancelled_at is not null then raise exception 'This advance was cancelled.' using errcode = 'P0001'; end if;
  if p_amount is null or p_amount <= 0 or p_amount > 1000000 then raise exception 'Enter the amount of the advance.' using errcode = '22023'; end if;
  if p_per_pay is not null and p_per_pay <= 0 then raise exception 'The amount each pay must be more than zero.' using errcode = '22023'; end if;
  v_paid := v_a.amount - private.advance_left(v_a.id);
  if round(p_amount, 2) < round(v_paid, 2) then
    raise exception 'The advance can’t be less than what was already paid back (%).', to_char(v_paid, 'FM999,999,990.00') using errcode = '22023';
  end if;
  perform set_config('app.audit_action', 'admin_change_advance', true);
  update public.employee_advances
     set amount = round(p_amount, 2),
         per_pay = case when p_per_pay is null or round(p_per_pay, 2) >= round(p_amount, 2) then null else round(p_per_pay, 2) end,
         note = nullif(btrim(left(p_note, 300)), '')
   where id = v_a.id;
  perform private.refresh_advance_stubs(v_a.employee_id);
  return public.admin_advances(v_a.employee_id);
end;
$$;

-- paid back some other way (cash, a transfer …)
create or replace function public.admin_advance_payback(p_advance uuid, p_amount numeric, p_paid_on date, p_note text, p_request_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_a     public.employee_advances;
  v_left  numeric;
begin
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  select * into v_a from public.employee_advances where id = p_advance for update;
  if v_a.id is null then raise exception 'Advance not found' using errcode = 'P0002'; end if;
  if exists (select 1 from public.advance_paybacks where request_id = p_request_id) then return public.admin_advances(v_a.employee_id); end if;
  if v_a.cancelled_at is not null then raise exception 'This advance was cancelled.' using errcode = 'P0001'; end if;
  v_left := private.advance_left(v_a.id);
  if p_amount is null or p_amount <= 0 then raise exception 'Enter the amount paid back.' using errcode = '22023'; end if;
  if round(p_amount, 2) > round(v_left, 2) then
    raise exception 'That is more than what is left of the advance (%).', to_char(v_left, 'FM999,999,990.00') using errcode = '22023';
  end if;
  if p_paid_on is null or p_paid_on > private.local_date(now()) then raise exception 'Enter the day it was paid back (not in the future).' using errcode = '22023'; end if;
  perform set_config('app.audit_action', 'admin_advance_payback', true);
  insert into public.advance_paybacks (advance_id, employee_id, amount, paid_on, note, request_id, created_by)
  values (v_a.id, v_a.employee_id, round(p_amount, 2), p_paid_on, nullif(btrim(left(p_note, 300)), ''), p_request_id, v_admin);
  perform private.refresh_advance_stubs(v_a.employee_id);
  return public.admin_advances(v_a.employee_id);
end;
$$;

create or replace function public.admin_undo_advance_payback(p_payback uuid, p_reason text)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin(); v_b public.advance_paybacks;
begin
  select * into v_b from public.advance_paybacks where id = p_payback for update;
  if v_b.id is null then raise exception 'Not found' using errcode = 'P0002'; end if;
  if v_b.voided_at is null then
    perform set_config('app.audit_action', 'admin_undo_advance_payback', true);
    update public.advance_paybacks set voided_at = now(), voided_by = v_admin, void_reason = nullif(btrim(left(p_reason, 300)), '') where id = v_b.id;
    perform private.refresh_advance_stubs(v_b.employee_id);
  end if;
  return public.admin_advances(v_b.employee_id);
end;
$$;

-- stop taking it back: what is left is no longer owed (for a mistake, or if you let them keep it)
create or replace function public.admin_cancel_advance(p_advance uuid, p_reason text)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin(); v_a public.employee_advances;
begin
  select * into v_a from public.employee_advances where id = p_advance for update;
  if v_a.id is null then raise exception 'Advance not found' using errcode = 'P0002'; end if;
  if v_a.cancelled_at is null then
    perform set_config('app.audit_action', 'admin_cancel_advance', true);
    update public.employee_advances set cancelled_left = private.advance_left(v_a.id), cancelled_at = now(), cancelled_by = v_admin,
           cancel_reason = nullif(btrim(left(p_reason, 300)), '')
     where id = v_a.id;
    perform private.refresh_advance_stubs(v_a.employee_id);
  end if;
  return public.admin_advances(v_a.employee_id);
end;
$$;

-- Earnings & payments: my advances (a cancelled one with nothing paid back was a mistake and isn't shown)
create or replace function public.my_advances()
returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare v_me uuid := private.require_member();
begin
  return jsonb_build_object(
    'advances', coalesce((select jsonb_agg(private.advance_json(a.id, false) order by a.given_on desc, a.created_at desc)
                            from public.employee_advances a
                           where a.employee_id = v_me
                             and (a.cancelled_at is null or a.amount - coalesce(a.cancelled_left, 0) > 0)), '[]'::jsonb),
    'left', coalesce((select sum(private.advance_left(a.id)) from public.employee_advances a where a.employee_id = v_me), 0));
end;
$$;

-- the part of a payment kept to pay back an advance
create or replace function private.record_advance_payment(p_report uuid, p_amount numeric, p_paid_on date, p_advance uuid, p_admin uuid)
returns void
language plpgsql volatile security definer set search_path = ''
as $$
declare v_rep public.reports; v_given date; v_out numeric;
begin
  select * into v_rep from public.reports where id = p_report for update;
  v_out := coalesce(v_rep.approved_amount, v_rep.snapshot_estimated_amount, 0) - v_rep.amount_paid;
  if round(p_amount, 2) <= 0 or round(p_amount, 2) > round(v_out, 2) then return; end if;
  select given_on into v_given from public.employee_advances where id = p_advance;
  perform set_config('app.audit_action', 'admin_record_payment', true);
  insert into public.payments (report_id, employee_id, amount, paid_on, method, reference, note, request_id, created_by, advance_id)
  values (v_rep.id, v_rep.employee_id, round(p_amount, 2), p_paid_on, 'Advance repayment', null,
          'Kept from this pay to pay back the advance of ' || to_char(v_given, 'Mon FMDD, YYYY'), gen_random_uuid(), p_admin, p_advance);
  perform private.recompute_report_payment(v_rep.id);
end;
$$;

-- Mark as paid: the same as before, except that the advance paid back from these hours is kept (recorded as
-- "Advance repayment"), and only the rest is recorded as paid with the method and reference you chose.
create or replace function public.admin_mark_submission_paid(p_submission_id uuid, p_paid_on date, p_method text, p_reference text, p_note text, p_request_id uuid)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_cs    public.company_settings := private.settings();
  v_sub   public.hour_submissions;
  v_rep   public.reports;
  v_due   numeric;
  v_paid  numeric := 0;
  v_kept  numeric := 0;
  v_ids   uuid[];
  v_amts  numeric[];
  v_take  numeric;
  i       int;
begin
  if p_request_id is null then raise exception 'Missing request id' using errcode = '22023'; end if;
  select * into v_sub from public.hour_submissions where id = p_submission_id for update;
  if not found then raise exception 'Submitted hours not found' using errcode = 'P0002'; end if;
  if v_sub.paid_request_id = p_request_id then
    return to_jsonb(v_sub) || jsonb_build_object('repeated_request', true);
  end if;
  if v_sub.status = 'paid' then raise exception 'These hours are already marked as paid.' using errcode = 'P0001'; end if;
  if p_paid_on is null or p_paid_on > (now() at time zone v_cs.time_zone)::date then
    raise exception 'Enter the actual payment date (not in the future)' using errcode = '22023';
  end if;

  -- the advance paid back from these hours (the plan, worked out before anything is approved or paid)
  select array_agg((x ->> 'advance_id')::uuid), array_agg((x ->> 'amount')::numeric) into v_ids, v_amts
    from jsonb_array_elements(private.submission_advance_lines(v_sub.id)) x;

  for v_rep in select * from public.reports where submission_id = v_sub.id order by submitted_at for update loop
    if v_rep.status = 'returned' then
      raise exception 'Some of these hours were returned for review. They must be resubmitted before they can be paid.' using errcode = 'P0001';
    end if;
    if v_rep.status in ('submitted', 'under_review') then
      perform public.admin_review_report(v_rep.id, 'approve', p_note, null);
    end if;
    select * into v_rep from public.reports where id = v_rep.id;
    v_due := round(coalesce(v_rep.approved_amount, v_rep.snapshot_estimated_amount, 0) - v_rep.amount_paid, 2);
    if v_due > 0 then
      if v_ids is not null then
        for i in 1 .. array_length(v_ids, 1) loop
          exit when v_due <= 0;
          v_take := least(round(v_amts[i], 2), v_due);
          if v_take > 0 then
            perform private.record_advance_payment(v_rep.id, v_take, p_paid_on, v_ids[i], v_admin);
            v_amts[i] := v_amts[i] - v_take; v_due := v_due - v_take; v_kept := v_kept + v_take;
          end if;
        end loop;
      end if;
      if v_due > 0 then
        perform public.admin_record_payment(v_rep.id, v_due, p_paid_on, p_method, p_reference, p_note, gen_random_uuid());
        v_paid := v_paid + v_due;
      end if;
    else
      perform private.recompute_report_payment(v_rep.id);
    end if;
  end loop;

  perform set_config('app.audit_action', 'admin_mark_submission_paid', true);
  update public.hour_submissions
     set status = 'paid', paid_at = now(), paid_by = v_admin, paid_on = p_paid_on,
         payment_method = nullif(btrim(p_method), ''), payment_reference = nullif(btrim(p_reference), ''),
         amount_paid = (select coalesce(sum(r.amount_paid), 0) from public.reports r where r.submission_id = v_sub.id),
         paid_request_id = p_request_id
   where id = v_sub.id
  returning * into v_sub;
  if v_kept > 0 or exists (select 1 from public.employee_advances a where a.employee_id = v_sub.employee_id) then
    perform private.refresh_advance_stubs(v_sub.employee_id, v_sub.id);
  end if;
  return to_jsonb(v_sub) || jsonb_build_object('paid_now', v_paid, 'advance_kept', v_kept);
end;
$$;

-- ---------------------------------------------------------------------
-- 2. Planned suspension or deactivation, and a day to get access back
-- ---------------------------------------------------------------------
alter table public.employee_access add column if not exists change_status public.account_status;
alter table public.employee_access add column if not exists change_last_day date;
alter table public.employee_access add column if not exists change_at timestamptz;          -- the moment access ends (midnight after the last day)
alter table public.employee_access add column if not exists change_reason text;
alter table public.employee_access add column if not exists change_by uuid;
alter table public.employee_access add column if not exists change_set_at timestamptz;
alter table public.employee_access add column if not exists resume_on date;                 -- a suspension ends: access again from this day
alter table public.employee_access add column if not exists resume_at timestamptz;
alter table public.employee_access add column if not exists resume_by uuid;
alter table public.employee_access drop constraint if exists employee_access_change_ck;
alter table public.employee_access add constraint employee_access_change_ck
  check ((change_status is null or change_status in ('suspended', 'disabled')) and (change_reason is null or length(change_reason) <= 300));

-- signed in, with access right now (access also ends the moment a planned change is due, even before it is applied)
create or replace function private.current_employee_id()
returns uuid
language sql stable security definer set search_path = ''
as $$
  select g.employee_id
  from public.employee_google_accounts g
  join public.employee_access a on a.employee_id = g.employee_id
  where g.auth_user_id = auth.uid()
    and g.revoked_at is null
    and a.status = 'active'
    and (a.change_at is null or a.change_at > now())
    and private.session_is_live()
  limit 1;
$$;
create or replace function private.is_admin()
returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1
    from public.employee_google_accounts g
    join public.employee_access a on a.employee_id = g.employee_id
    where g.auth_user_id = auth.uid()
      and g.revoked_at is null
      and a.status = 'active'
      and a.role = 'admin'
      and (a.change_at is null or a.change_at > now())
      and private.session_is_live()
  );
$$;

-- the same as before; a change made now also replaces any planned change and return day
create or replace function public.admin_set_status(p_employee_id uuid, p_status public.account_status, p_reason text default null)
returns void
language plpgsql security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  if p_employee_id = v_admin then
    raise exception 'You cannot change your own status' using errcode = '42501';
  end if;
  if p_status is null then
    raise exception 'Status is required' using errcode = '22023';
  end if;
  perform set_config('app.audit_action', 'admin_set_status', true);
  update public.employee_access
     set status = p_status,
         status_reason = nullif(btrim(p_reason), ''),
         status_changed_at = now(),
         status_changed_by = v_admin,
         change_status = null, change_last_day = null, change_at = null, change_reason = null, change_by = null, change_set_at = null,
         resume_on = null, resume_at = null, resume_by = null
   where employee_id = p_employee_id;
  if not found then
    raise exception 'Employee not found' using errcode = 'P0002';
  end if;
end;
$$;

-- planned changes that are due (every minute, and whenever the Employees page opens)
create or replace function private.apply_access_changes()
returns integer
language plpgsql volatile security definer set search_path = ''
as $$
declare
  r    record;
  n    int := 0;
  v_nm text;
  v_on boolean;
begin
  for r in select * from public.employee_access where change_at is not null and change_at <= now() for update skip locked loop
    perform set_config('app.audit_action', 'planned_status_change', true);
    update public.employee_access
       set status = r.change_status, status_reason = r.change_reason, status_changed_at = now(), status_changed_by = r.change_by,
           change_status = null, change_last_day = null, change_at = null, change_reason = null, change_by = null, change_set_at = null,
           resume_on = case when r.change_status = 'suspended' then r.resume_on end,
           resume_at = case when r.change_status = 'suspended' then r.resume_at end,
           resume_by = case when r.change_status = 'suspended' then r.resume_by end
     where employee_id = r.employee_id;
    select coalesce(nullif(btrim(e.display_name), ''), e.full_name) into v_nm from public.employees e where e.id = r.employee_id;
    v_on := exists (select 1 from public.shifts s where s.employee_id = r.employee_id and s.clock_out_at is null);
    perform private.add_notification('request', r.employee_id,
      case when r.change_status = 'suspended' then v_nm || ' is suspended now' else v_nm || ' no longer has access' end,
      'As you planned: access ended after ' || to_char(r.change_last_day, 'Dy, Mon FMDD') || '.'
        || case when r.change_status = 'suspended' and r.resume_on is not null then ' Access comes back on ' || to_char(r.resume_on, 'Dy, Mon FMDD') || '.' else '' end
        || case when v_on then ' They were still on the clock: clock them out from your dashboard.' else '' end,
      'admin/employees', jsonb_build_object('employee', r.employee_id));
    n := n + 1;
  end loop;
  for r in select * from public.employee_access where resume_at is not null and resume_at <= now() and change_at is null for update skip locked loop
    perform set_config('app.audit_action', 'planned_status_change', true);
    update public.employee_access
       set status = 'active', status_reason = null, status_changed_at = now(), status_changed_by = coalesce(r.resume_by, status_changed_by),
           resume_on = null, resume_at = null, resume_by = null
     where employee_id = r.employee_id;
    if r.status <> 'active' then
      select coalesce(nullif(btrim(e.display_name), ''), e.full_name) into v_nm from public.employees e where e.id = r.employee_id;
      perform private.add_notification('request', r.employee_id, v_nm || ' has access again',
        'As you planned: access came back on ' || to_char(r.resume_on, 'Dy, Mon FMDD') || '.', 'admin/employees', jsonb_build_object('employee', r.employee_id));
    end if;
    n := n + 1;
  end loop;
  return n;
end;
$$;

-- Suspend, Deactivate or Reactivate, now or on a day.
--   suspended / disabled: p_last_day = the last day they have access (empty = now). p_back_on: a suspension ends that day.
--   active: p_back_on = the day they get access again (empty = now).
create or replace function public.admin_plan_status(p_employee_id uuid, p_status public.account_status, p_last_day date, p_back_on date, p_reason text)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_tz    text := (private.settings()).time_zone;
  v_today date := private.local_date(now());
  v_acc   public.employee_access;
  v_why   text := nullif(btrim(left(p_reason, 300)), '');
begin
  if p_employee_id = v_admin then raise exception 'You cannot change your own status' using errcode = '42501'; end if;
  if p_status is null then raise exception 'Status is required' using errcode = '22023'; end if;
  perform private.apply_access_changes();
  select * into v_acc from public.employee_access where employee_id = p_employee_id for update;
  if v_acc.employee_id is null then raise exception 'Employee not found' using errcode = 'P0002'; end if;
  perform set_config('app.audit_action', 'admin_set_status', true);
  if p_status = 'active' then
    if p_back_on is null or p_back_on <= v_today then
      perform public.admin_set_status(p_employee_id, 'active', null);
    else
      if v_acc.status = 'active' then raise exception 'They have access now.' using errcode = 'P0001'; end if;
      if p_back_on > v_today + 730 then raise exception 'Choose a day within the next two years.' using errcode = '22023'; end if;
      update public.employee_access set resume_on = p_back_on, resume_at = (p_back_on::timestamp at time zone v_tz), resume_by = v_admin
       where employee_id = p_employee_id;
    end if;
  else
    if p_back_on is not null and p_status <> 'suspended' then raise exception 'Only a suspension can have a day they come back.' using errcode = '22023'; end if;
    if p_back_on is not null and p_back_on <= coalesce(p_last_day + 1, v_today) then
      raise exception 'The day they come back must be after the suspension starts.' using errcode = '22023';
    end if;
    if p_back_on is not null and p_back_on > v_today + 730 then raise exception 'Choose a day within the next two years.' using errcode = '22023'; end if;
    if p_last_day is null then
      perform public.admin_set_status(p_employee_id, p_status, v_why);
      if p_back_on is not null then
        update public.employee_access set resume_on = p_back_on, resume_at = (p_back_on::timestamp at time zone v_tz), resume_by = v_admin
         where employee_id = p_employee_id;
      end if;
    else
      if p_last_day < v_today then raise exception 'Choose today or a later day.' using errcode = '22023'; end if;
      if p_last_day > v_today + 730 then raise exception 'Choose a day within the next two years.' using errcode = '22023'; end if;
      if v_acc.status <> 'active' then raise exception 'They don’t have access now, so there is nothing to end.' using errcode = 'P0001'; end if;
      update public.employee_access
         set change_status = p_status, change_last_day = p_last_day, change_at = ((p_last_day + 1)::timestamp at time zone v_tz),
             change_reason = v_why, change_by = v_admin, change_set_at = now(),
             resume_on = case when p_status = 'suspended' then p_back_on end,
             resume_at = case when p_status = 'suspended' and p_back_on is not null then (p_back_on::timestamp at time zone v_tz) end,
             resume_by = case when p_status = 'suspended' and p_back_on is not null then v_admin end
       where employee_id = p_employee_id;
    end if;
  end if;
  return public.admin_access_plans();
end;
$$;

-- cancel a planned change, or the day a suspended person gets access back (they then stay suspended until reactivated)
create or replace function public.admin_cancel_status_plan(p_employee_id uuid)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  perform private.apply_access_changes();
  perform set_config('app.audit_action', 'admin_set_status', true);
  update public.employee_access
     set change_status = null, change_last_day = null, change_at = null, change_reason = null, change_by = null, change_set_at = null,
         resume_on = null, resume_at = null, resume_by = null
   where employee_id = p_employee_id;
  if not found then raise exception 'Employee not found' using errcode = 'P0002'; end if;
  return public.admin_access_plans();
end;
$$;

-- Employees page: everyone with a planned change or a return day
create or replace function public.admin_access_plans()
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare v_admin uuid := private.require_admin();
begin
  perform private.apply_access_changes();
  return coalesce((select jsonb_agg(jsonb_build_object('employee_id', a.employee_id, 'status', a.status, 'change_status', a.change_status,
                           'last_day', a.change_last_day, 'change_reason', a.change_reason, 'back_on', a.resume_on))
                     from public.employee_access a where a.change_at is not null or a.resume_at is not null), '[]'::jsonb);
end;
$$;

do $$
begin
  perform cron.unschedule(jobid) from cron.job where jobname = 'shiftora-access-plans';
  perform cron.schedule('shiftora-access-plans', '* * * * *', 'select private.apply_access_changes();');
exception when others then
  raise notice 'Planned access changes could not be scheduled (%). They still apply when the Employees page opens.', sqlerrm;
end $$;

-- ---------------------------------------------------------------------
-- 3. Employee ID numbers
-- ---------------------------------------------------------------------
alter table public.company_settings add column if not exists employee_id_start bigint;
alter table public.company_settings drop constraint if exists company_settings_id_start_ck;
alter table public.company_settings add constraint company_settings_id_start_ck check (employee_id_start is null or employee_id_start between 1 and 99999999);

-- Everyone gets a new number in the order of the list (by their number now): start 153755 gives 1537551, 1537552 …
-- New employees continue after the last one. Pay stubs already made keep the number printed on them.
create or replace function public.admin_set_employee_id_start(p_start bigint)
returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
  v_ids   uuid[];
  v_nums  int[];
  v_max   bigint;
  v_seq   text := pg_catalog.pg_get_serial_sequence('public.employees', 'employee_number');
begin
  if p_start is not null and (p_start < 1 or p_start > 99999999) then
    raise exception 'Choose a number from 1 to 99999999.' using errcode = '22023';
  end if;
  perform set_config('app.audit_action', 'admin_set_employee_id_start', true);
  update public.company_settings set employee_id_start = p_start where id;
  if p_start is null then return jsonb_build_object('renumbered', 0); end if;
  select array_agg(x.id order by x.rn), array_agg(x.num order by x.rn) into v_ids, v_nums
    from (select e.id, row_number() over (order by e.employee_number, e.created_at, e.id) as rn,
                 (p_start * 10 + row_number() over (order by e.employee_number, e.created_at, e.id))::int as num
            from public.employees e) x;
  if v_ids is null then return jsonb_build_object('renumbered', 0, 'first', p_start * 10 + 1, 'next', p_start * 10 + 1); end if;
  v_max := v_nums[array_length(v_nums, 1)];
  -- numbers that someone else has now move out of the way first, so no number is ever used twice
  if exists (select 1 from unnest(v_ids, v_nums) n(id, num) join public.employees e on e.employee_number = n.num and e.id <> n.id) then
    update public.employees e set employee_number = -n.num from unnest(v_ids, v_nums) n(id, num) where n.id = e.id and e.employee_number <> n.num;
  end if;
  update public.employees e set employee_number = n.num from unnest(v_ids, v_nums) n(id, num) where n.id = e.id and e.employee_number is distinct from n.num;
  perform pg_catalog.setval(v_seq::regclass, v_max);
  return jsonb_build_object('renumbered', array_length(v_ids, 1), 'first', p_start * 10 + 1, 'next', v_max + 1);
end;
$$;

-- ---------------------------------------------------------------------
-- who may run what
-- ---------------------------------------------------------------------
revoke all on function private.advance_left(uuid), private.other_deductions(uuid, numeric), private.advance_plan(uuid),
  private.submission_advance_lines(uuid), private.make_auto_paystub(uuid, uuid), private.auto_paystub(uuid),
  private.refresh_advance_stubs(uuid, uuid), private.advance_json(uuid, boolean), private.record_advance_payment(uuid, numeric, date, uuid, uuid),
  private.apply_access_changes(), private.backup_tables() from public, anon, authenticated;
revoke all on function public.admin_advances(uuid), public.admin_advances_due(), public.admin_add_advance(uuid, numeric, date, numeric, text, uuid),
  public.admin_change_advance(uuid, numeric, numeric, text), public.admin_advance_payback(uuid, numeric, date, text, uuid),
  public.admin_undo_advance_payback(uuid, text), public.admin_cancel_advance(uuid, text), public.my_advances(),
  public.admin_mark_submission_paid(uuid, date, text, text, text, uuid), public.admin_set_status(uuid, public.account_status, text),
  public.admin_plan_status(uuid, public.account_status, date, date, text), public.admin_cancel_status_plan(uuid), public.admin_access_plans(),
  public.admin_set_employee_id_start(bigint) from public, anon;
grant execute on function public.admin_advances(uuid), public.admin_advances_due(), public.admin_add_advance(uuid, numeric, date, numeric, text, uuid),
  public.admin_change_advance(uuid, numeric, numeric, text), public.admin_advance_payback(uuid, numeric, date, text, uuid),
  public.admin_undo_advance_payback(uuid, text), public.admin_cancel_advance(uuid, text), public.my_advances(),
  public.admin_mark_submission_paid(uuid, date, text, text, text, uuid), public.admin_set_status(uuid, public.account_status, text),
  public.admin_plan_status(uuid, public.account_status, date, date, text), public.admin_cancel_status_plan(uuid), public.admin_access_plans(),
  public.admin_set_employee_id_start(bigint) to authenticated;

commit;

notify pgrst, 'reload schema';
