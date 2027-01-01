-- Calendia: expose only the current invitee's active family grants.
-- This migration is local to the repository; do not apply to Supabase remote without explicit approval.
begin;

create or replace function public.list_my_family_access()
returns table (
  owner_user_id uuid,
  family_member_id uuid,
  can_view boolean,
  can_create boolean,
  can_update boolean,
  can_cancel boolean
)
language sql
stable
security definer
set search_path = ''
as $$
  select
    g.owner_user_id,
    g.family_member_id,
    g.can_view,
    g.can_create,
    g.can_update,
    g.can_cancel
  from public.family_access_grants g
  join public.family_members fm
    on fm.owner_user_id = g.owner_user_id
   and fm.id = g.family_member_id
  where g.member_user_id = (select auth.uid())
    and g.revoked_at is null
    and fm.is_active;
$$;

revoke all on function public.list_my_family_access() from public, anon;
grant execute on function public.list_my_family_access() to authenticated;

commit;
