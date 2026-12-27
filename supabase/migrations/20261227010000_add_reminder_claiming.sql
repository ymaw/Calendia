-- Calendia: atomic, retryable claiming for the Web Push delivery worker.
-- Repository-only migration. Do not apply to Supabase remote without explicit approval.
begin;

alter table public.appointment_reminders
  add column if not exists processing_started_at timestamptz;

create index if not exists appointment_reminders_processing_stale_idx
  on public.appointment_reminders (processing_started_at)
  where status = 'processing';

create or replace function public.claim_due_appointment_reminders()
returns setof public.appointment_reminders
language sql
security definer
set search_path = ''
as $function$
  with candidates as (
    select r.id
      from public.appointment_reminders r
     where (
       (r.status = 'pending' and r.scheduled_for <= pg_catalog.now())
       or
       (r.status = 'processing'
        and r.processing_started_at < pg_catalog.now() - interval '10 minutes')
     )
     order by r.scheduled_for, r.id
     for update skip locked
     limit 500
  )
  update public.appointment_reminders r
     set status = 'processing',
         processing_started_at = pg_catalog.now(),
         attempt_count = r.attempt_count + 1,
         last_error_code = null
    from candidates c
   where r.id = c.id
  returning r.*;
$function$;

revoke all on function public.claim_due_appointment_reminders()
  from public, anon, authenticated;
grant execute on function public.claim_due_appointment_reminders()
  to service_role;

comment on function public.claim_due_appointment_reminders() is
  'Atomically claims due reminder rows with SKIP LOCKED. Service-role only; stale processing rows are reclaimed after ten minutes.';

commit;
