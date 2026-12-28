-- Calendia: reminder preferences and explicit recipient account for push delivery.
-- Safe to apply after review: current remote tables contain no notification or reminder rows.
begin;

alter table public.notification_preferences
  add column if not exists reminder_4_days_enabled boolean not null default true,
  add column if not exists reminder_1_day_enabled boolean not null default true;

alter table public.appointment_reminders
  add column if not exists recipient_user_id uuid references auth.users (id) on delete cascade;

update public.appointment_reminders
set recipient_user_id = owner_user_id
where recipient_kind = 'account'
  and recipient_user_id is null;

alter table public.appointment_reminders
  add constraint appointment_reminders_recipient_user_consistency
  check (
    (recipient_kind = 'account' and recipient_user_id = owner_user_id and family_member_id is null)
    or
    (recipient_kind = 'family' and recipient_user_id is not null and family_member_id is not null)
  );

create index if not exists appointment_reminders_recipient_due_idx
  on public.appointment_reminders (recipient_user_id, scheduled_for)
  where status = 'pending';

comment on column public.notification_preferences.reminder_4_days_enabled
  is 'Whether this account consents to a push reminder four days before appointments.';
comment on column public.notification_preferences.reminder_1_day_enabled
  is 'Whether this account consents to a push reminder one day before appointments.';
comment on column public.appointment_reminders.recipient_user_id
  is 'Authenticated account that owns the push subscription receiving this reminder.';

commit;
