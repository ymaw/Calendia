begin;
select plan(4);

select ok(
  to_regprocedure('public.list_my_pending_family_invitations()') is not null,
  'existe el RPC para consultar invitaciones pendientes propias'
);

select ok(
  has_function_privilege('authenticated', 'public.list_my_pending_family_invitations()', 'execute')
  and not has_function_privilege('anon', 'public.list_my_pending_family_invitations()', 'execute'),
  'solo usuarios autenticados pueden consultar invitaciones pendientes'
);

select ok(
  exists (
    select 1
    from pg_catalog.pg_proc p
    join pg_catalog.pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.proname = 'list_my_pending_family_invitations'
      and p.prosecdef
      and p.provolatile = 's'
      and p.proconfig @> array['search_path=""']
  ),
  'el RPC es estable y fija search_path vacío'
);

select ok(
  position('invitee.id = (select auth.uid())' in pg_catalog.pg_get_functiondef(
    'public.list_my_pending_family_invitations()'::regprocedure
  )) > 0
  and position('invitee.email_confirmed_at is not null' in pg_catalog.pg_get_functiondef(
    'public.list_my_pending_family_invitations()'::regprocedure
  )) > 0
  and position('i.accepted_at is null' in pg_catalog.pg_get_functiondef(
    'public.list_my_pending_family_invitations()'::regprocedure
  )) > 0
  and position('i.revoked_at is null' in pg_catalog.pg_get_functiondef(
    'public.list_my_pending_family_invitations()'::regprocedure
  )) > 0,
  'solo devuelve invitaciones vigentes dirigidas al usuario autenticado con correo confirmado'
);

select * from finish();
rollback;
