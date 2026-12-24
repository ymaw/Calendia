-- Calendia: local reminder date and notification grouping per recipient/day.
begin;

alter table public.appointment_reminders
  drop constraint if exists appointment_reminders_reminder_offset_days_check;

alter table public.appointment_reminders
  add constraint appointment_reminders_reminder_offset_days_check
  check (reminder_offset_days between 1 and 30);

alter table public.appointment_reminders
  add column if not exists notification_date date;

update public.appointment_reminders r
set notification_date = (
  (a.starts_at at time zone a.time_zone)::date - r.reminder_offset_days
)
from public.appointments a
where a.id = r.appointment_id
  and a.owner_user_id = r.owner_user_id
  and r.notification_date is null;

alter table public.appointment_reminders
  alter column notification_date set not null;

alter table public.appointment_reminders
  add column if not exists notification_group_key text
  generated always as (
    recipient_user_id::text || ':' || notification_date::text
  ) stored;

create index if not exists appointment_reminders_recipient_group_idx
  on public.appointment_reminders (notification_group_key, scheduled_for)
  where status in ('pending', 'processing');

comment on column public.appointment_reminders.notification_date
  is 'Local calendar date on which this reminder is due, calculated from the scheduled appointment date minus reminder_offset_days in the appointment time zone.';
comment on column public.appointment_reminders.notification_group_key
  is 'Stable grouping key for one push per recipient account and local notification date. The sender must aggregate all due appointment reminders with the same key into one notification and mark the group atomically.';

commit;