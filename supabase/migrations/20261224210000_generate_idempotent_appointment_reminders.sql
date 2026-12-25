-- Calendia: generate idempotent reminder rows for account owners and explicitly consenting delegates.
-- Repository-only migration. Do not apply to Supabase remote without explicit approval.
begin;

-- A family profile may have several delegated recipients. Include the recipient
-- account in the uniqueness key so each consented account gets its own reminder.
drop index if exists public.appointment_reminders_schedule_unique;
create unique index appointment_reminders_schedule_unique
  on public.appointment_reminders (
    owner_user_id,
    appointment_id,
    appointment_version,
    reminder_offset_days,
    recipient_user_id,
    recipient_kind,
    (coalesce(family_member_id, '00000000-0000-0000-0000-000000000000'::uuid))
  );

-- Efficiently fetch due reminders in their non-mixable recipient/origin groups.
drop index if exists public.appointment_reminders_recipient_group_idx;
create index appointment_reminders_recipient_group_origin_idx
  on public.appointment_reminders (
    recipient_user_id,
    notification_date,
    recipient_kind,
    owner_user_id,
    family_member_id,
    scheduled_for
  )
  where status in ('pending', 'processing');

create or replace function private.rebuild_appointment_reminders(
  p_owner_user_id uuid,
  p_appointment_id uuid
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  appointment_row public.appointments%rowtype;
  local_start timestamp without time zone;
begin
  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_owner_user_id::text || ':' || p_appointment_id::text, 0)
  );

  select a.*
    into appointment_row
    from public.appointments a
   where a.owner_user_id = p_owner_user_id
     and a.id = p_appointment_id;

  if not found then
    return;
  end if;

  -- Cancel any unclaimed or in-flight reminders from an earlier schedule.
  -- The sender must also re-check consent and active access immediately before delivery.
  update public.appointment_reminders r
     set status = 'cancelled',
         last_error_code = 'schedule_rebuilt'
   where r.owner_user_id = appointment_row.owner_user_id
     and r.appointment_id = appointment_row.id
     and r.status in ('pending', 'processing');

  if appointment_row.status <> 'scheduled'
     or appointment_row.starts_at <= pg_catalog.now() then
    return;
  end if;

  local_start := appointment_row.starts_at at time zone appointment_row.time_zone;

  with recipient_preferences as (
    -- The account owner receives reminders for appointments stored in their account.
    select
      p.owner_user_id,
      null::uuid as family_member_id,
      p.owner_user_id as recipient_user_id,
      'account'::text as recipient_kind,
      p.reminder_advance_enabled,
      p.reminder_advance_days,
      p.reminder_1_day_enabled
    from public.notification_preferences p
    where p.owner_user_id = appointment_row.owner_user_id
      and p.family_member_id is null
      and p.push_enabled

    union all

    -- Delegates receive reminders only for the exact profile they can currently view
    -- and only when they explicitly enabled consent for that owner/profile pair.
    select
      fp.owner_user_id,
      fp.family_member_id,
      fp.recipient_user_id,
      'family'::text as recipient_kind,
      fp.reminder_advance_enabled,
      fp.reminder_advance_days,
      fp.reminder_1_day_enabled
    from public.family_notification_preferences fp
    join public.family_members fm
      on fm.owner_user_id = fp.owner_user_id
     and fm.id = fp.family_member_id
     and fm.is_active
    join public.family_access_grants g
      on g.owner_user_id = fp.owner_user_id
     and g.family_member_id = fp.family_member_id
     and g.member_user_id = fp.recipient_user_id
     and g.can_view
     and g.revoked_at is null
    where appointment_row.family_member_id is not null
      and fp.owner_user_id = appointment_row.owner_user_id
      and fp.family_member_id = appointment_row.family_member_id
      and fp.push_enabled
  ),
  reminder_offsets as (
    select distinct
      rp.owner_user_id,
      rp.family_member_id,
      rp.recipient_user_id,
      rp.recipient_kind,
      offsets.offset_days
    from recipient_preferences rp
    cross join lateral (
      select rp.reminder_advance_days as offset_days
      where rp.reminder_advance_enabled
      union
      select 1::smallint
      where rp.reminder_1_day_enabled
    ) offsets
  ),
  due_reminders as (
    select
      ro.owner_user_id,
      ro.family_member_id,
      ro.recipient_user_id,
      ro.recipient_kind,
      ro.offset_days,
      (local_start::date - ro.offset_days) as notification_date,
      (
        (local_start::date - ro.offset_days)::timestamp without time zone
      ) at time zone appointment_row.time_zone as scheduled_for
    from reminder_offsets ro
  )
  insert into public.appointment_reminders as existing (
    owner_user_id,
    appointment_id,
    appointment_version,
    reminder_offset_days,
    recipient_kind,
    family_member_id,
    scheduled_for,
    status,
    attempt_count,
    idempotency_key,
    recipient_user_id,
    notification_date
  )
  select
    due.owner_user_id,
    appointment_row.id,
    appointment_row.version,
    due.offset_days,
    due.recipient_kind,
    due.family_member_id,
    due.scheduled_for,
    'pending',
    0,
    pg_catalog.format(
      'appointment:%s:v%s:offset:%s:recipient:%s:kind:%s:profile:%s',
      appointment_row.id,
      appointment_row.version,
      due.offset_days,
      due.recipient_user_id,
      due.recipient_kind,
      coalesce(due.family_member_id::text, 'account')
    ),
    due.recipient_user_id,
    due.notification_date
  from due_reminders due
  -- A reminder is valid on its local notification date. If it is generated
  -- after local midnight on that date, keep it pending so the sender can
  -- deliver it as soon as possible; never enqueue an already missed date.
  where due.notification_date >= (pg_catalog.now() at time zone appointment_row.time_zone)::date
  on conflict (idempotency_key) do update
    set status = 'pending',
        scheduled_for = excluded.scheduled_for,
        notification_date = excluded.notification_date,
        attempt_count = 0,
        last_error_code = null,
        sent_at = null
    where existing.status = 'cancelled'
      and existing.sent_at is null;
