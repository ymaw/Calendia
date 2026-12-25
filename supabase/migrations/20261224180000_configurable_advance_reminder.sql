-- Calendia: configurable advance reminder with a five-day default.
begin;

do $$
begin
  if exists (
    select 1
    from information_schema.columns
    where table_schema = 'public'
      and table_name = 'notification_preferences'
      and column_name = 'reminder_4_days_enabled'
  ) and not exists (
    select 1
    from information_schema.columns
    where table_schema = 'public'
      and table_name = 'notification_preferences'
      and column_name = 'reminder_advance_enabled'
  ) then
    alter table public.notification_preferences
      rename column reminder_4_days_enabled to reminder_advance_enabled;
  end if;
end
$$;

alter table public.notification_preferences
  add column if not exists reminder_advance_days smallint not null default 5;

do $$
begin
  if not exists (
    select 1
    from pg_constraint
    where conrelid = 'public.notification_preferences'::regclass
      and conname = 'notification_preferences_reminder_advance_days_range'
  ) then
    alter table public.notification_preferences
      add constraint notification_preferences_reminder_advance_days_range
      check (reminder_advance_days between 1 and 30);
  end if;
end
$$;

comment on column public.notification_preferences.reminder_advance_enabled
  is 'Whether this account consents to an advance push reminder before appointments.';
comment on column public.notification_preferences.reminder_advance_days
  is 'Number of days before an appointment for the configurable advance reminder; defaults to five.';

commit;
