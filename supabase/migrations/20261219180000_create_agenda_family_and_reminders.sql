-- Calendia: datos base de agenda, perfiles familiares y preferencias.
-- Esta migración se incorpora al repositorio; no se aplica a Supabase remoto.
begin;

create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

create or replace function private.set_updated_at()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.updated_at = pg_catalog.now();
  return new;
end;
$$;

revoke all on function private.set_updated_at() from public, anon, authenticated;

create or replace function private.set_appointment_updated_at()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.updated_at = pg_catalog.now();
  new.version = old.version + 1;
  return new;
end;
$$;

revoke all on function private.set_appointment_updated_at() from public, anon, authenticated;

create table public.family_members (
  id uuid primary key default gen_random_uuid(),
  owner_user_id uuid not null default auth.uid()
    references auth.users (id) on delete cascade,
  display_name text not null
    check (char_length(btrim(display_name)) between 1 and 100),
  relationship_label text
    check (relationship_label is null or char_length(relationship_label) <= 40),
  is_active boolean not null default true,
  created_at timestamptz not null default pg_catalog.now(),
  updated_at timestamptz not null default pg_catalog.now(),
  constraint family_members_owner_id_id_key unique (owner_user_id, id)
);

create table public.appointments (
  id uuid primary key default gen_random_uuid(),
  owner_user_id uuid not null default auth.uid()
    references auth.users (id) on delete cascade,
  family_member_id uuid,
  title text not null
    check (char_length(btrim(title)) between 1 and 120),
  category text
    check (category is null or char_length(category) <= 80),
  starts_at timestamptz not null,
  time_zone text not null default 'America/Argentina/Buenos_Aires'
    check (char_length(time_zone) between 1 and 64),
  location text
    check (location is null or char_length(location) <= 240),
  notes text
    check (notes is null or char_length(notes) <= 4000),
  status text not null default 'scheduled'
    check (status in ('scheduled', 'cancelled', 'completed')),
  version integer not null default 1 check (version > 0),
  cancelled_at timestamptz,
  created_at timestamptz not null default pg_catalog.now(),
  updated_at timestamptz not null default pg_catalog.now(),
  constraint appointments_owner_id_id_key unique (owner_user_id, id),
  constraint appointments_owner_id_family_key unique (owner_user_id, id, family_member_id),
  constraint appointments_family_member_owner_fkey
    foreign key (owner_user_id, family_member_id)
    references public.family_members (owner_user_id, id)
    on delete restrict,
  constraint appointments_cancelled_at_consistency
    check ((status = 'cancelled') = (cancelled_at is not null))
);

create table public.notification_preferences (
  id uuid primary key default gen_random_uuid(),
  owner_user_id uuid not null default auth.uid()
    references auth.users (id) on delete cascade,
  family_member_id uuid,
  push_enabled boolean not null default false,
  created_at timestamptz not null default pg_catalog.now(),
  updated_at timestamptz not null default pg_catalog.now(),
  constraint notification_preferences_family_owner_fkey
    foreign key (owner_user_id, family_member_id)
    references public.family_members (owner_user_id, id)
    on delete cascade
);

create unique index notification_preferences_account_unique
  on public.notification_preferences (owner_user_id)
  where family_member_id is null;

create unique index notification_preferences_family_unique
  on public.notification_preferences (owner_user_id, family_member_id)
  where family_member_id is not null;

create table public.push_subscriptions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid()
    references auth.users (id) on delete cascade,
  endpoint text not null
    check (char_length(endpoint) between 1 and 2048),
  p256dh_key text not null
    check (char_length(p256dh_key) between 1 and 256),
  auth_key text not null
    check (char_length(auth_key) between 1 and 256),
  expiration_time timestamptz,
  created_at timestamptz not null default pg_catalog.now(),
  updated_at timestamptz not null default pg_catalog.now(),
  constraint push_subscriptions_endpoint_key unique (endpoint)
);

create table public.appointment_reminders (
  id uuid primary key default gen_random_uuid(),
  owner_user_id uuid not null
    references auth.users (id) on delete cascade,
  appointment_id uuid not null,
  appointment_version integer not null check (appointment_version > 0),
  reminder_offset_days smallint not null
    check (reminder_offset_days in (1, 4)),
  recipient_kind text not null
    check (recipient_kind in ('account', 'family')),
  family_member_id uuid,
  scheduled_for timestamptz not null,
  status text not null default 'pending'
    check (status in ('pending', 'processing', 'sent', 'cancelled', 'skipped', 'failed')),
  attempt_count integer not null default 0 check (attempt_count >= 0),
  last_error_code text
    check (last_error_code is null or char_length(last_error_code) <= 80),
  idempotency_key text not null unique
    check (char_length(idempotency_key) between 1 and 200),
  sent_at timestamptz,
  created_at timestamptz not null default pg_catalog.now(),
  constraint appointment_reminders_appointment_owner_fkey
    foreign key (owner_user_id, appointment_id)
    references public.appointments (owner_user_id, id)
    on delete cascade,
  constraint appointment_reminders_appointment_family_fkey
    foreign key (owner_user_id, appointment_id, family_member_id)
    references public.appointments (owner_user_id, id, family_member_id)
    on delete cascade,
  constraint appointment_reminders_family_owner_fkey
    foreign key (owner_user_id, family_member_id)
    references public.family_members (owner_user_id, id)
    on delete cascade,
  constraint appointment_reminders_recipient_consistency
    check (
      (recipient_kind = 'account' and family_member_id is null)
      or (recipient_kind = 'family' and family_member_id is not null)
    )
);

