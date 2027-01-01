-- Calendia: delegated access to a single dependent's appointments.
-- This migration is local to the repository. Do not apply remotely without explicit approval.
begin;

create table public.family_access_grants (
  id uuid primary key default gen_random_uuid(),
  owner_user_id uuid not null references auth.users (id) on delete cascade,
  family_member_id uuid not null,
  member_user_id uuid not null references auth.users (id) on delete cascade,
  can_view boolean not null default false,
  can_create boolean not null default false,
  can_update boolean not null default false,
  can_cancel boolean not null default false,
  granted_at timestamptz not null default pg_catalog.now(),
  revoked_at timestamptz,
  created_at timestamptz not null default pg_catalog.now(),
  constraint family_access_grants_not_self check (owner_user_id <> member_user_id),
  constraint family_access_grants_has_permission
    check (can_view or can_create or can_update or can_cancel),
  constraint family_access_grants_view_required
    check (can_view or not (can_create or can_update or can_cancel)),
  constraint family_access_grants_family_owner_fkey
    foreign key (owner_user_id, family_member_id)
    references public.family_members (owner_user_id, id)
    on delete cascade
);

create unique index family_access_grants_active_unique
  on public.family_access_grants (owner_user_id, family_member_id, member_user_id)
  where revoked_at is null;

create index family_access_grants_member_active_idx
  on public.family_access_grants (member_user_id, revoked_at)
  where revoked_at is null;

alter table public.family_access_grants enable row level security;
revoke all on public.family_access_grants from public, anon, authenticated;
grant all on public.family_access_grants to service_role;

create table private.family_access_invitations (
  id uuid primary key default gen_random_uuid(),
  owner_user_id uuid not null references auth.users (id) on delete cascade,
  family_member_id uuid not null,
  invited_email text not null
    check (
      char_length(btrim(invited_email)) between 3 and 320
      and invited_email = lower(btrim(invited_email))
    ),
  token_hash bytea not null unique check (pg_catalog.octet_length(token_hash) = 32),
  can_view boolean not null default true,
  can_create boolean not null default false,
  can_update boolean not null default false,
  can_cancel boolean not null default false,
  expires_at timestamptz not null,
  accepted_by uuid references auth.users (id) on delete set null,
  accepted_at timestamptz,
  revoked_at timestamptz,
  created_at timestamptz not null default pg_catalog.now(),
  constraint family_access_invitations_family_owner_fkey
    foreign key (owner_user_id, family_member_id)
    references public.family_members (owner_user_id, id)
    on delete cascade,
  constraint family_access_invitations_has_permission
    check (can_view or can_create or can_update or can_cancel),
  constraint family_access_invitations_view_required
    check (can_view or not (can_create or can_update or can_cancel)),
  constraint family_access_invitations_acceptance_consistency
    check (accepted_by is null or accepted_at is not null)
);

create index family_access_invitations_owner_idx
  on private.family_access_invitations (owner_user_id, created_at desc);

create unique index family_access_invitations_pending_unique
  on private.family_access_invitations (owner_user_id, family_member_id, invited_email)
  where accepted_at is null and revoked_at is null;

alter table private.family_access_invitations enable row level security;
revoke all on private.family_access_invitations from public, anon, authenticated;
grant usage on schema private to service_role;
grant all on private.family_access_invitations to service_role;

create or replace function private.has_family_permission(
  p_owner_user_id uuid,
  p_family_member_id uuid,
  p_permission text
)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((
    select case p_permission
      when 'view' then g.can_view
      when 'create' then g.can_create
      when 'update' then g.can_update
      when 'cancel' then g.can_cancel
      else false
    end
    from public.family_access_grants g
    join public.family_members fm
      on fm.owner_user_id = g.owner_user_id
     and fm.id = g.family_member_id
    where g.owner_user_id = p_owner_user_id
      and g.family_member_id = p_family_member_id
      and g.member_user_id = (select auth.uid())
      and g.revoked_at is null
      and fm.is_active
    limit 1
  ), false);
$$;

revoke all on function private.has_family_permission(uuid, uuid, text) from public, anon;
grant usage on schema private to authenticated;
grant execute on function private.has_family_permission(uuid, uuid, text) to authenticated;

create or replace function private.accept_family_invitation(p_token_hash bytea)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  actor uuid := auth.uid();
  invitation private.family_access_invitations%rowtype;
  confirmed_email text;