end;
$$;

revoke all on function private.rebuild_appointment_reminders(uuid, uuid)
  from public, anon, authenticated;
grant execute on function private.rebuild_appointment_reminders(uuid, uuid)
  to service_role;

create or replace function private.sync_appointment_reminders_after_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  -- Appointment versions also change for edits to notes/title. Keep the pending
  -- reminder tied to the latest row version without scheduling a duplicate push.
  if tg_op = 'UPDATE' then
    if old.owner_user_id is not distinct from new.owner_user_id
       and old.family_member_id is not distinct from new.family_member_id
       and old.starts_at is not distinct from new.starts_at
       and old.time_zone is not distinct from new.time_zone
       and old.status is not distinct from new.status then
      update public.appointment_reminders r
         set appointment_version = new.version,
             idempotency_key = pg_catalog.format(
               'appointment:%s:v%s:offset:%s:recipient:%s:kind:%s:profile:%s',
               new.id,
               new.version,
               r.reminder_offset_days,
               r.recipient_user_id,
               r.recipient_kind,
               coalesce(r.family_member_id::text, 'account')
             )
       where r.owner_user_id = new.owner_user_id
         and r.appointment_id = new.id
         and r.status in ('pending', 'processing');
      return new;
    end if;
  end if;

  perform private.rebuild_appointment_reminders(new.owner_user_id, new.id);
  return new;
end;
$$;
revoke all on function private.sync_appointment_reminders_after_change()
  from public, anon, authenticated, service_role;

create trigger appointments_sync_reminders
  after insert or update on public.appointments
  for each row execute function private.sync_appointment_reminders_after_change();

create or replace function private.refresh_reminders_after_account_preferences()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  changed_owner_user_id uuid;
  appointment_id uuid;
begin
  if tg_op = 'DELETE' then
    changed_owner_user_id := old.owner_user_id;
  else
    changed_owner_user_id := new.owner_user_id;
  end if;

  for appointment_id in
    select a.id
    from public.appointments a
    where a.owner_user_id = changed_owner_user_id
      and a.status = 'scheduled'
  loop
    perform private.rebuild_appointment_reminders(changed_owner_user_id, appointment_id);
  end loop;

  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;

