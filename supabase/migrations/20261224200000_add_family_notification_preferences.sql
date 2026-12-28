-- Calendia: independent consent and reminder preferences for each delegated family recipient.
-- Repository-only migration. Do not apply to Supabase remote without explicit approval.
begin;

create table public.family_notification_preferences (
  id uuid primary key default gen_random_uuid(),
  owner_user_id uuid not null references auth.users (id) on delete cascade,
  family_member_id uuid not null,
  recipient_user_id uuid not null references auth.users (id) on delete cascade,
  push_enabled boolean not null default false,
  reminder_advance_enabled boolean not null default true,
  reminder_advance_days smallint not null default 5
    check (reminder_advance_days between 1 and 30),
  reminder_1_day_enabled boolean not null default true,
  created_at timestamptz not null default pg_catalog.now(),
  updated_at timestamptz not null default pg_catalog.now(),
  constraint family_notification_preferences_not_self
    check (owner_user_id <> recipient_user_id),
  constraint family_notification_preferences_family_owner_fkey
    foreign key (owner_user_id, family_member_id)
    references public.family_members (owner_user_id, id)
    on delete cascade,
  constraint family_notification_preferences_recipient_unique
    unique (owner_user_id, family_member_id, recipient_user_id)
);

create index family_notification_preferences_recipient_idx
  on public.family_notification_preferences (recipient_user_id, push_enabled);

create trigger family_notification_preferences_set_updated_at
  before update on public.family_notification_preferences
  for each row execute function private.set_updated_at();

alter table public.family_notification_preferences enable row level security;

revoke all on public.family_notification_preferences from public, anon, authenticated;

grant select on public.family_notification_preferences to authenticated;
grant insert (
  owner_user_id, family_member_id, recipient_user_id,
  push_enabled, reminder_advance_enabled, reminder_advance_days,
  reminder_1_day_enabled
) on public.family_notification_preferences to authenticated;
grant update (
  push_enabled, reminder_advance_enabled, reminder_advance_days,
  reminder_1_day_enabled
) on public.family_notification_preferences to authenticated;

create policy family_notification_preferences_select_recipient
  on public.family_notification_preferences for select to authenticated
  using (
    recipient_user_id = (select auth.uid())
    and private.has_family_permission(owner_user_id, family_member_id, 'view')
  );

create policy family_notification_preferences_insert_recipient
  on public.family_notification_preferences for insert to authenticated
  with check (
    recipient_user_id = (select auth.uid())
    and private.has_family_permission(owner_user_id, family_member_id, 'view')
  );

create policy family_notification_preferences_update_recipient
  on public.family_notification_preferences for update to authenticated
  using (
    recipient_user_id = (select auth.uid())
    and private.has_family_permission(owner_user_id, family_member_id, 'view')
  )
  with check (
    recipient_user_id = (select auth.uid())
    and private.has_family_permission(owner_user_id, family_member_id, 'view')
  );

comment on table public.family_notification_preferences is
  'Explicit, independently revocable push consent and reminder preferences for a delegated family-access relationship. Consent is disabled by default.';
comment on column public.family_notification_preferences.push_enabled is
  'Explicit consent from the delegated recipient; the owner cannot enable this on their behalf.';

commit;
