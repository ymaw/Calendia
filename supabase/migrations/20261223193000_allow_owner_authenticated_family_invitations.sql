-- Allow an authenticated owner to create an invitation without using a legacy service-role JWT.
-- The SECURITY DEFINER function remains narrowly scoped to the authenticated owner.
begin;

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
  if auth.uid() is null or auth.uid() is distinct from p_owner_user_id then
    raise exception 'not authorized to create family invitation' using errcode = '42501';
  end if;

  if p_owner_user_id is null
     or p_family_member_id is null
     or p_token_hash is null
     or p_invited_email is null
     or pg_catalog.octet_length(p_token_hash) <> 32
     or pg_catalog.char_length(pg_catalog.btrim(p_invited_email)) not between 3 and 320
     or not (coalesce(p_can_view, false) or coalesce(p_can_create, false)
             or coalesce(p_can_update, false) or coalesce(p_can_cancel, false))
     or ((coalesce(p_can_create, false) or coalesce(p_can_update, false) or coalesce(p_can_cancel, false))
         and not coalesce(p_can_view, false)) then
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

revoke all on function public.create_family_invitation(uuid,uuid,text,bytea,boolean,boolean,boolean,boolean) from public, anon;
grant execute on function public.create_family_invitation(uuid,uuid,text,bytea,boolean,boolean,boolean,boolean) to authenticated, service_role;

commit;
