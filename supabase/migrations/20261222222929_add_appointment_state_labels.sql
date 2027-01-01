-- Calendia: persist the two independent appointment label dimensions.
-- Applied to the Calendia Supabase project as version 20261222222929.
begin;

alter table public.appointments
  add column if not exists transport_status text not null default 'none'
    check (transport_status in ('none', 'requested', 'approved')),
  add column if not exists rescheduled_at timestamptz;

comment on column public.appointments.transport_status is
  'Transport label: none, requested, or approved.';
comment on column public.appointments.rescheduled_at is
  'Timestamp of the latest reschedule; NULL means the appointment has not been rescheduled.';

commit;