revoke all on function private.refresh_reminders_after_account_preferences()
  from public, anon, authenticated, service_role;

create trigger notification_preferences_refresh_reminders
  after insert or update or delete on public.notification_preferences
  for each row execute function private.refresh_reminders_after_account_preferences();

create or replace function private.refresh_reminders_after_family_preference_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  changed_owner_user_id uuid;
  changed_family_member_id uuid;
  appointment_id uuid;
begin
  if tg_op = 'DELETE' then
    changed_owner_user_id := old.owner_user_id;
    changed_family_member_id := old.family_member_id;
  else
    changed_owner_user_id := new.owner_user_id;
    changed_family_member_id := new.family_member_id;
  end if;

  for appointment_id in
    select a.id
    from public.appointments a
    where a.owner_user_id = changed_owner_user_id
      and a.family_member_id = changed_family_member_id
      and a.status = 'scheduled'
  loop
    perform private.rebuild_appointment_reminders(changed_owner_user_id, appointment_id);
  end loop;

  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;

revoke all on function private.refresh_reminders_after_family_preference_change()
  from public, anon, authenticated, service_role;

create trigger family_notification_preferences_refresh_reminders
  after insert or update or delete on public.family_notification_preferences
  for each row execute function private.refresh_reminders_after_family_preference_change();

create trigger family_access_grants_refresh_reminders
  after insert or update or delete on public.family_access_grants
  for each row execute function private.refresh_reminders_after_family_preference_change();

-- Ending delegated access also resets that relationship's consent. A later
-- re-invitation therefore requires the recipient to opt in again.
create or replace function private.disable_family_notification_consent_after_access_end()
returns trigger
language plpgsql
security definer
set search_path = ''
as $function$
declare
  changed_owner_user_id uuid;
  changed_family_member_id uuid;
  changed_recipient_user_id uuid;
begin
  if tg_op = 'DELETE' then
    changed_owner_user_id := old.owner_user_id;
    changed_family_member_id := old.family_member_id;
    changed_recipient_user_id := old.member_user_id;
  elsif old.revoked_at is null and new.revoked_at is not null then
    changed_owner_user_id := new.owner_user_id;
    changed_family_member_id := new.family_member_id;
    changed_recipient_user_id := new.member_user_id;
  else
    return new;
  end if;

  update public.family_notification_preferences
     set push_enabled = false
   where owner_user_id = changed_owner_user_id
     and family_member_id = changed_family_member_id
     and recipient_user_id = changed_recipient_user_id;

  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$function$;

revoke all on function private.disable_family_notification_consent_after_access_end()
  from public, anon, authenticated, service_role;

create trigger family_access_grants_disable_notification_consent
  after update of revoked_at or delete on public.family_access_grants
  for each row execute function private.disable_family_notification_consent_after_access_end();

create or replace function private.refresh_reminders_after_family_member_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $function$
declare
  appointment_id uuid;
begin
  for appointment_id in
    select a.id
    from public.appointments a
    where a.owner_user_id = new.owner_user_id
      and a.family_member_id = new.id
      and a.status = 'scheduled'
  loop
    perform private.rebuild_appointment_reminders(new.owner_user_id, appointment_id);
  end loop;
  return new;
end;
$function$;

revoke all on function private.refresh_reminders_after_family_member_change()
  from public, anon, authenticated, service_role;

create trigger family_members_refresh_reminders
  after update of is_active on public.family_members
  for each row
  when (old.is_active is distinct from new.is_active)
  execute function private.refresh_reminders_after_family_member_change();

comment on function private.rebuild_appointment_reminders(uuid, uuid) is
  'Rebuilds pending reminder rows idempotently for the account owner and currently consented, active delegated recipients. Delivery must re-check access and consent.';
comment on column public.appointment_reminders.notification_date is
  'Local calendar date for grouping notifications by recipient, origin and day; never mix account and delegated-family reminders.';

commit;