begin
  if actor is null or p_token_hash is null or pg_catalog.octet_length(p_token_hash) <> 32 then
    return false;
  end if;

  select lower(btrim(u.email))
    into confirmed_email
    from auth.users u
   where u.id = actor
     and u.email_confirmed_at is not null;

  if confirmed_email is null then
    return false;
  end if;

  select i.*
    into invitation
    from private.family_access_invitations i
   where i.token_hash = p_token_hash
     and i.invited_email = confirmed_email
     and i.accepted_at is null
     and i.revoked_at is null
     and i.expires_at > pg_catalog.now()
   for update;

  if not found then
    return false;
  end if;

  if not exists (
    select 1 from public.family_members fm
     where fm.owner_user_id = invitation.owner_user_id
       and fm.id = invitation.family_member_id
       and fm.is_active
  ) then
    return false;
  end if;

  insert into public.family_access_grants (
    owner_user_id, family_member_id, member_user_id,
    can_view, can_create, can_update, can_cancel
  ) values (
    invitation.owner_user_id, invitation.family_member_id, actor,
    invitation.can_view, invitation.can_create,
    invitation.can_update, invitation.can_cancel
  )
  on conflict (owner_user_id, family_member_id, member_user_id)
    where revoked_at is null
  do update set
    can_view = excluded.can_view,
    can_create = excluded.can_create,
    can_update = excluded.can_update,
    can_cancel = excluded.can_cancel,
    granted_at = pg_catalog.now();

  update private.family_access_invitations
     set accepted_by = actor,
         accepted_at = pg_catalog.now()
   where id = invitation.id
     and accepted_at is null
     and revoked_at is null;

  return found;
end;
$$;

revoke all on function private.accept_family_invitation(bytea) from public, anon;
grant execute on function private.accept_family_invitation(bytea) to authenticated;

-- Public RPC wrappers are deliberately narrow: no invitation token or grant table
-- is exposed through direct table access.
create or replace function public.accept_family_invitation(p_token_hash bytea)
returns boolean
language sql
security invoker
set search_path = ''
as $$
  select private.accept_family_invitation(p_token_hash);
$$;

revoke all on function public.accept_family_invitation(bytea) from public, anon;
grant execute on function public.accept_family_invitation(bytea) to authenticated;

