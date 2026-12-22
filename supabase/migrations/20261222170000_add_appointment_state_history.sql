-- Calendia: audit trail for appointment status, transport and rescheduling changes.
-- Repository-only migration; do not apply to the remote project without authorization.
begin;

create table public.appointment_state_history (
  id uuid primary key default gen_random_uuid(),
  owner_user_id uuid not null references auth.users (id) on delete cascade,
  appointment_id uuid not null,
  actor_user_id uuid references auth.users (id) on delete set null,
  field text not null check (field in ('status', 'transport_status', 'starts_at')),
  from_value text,
  to_value text,
  created_at timestamptz not null default pg_catalog.now(),
  constraint appointment_state_history_appointment_owner_fkey
    foreign key (owner_user_id, appointment_id)
    references public.appointments (owner_user_id, id)
    on delete cascade
);

create index appointment_state_history_appointment_idx
  on public.appointment_state_history (owner_user_id, appointment_id, created_at desc);

alter table public.appointment_state_history enable row level security;

create policy appointment_state_history_select_own
  on public.appointment_state_history
  for select to authenticated
  using ((select auth.uid()) = owner_user_id);

revoke all on public.appointment_state_history from public, anon, authenticated;
grant select on public.appointment_state_history to authenticated;

create or replace function private.log_appointment_state_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  actor uuid := auth.uid();
begin
  -- System/service updates without a user JWT are not attributed to a person.
  if actor is null then
    return new;
  end if;

  if old.status is distinct from new.status then
    insert into public.appointment_state_history
      (owner_user_id, appointment_id, actor_user_id, field, from_value, to_value)
    values
      (new.owner_user_id, new.id, actor, 'status', old.status, new.status);
  end if;

  if old.transport_status is distinct from new.transport_status then
    insert into public.appointment_state_history
      (owner_user_id, appointment_id, actor_user_id, field, from_value, to_value)
    values
      (new.owner_user_id, new.id, actor, 'transport_status', old.transport_status, new.transport_status);
  end if;

  if old.starts_at is distinct from new.starts_at then
    insert into public.appointment_state_history
      (owner_user_id, appointment_id, actor_user_id, field, from_value, to_value)
    values
      (new.owner_user_id, new.id, actor, 'starts_at', old.starts_at::text, new.starts_at::text);
  end if;

  return new;
end;
$$;

revoke all on function private.log_appointment_state_change() from public, anon, authenticated;

create trigger appointments_log_state_history
  after update on public.appointments
  for each row execute function private.log_appointment_state_change();

commit;