create index family_members_owner_active_idx
  on public.family_members (owner_user_id, is_active, display_name);

create index appointments_owner_start_idx
  on public.appointments (owner_user_id, starts_at);

create index appointments_owner_status_start_idx
  on public.appointments (owner_user_id, status, starts_at);

create index notification_preferences_owner_idx
  on public.notification_preferences (owner_user_id);

create index push_subscriptions_user_idx
  on public.push_subscriptions (user_id);

create index appointment_reminders_due_idx
  on public.appointment_reminders (scheduled_for)
  where status = 'pending';

create index appointment_reminders_appointment_idx
  on public.appointment_reminders (owner_user_id, appointment_id, appointment_version);

create unique index appointment_reminders_schedule_unique
  on public.appointment_reminders (
    owner_user_id,
    appointment_id,
    appointment_version,
    reminder_offset_days,
    recipient_kind,
    (coalesce(family_member_id, '00000000-0000-0000-0000-000000000000'::uuid))
  );

create trigger family_members_set_updated_at
  before update on public.family_members
  for each row execute function private.set_updated_at();

create trigger appointments_set_updated_at
  before update on public.appointments
  for each row execute function private.set_appointment_updated_at();

create trigger notification_preferences_set_updated_at
  before update on public.notification_preferences
  for each row execute function private.set_updated_at();

create trigger push_subscriptions_set_updated_at
  before update on public.push_subscriptions
  for each row execute function private.set_updated_at();

alter table public.family_members enable row level security;
alter table public.appointments enable row level security;
alter table public.notification_preferences enable row level security;
alter table public.push_subscriptions enable row level security;
alter table public.appointment_reminders enable row level security;

create policy family_members_select_own
  on public.family_members for select to authenticated
  using ((select auth.uid()) = owner_user_id);

create policy family_members_insert_own
  on public.family_members for insert to authenticated
  with check ((select auth.uid()) = owner_user_id);

create policy family_members_update_own
  on public.family_members for update to authenticated
  using ((select auth.uid()) = owner_user_id)
  with check ((select auth.uid()) = owner_user_id);

create policy family_members_delete_own
  on public.family_members for delete to authenticated
  using ((select auth.uid()) = owner_user_id);

create policy appointments_select_own
  on public.appointments for select to authenticated
  using ((select auth.uid()) = owner_user_id);

create policy appointments_insert_own
  on public.appointments for insert to authenticated
  with check ((select auth.uid()) = owner_user_id);

create policy appointments_update_own
  on public.appointments for update to authenticated
  using ((select auth.uid()) = owner_user_id)
  with check ((select auth.uid()) = owner_user_id);

create policy appointments_delete_own
  on public.appointments for delete to authenticated
  using ((select auth.uid()) = owner_user_id);

create policy notification_preferences_select_own
  on public.notification_preferences for select to authenticated
  using ((select auth.uid()) = owner_user_id);

create policy notification_preferences_insert_own
  on public.notification_preferences for insert to authenticated
  with check ((select auth.uid()) = owner_user_id);

create policy notification_preferences_update_own
  on public.notification_preferences for update to authenticated
  using ((select auth.uid()) = owner_user_id)
  with check ((select auth.uid()) = owner_user_id);

create policy notification_preferences_delete_own
  on public.notification_preferences for delete to authenticated
  using ((select auth.uid()) = owner_user_id);

create policy push_subscriptions_select_own
  on public.push_subscriptions for select to authenticated
  using ((select auth.uid()) = user_id);

create policy push_subscriptions_insert_own
  on public.push_subscriptions for insert to authenticated
  with check ((select auth.uid()) = user_id);

create policy push_subscriptions_update_own
  on public.push_subscriptions for update to authenticated
  using ((select auth.uid()) = user_id)
  with check ((select auth.uid()) = user_id);

create policy push_subscriptions_delete_own
  on public.push_subscriptions for delete to authenticated
  using ((select auth.uid()) = user_id);

-- Las tablas de la cola son exclusivas del proceso servidor.
-- No se concede acceso a anon/authenticated ni se crea una política cliente.
revoke all on public.appointment_reminders from public, anon, authenticated;
grant all on public.appointment_reminders to service_role;

revoke all on public.family_members, public.appointments,
  public.notification_preferences, public.push_subscriptions
  from public, anon, authenticated;

grant select, insert, update, delete
  on public.family_members, public.appointments,
     public.notification_preferences, public.push_subscriptions
  to authenticated;

commit;