create or replace function public.create_family_invitation(
  p_owner_user_id uuid,
  p_family_member_id uuid,
  p_invited_email text,
  p_token_hash bytea,
  p_can_view boolean,
  p_can_create boolean,
  p_can_update boolean,
  p_can_cancel boolean
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  invitation_id uuid;
begin
  if p_owner_user_id is null
     or p_family_member_id is null
     or p_token_hash is null
     or p_invited_email is null
     or pg_catalog.octet_length(p_token_hash) <> 32
     or pg_catalog.char_length(pg_catalog.btrim(p_invited_email)) not between 3 and 320
     or not (coalesce(p_can_view, false) or coalesce(p_can_create, false)
             or coalesce(p_can_update, false) or coalesce(p_can_cancel, false)) then
    raise exception 'invalid family invitation request' using errcode = '22023';
  end if;

  if (
    select count(*)
      from private.family_access_invitations i
     where i.owner_user_id = p_owner_user_id
       and i.created_at > pg_catalog.now() - interval '1 hour'
  ) >= 10 then
    raise exception 'family invitation rate limit exceeded' using errcode = 'P0001';
  end if;

  if not exists (
    select 1 from public.family_members fm
     where fm.owner_user_id = p_owner_user_id
       and fm.id = p_family_member_id
       and fm.is_active
  ) then
    raise exception 'family member not found or inactive' using errcode = 'P0002';
  end if;

  update private.family_access_invitations
     set revoked_at = pg_catalog.now()
   where owner_user_id = p_owner_user_id
     and family_member_id = p_family_member_id
     and invited_email = pg_catalog.lower(pg_catalog.btrim(p_invited_email))
     and accepted_at is null
     and revoked_at is null;

  insert into private.family_access_invitations (
    owner_user_id, family_member_id, invited_email, token_hash,
    can_view, can_create, can_update, can_cancel, expires_at
  ) values (
    p_owner_user_id, p_family_member_id,
    pg_catalog.lower(pg_catalog.btrim(p_invited_email)), p_token_hash,
    coalesce(p_can_view, false), coalesce(p_can_create, false),
    coalesce(p_can_update, false), coalesce(p_can_cancel, false),
    pg_catalog.now() + interval '24 hours'
  )
  returning id into invitation_id;

  return invitation_id;
end;
$$;

revoke all on function public.create_family_invitation(uuid, uuid, text, bytea, boolean, boolean, boolean, boolean) from public, anon, authenticated;
grant execute on function public.create_family_invitation(uuid, uuid, text, bytea, boolean, boolean, boolean, boolean) to service_role;

create or replace function public.list_family_access(
  p_owner_user_id uuid,
  p_family_member_id uuid
)
returns table (
  record_kind text,
  record_id uuid,
  invited_email text,
  member_user_id uuid,
  can_view boolean,
  can_create boolean,
  can_update boolean,
  can_cancel boolean,
  created_at timestamptz,
  expires_at timestamptz,
  accepted_at timestamptz,
  revoked_at timestamptz
)
language plpgsql
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null or auth.uid() <> p_owner_user_id then
    raise exception 'not authorized to list family access' using errcode = '42501';
  end if;

  if not exists (
    select 1 from public.family_members fm
     where fm.owner_user_id = p_owner_user_id
       and fm.id = p_family_member_id
  ) then
    return;
  end if;

  return query
  select
    'invitation'::text, i.id, i.invited_email, null::uuid,
    i.can_view, i.can_create, i.can_update, i.can_cancel,
    i.created_at, i.expires_at, i.accepted_at, i.revoked_at
  from private.family_access_invitations i
  where i.owner_user_id = p_owner_user_id
    and i.family_member_id = p_family_member_id
  union all
  select
    'grant'::text, g.id, null::text, g.member_user_id,
    g.can_view, g.can_create, g.can_update, g.can_cancel,
    g.created_at, null::timestamptz, null::timestamptz, g.revoked_at
  from public.family_access_grants g
  where g.owner_user_id = p_owner_user_id
    and g.family_member_id = p_family_member_id
  order by 9 desc;
end;
$$;

revoke all on function public.list_family_access(uuid, uuid) from public, anon;
grant execute on function public.list_family_access(uuid, uuid) to authenticated;

create or replace function public.revoke_family_access(p_grant_id uuid)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  actor uuid := auth.uid();
begin
  if actor is null then
    return false;
  end if;

  update public.family_access_grants
     set revoked_at = pg_catalog.now()
   where id = p_grant_id
     and revoked_at is null
     and (owner_user_id = actor or member_user_id = actor);

  return found;
end;
$$;

revoke all on function public.revoke_family_access(uuid) from public, anon;
grant execute on function public.revoke_family_access(uuid) to authenticated;

create or replace function public.revoke_family_invitation(p_invitation_id uuid)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  actor uuid := auth.uid();
begin
  if actor is null then
    return false;
  end if;

  update private.family_access_invitations
     set revoked_at = pg_catalog.now()
   where id = p_invitation_id
     and owner_user_id = actor
     and accepted_at is null
     and revoked_at is null;

  return found;
end;
$$;

revoke all on function public.revoke_family_invitation(uuid) from public, anon;
grant execute on function public.revoke_family_invitation(uuid) to authenticated;

create or replace function private.enforce_delegated_appointment_write()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  actor uuid := auth.uid();
  is_cancel_only boolean;
begin
  if actor is null then
    return new;
  end if;

  if tg_op = 'INSERT' then
    if actor = new.owner_user_id then
      return new;
    end if;
    if new.family_member_id is null
       or not private.has_family_permission(new.owner_user_id, new.family_member_id, 'create')
       or new.status <> 'scheduled'
       or new.cancelled_at is not null then
      raise exception 'not authorized to create appointments for this family member'
        using errcode = '42501';
    end if;
    new.version := 1;
    new.created_at := pg_catalog.now();
    new.updated_at := pg_catalog.now();
    new.rescheduled_at := null;
    return new;
  end if;

  -- On UPDATE compare against OLD first: a delegate must not be able to
  -- rewrite owner_user_id to their own id and enter the owner bypass.
  if actor = old.owner_user_id then
    return new;
  end if;

  if actor = new.owner_user_id
     or old.id is distinct from new.id
     or old.created_at is distinct from new.created_at
     or old.owner_user_id <> new.owner_user_id
     or old.family_member_id is null
     or old.family_member_id is distinct from new.family_member_id
     or old.status = 'cancelled' then
    raise exception 'delegated users cannot change appointment ownership'
      using errcode = '42501';
  end if;

  is_cancel_only :=
    old.status <> 'cancelled'
    and new.status = 'cancelled'
    and new.cancelled_at is not null
    and old.title is not distinct from new.title
    and old.category is not distinct from new.category
    and old.starts_at is not distinct from new.starts_at
    and old.time_zone is not distinct from new.time_zone
    and old.location is not distinct from new.location
    and old.notes is not distinct from new.notes
    and old.transport_status is not distinct from new.transport_status
    and old.rescheduled_at is not distinct from new.rescheduled_at
    and old.family_member_id is not distinct from new.family_member_id
    and old.id is not distinct from new.id
    and old.created_at is not distinct from new.created_at;

  if is_cancel_only then
    if not private.has_family_permission(old.owner_user_id, old.family_member_id, 'cancel') then
      raise exception 'not authorized to cancel this appointment'
        using errcode = '42501';
    end if;
    return new;
  end if;

  if new.status = 'cancelled' and old.status is distinct from new.status then
    if not private.has_family_permission(old.owner_user_id, old.family_member_id, 'cancel')
       or not private.has_family_permission(old.owner_user_id, old.family_member_id, 'update') then
      raise exception 'cancellation combined with edits requires update and cancel permissions'
        using errcode = '42501';
    end if;
  elsif not private.has_family_permission(old.owner_user_id, old.family_member_id, 'update') then
    raise exception 'not authorized to update this appointment'
      using errcode = '42501';
  end if;

  if new.cancelled_at is distinct from old.cancelled_at
     and new.status <> 'cancelled' then
    raise exception 'cancelled_at can only change when cancelling an appointment'
      using errcode = '42501';
  end if;

  return new;
end;
$$;

revoke all on function private.enforce_delegated_appointment_write() from public, anon, authenticated;

drop trigger if exists appointments_enforce_delegated_write on public.appointments;
create trigger appointments_enforce_delegated_write
  before insert or update on public.appointments
  for each row execute function private.enforce_delegated_appointment_write();

drop policy if exists appointments_select_own on public.appointments;
create policy appointments_select_owner_or_delegated
  on public.appointments for select to authenticated
  using (
    (select auth.uid()) = owner_user_id
    or (
      family_member_id is not null
      and private.has_family_permission(owner_user_id, family_member_id, 'view')
    )
  );

drop policy if exists appointments_insert_own on public.appointments;
create policy appointments_insert_owner_or_delegated
  on public.appointments for insert to authenticated
  with check (
    (select auth.uid()) = owner_user_id
    or (
      family_member_id is not null
      and private.has_family_permission(owner_user_id, family_member_id, 'create')
    )
  );

drop policy if exists appointments_update_own on public.appointments;
create policy appointments_update_owner_or_delegated
  on public.appointments for update to authenticated
  using (
    (select auth.uid()) = owner_user_id
    or (
      family_member_id is not null
      and (
        private.has_family_permission(owner_user_id, family_member_id, 'update')
        or private.has_family_permission(owner_user_id, family_member_id, 'cancel')
      )
    )
  )
  with check (
    (select auth.uid()) = owner_user_id
    or (
      family_member_id is not null
      and (
        private.has_family_permission(owner_user_id, family_member_id, 'update')
        or private.has_family_permission(owner_user_id, family_member_id, 'cancel')
      )
    )
  );

drop policy if exists family_members_select_own on public.family_members;
create policy family_members_select_owner_or_delegated
  on public.family_members for select to authenticated
  using (
    (select auth.uid()) = owner_user_id
    or private.has_family_permission(owner_user_id, id, 'view')
  );

drop policy if exists appointment_state_history_select_own on public.appointment_state_history;
create policy appointment_state_history_select_owner_or_delegated
  on public.appointment_state_history for select to authenticated
  using (
    (select auth.uid()) = owner_user_id
    or exists (
      select 1
      from public.appointments a
      where a.owner_user_id = appointment_state_history.owner_user_id
        and a.id = appointment_state_history.appointment_id
        and a.family_member_id is not null
        and private.has_family_permission(a.owner_user_id, a.family_member_id, 'view')
    )
  );

commit;
