-- Calendia: let an authenticated invitee see their own pending family invitations.
begin;

create or replace function public.list_my_pending_family_invitations()
returns table (
  invitation_id uuid,
  family_member_name text,
  created_at timestamptz,
  expires_at timestamptz
)
language sql
stable
security definer
set search_path = ''
as $$
  select
    i.id,
    fm.display_name,
    i.created_at,
    i.expires_at
  from private.family_access_invitations i
  join public.family_members fm
    on fm.owner_user_id = i.owner_user_id
   and fm.id = i.family_member_id
  join auth.users invitee
    on lower(btrim(invitee.email)) = i.invited_email
   and invitee.id = (select auth.uid())
   and invitee.email_confirmed_at is not null
  where i.accepted_at is null
    and i.revoked_at is null
    and i.expires_at > pg_catalog.now()
    and fm.is_active
  order by i.created_at desc;
$$;

revoke all on function public.list_my_pending_family_invitations() from public, anon;
grant execute on function public.list_my_pending_family_invitations() to authenticated;

commit;
