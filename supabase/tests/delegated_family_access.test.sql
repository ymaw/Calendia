begin;
select plan(26);

select ok(
  exists (
    select 1 from pg_catalog.pg_class c
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public'
      and c.relname = 'family_access_grants'
      and c.relkind = 'r'
      and c.relrowsecurity
  ),
  'las concesiones de acceso delegado tienen RLS habilitado'
);

select ok(
  not has_table_privilege('anon', 'public.family_access_grants', 'select')
  and not has_table_privilege('authenticated', 'public.family_access_grants', 'select')
  and not has_table_privilege('authenticated', 'public.family_access_grants', 'insert')
  and not has_table_privilege('authenticated', 'public.family_access_grants', 'update')
  and not has_table_privilege('authenticated', 'public.family_access_grants', 'delete'),
  'los clientes no pueden leer ni alterar concesiones directamente'
);

select ok(
  exists (
    select 1 from pg_catalog.pg_class c
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'private'
      and c.relname = 'family_access_invitations'
      and c.relkind = 'r'
      and c.relrowsecurity
  ),
  'las invitaciones se almacenan en el esquema privado con RLS'
);

select ok(
  not has_schema_privilege('anon', 'private', 'usage')
  and not has_table_privilege('anon', 'private.family_access_invitations', 'select')
  and not has_table_privilege('authenticated', 'private.family_access_invitations', 'select')
  and not has_table_privilege('authenticated', 'private.family_access_invitations', 'insert'),
  'las invitaciones y sus hashes no son accesibles desde clientes'
);

select ok(
  exists (
    select 1 from pg_catalog.pg_constraint
    where conname = 'family_access_grants_not_self'
      and conrelid = 'public.family_access_grants'::regclass
  )
  and exists (
    select 1 from pg_catalog.pg_constraint
    where conname = 'family_access_grants_has_permission'
      and conrelid = 'public.family_access_grants'::regclass
  ),
  'una cuenta no puede concederse acceso a sí misma ni crear una concesión sin permisos'
);

select ok(
  exists (
    select 1 from pg_catalog.pg_indexes
    where schemaname = 'public'
      and tablename = 'family_access_grants'
      and indexname = 'family_access_grants_active_unique'
      and indexdef ilike '%unique%'
      and indexdef ilike '%where (revoked_at is null)%'
  ),
  'no pueden existir dos concesiones activas duplicadas para el mismo familiar y usuario'
);

select ok(
  has_function_privilege('authenticated', 'private.has_family_permission(uuid,uuid,text)', 'execute')
  and not has_function_privilege('anon', 'private.has_family_permission(uuid,uuid,text)', 'execute'),
  'la función de autorización solo puede ejecutarse por usuarios autenticados'
);

select ok(
  exists (
    select 1 from pg_catalog.pg_proc p
    join pg_catalog.pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'private'
      and p.proname = 'has_family_permission'
      and p.prosecdef
      and p.proconfig @> array['search_path=""']
  ),
  'la función de autorización usa SECURITY DEFINER con search_path vacío'
);

select ok(
  exists (
    select 1 from pg_catalog.pg_trigger
    where tgname = 'appointments_enforce_delegated_write'
      and tgrelid = 'public.appointments'::regclass
      and not tgisinternal
  ),
  'un trigger valida las operaciones delegadas antes de guardar turnos'
);

select ok(
  exists (
    select 1 from pg_catalog.pg_policies
    where schemaname = 'public'
      and tablename = 'appointments'
      and policyname = 'appointments_select_owner_or_delegated'
      and cmd = 'SELECT'
  )
  and exists (
    select 1 from pg_catalog.pg_policies
    where schemaname = 'public'
      and tablename = 'appointments'
      and policyname = 'appointments_insert_owner_or_delegated'
      and cmd = 'INSERT'
  )
  and exists (
    select 1 from pg_catalog.pg_policies
    where schemaname = 'public'
      and tablename = 'appointments'
      and policyname = 'appointments_update_owner_or_delegated'
      and cmd = 'UPDATE'
  ),
  'las políticas de turnos contemplan al titular y los permisos delegados'
);

select ok(
  exists (
    select 1 from pg_catalog.pg_policies
    where schemaname = 'public'
      and tablename = 'family_members'
      and policyname = 'family_members_select_owner_or_delegated'
      and cmd = 'SELECT'
  ),
  'la cuenta invitada solo puede descubrir el perfil familiar autorizado'
);

select ok(
  exists (
    select 1 from pg_catalog.pg_policies
    where schemaname = 'public'
      and tablename = 'appointment_state_history'
      and policyname = 'appointment_state_history_select_owner_or_delegated'
      and cmd = 'SELECT'
  ),
  'el historial se comparte únicamente con quien tiene permiso de lectura'
);

select ok(
  exists (
    select 1 from pg_catalog.pg_policies
    where schemaname = 'public'
      and tablename = 'appointments'
      and policyname = 'appointments_delete_own'
      and cmd = 'DELETE'
      and qual like '%auth.uid()%'
  ),
  'la eliminación de turnos permanece reservada al titular'
);

select ok(
  has_function_privilege('authenticated', 'private.accept_family_invitation(bytea)', 'execute')
  and not has_function_privilege('anon', 'private.accept_family_invitation(bytea)', 'execute'),
  'solo una sesión autenticada puede intentar aceptar una invitación'
);

select ok(
  exists (
    select 1 from pg_catalog.pg_proc p
    join pg_catalog.pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'private'
      and p.proname = 'accept_family_invitation'
      and p.prosecdef
      and p.proconfig @> array['search_path=""']
  ),
  'la aceptación atómica valida identidad y correo confirmado en una función privada'
);

select ok(
  position('actor = old.owner_user_id' in pg_catalog.pg_get_functiondef(
    'private.enforce_delegated_appointment_write()'::regprocedure
  )) > 0
  and position('actor = new.owner_user_id' in pg_catalog.pg_get_functiondef(
    'private.enforce_delegated_appointment_write()'::regprocedure
  )) > 0
  and position('old.id is distinct from new.id' in pg_catalog.pg_get_functiondef(
    'private.enforce_delegated_appointment_write()'::regprocedure
  )) > 0,
  'el trigger verifica la propiedad anterior antes de permitir el bypass del titular'
);

select ok(
  has_function_privilege('authenticated', 'public.accept_family_invitation(bytea)', 'execute')
  and not has_function_privilege('anon', 'public.accept_family_invitation(bytea)', 'execute'),
  'el RPC público de aceptación está limitado a usuarios autenticados'
);

select ok(
  has_function_privilege('service_role', 'public.create_family_invitation(uuid,uuid,text,bytea,boolean,boolean,boolean,boolean)', 'execute')
  and has_function_privilege('authenticated', 'public.create_family_invitation(uuid,uuid,text,bytea,boolean,boolean,boolean,boolean)', 'execute')
  and not has_function_privilege('anon', 'public.create_family_invitation(uuid,uuid,text,bytea,boolean,boolean,boolean,boolean)', 'execute'),
  'solo el titular autenticado o el servidor pueden invitar; anon no tiene permiso'
);

select ok(
  position('auth.uid() is distinct from p_owner_user_id' in pg_catalog.pg_get_functiondef(
    'public.create_family_invitation(uuid,uuid,text,bytea,boolean,boolean,boolean,boolean)'::regprocedure
  )) > 0,
  'el RPC verifica que el usuario autenticado sea el titular del familiar invitado'
);

select ok(
  has_function_privilege('authenticated', 'public.list_family_access(uuid,uuid)', 'execute')
  and has_function_privilege('authenticated', 'public.revoke_family_access(uuid)', 'execute')
  and has_function_privilege('authenticated', 'public.revoke_family_invitation(uuid)', 'execute')
  and not has_function_privilege('anon', 'public.list_family_access(uuid,uuid)', 'execute'),
  'la consulta y revocación de accesos requieren una sesión autenticada'
);

select ok(
  exists (
    select 1 from pg_catalog.pg_constraint
    where conname = 'family_access_grants_view_required'
      and conrelid = 'public.family_access_grants'::regclass
  )
  and exists (
    select 1 from pg_catalog.pg_constraint
    where conname = 'family_access_invitations_view_required'
      and conrelid = 'private.family_access_invitations'::regclass
  ),
  'crear, modificar o cancelar exige también permiso de lectura'
);

select ok(
  exists (
    select 1 from pg_catalog.pg_constraint
    where conname = 'family_access_invitations_acceptance_consistency'
      and conrelid = 'private.family_access_invitations'::regclass
  ),
  'la aceptación conserva una marca temporal coherente aunque se elimine la cuenta invitada'
);

select ok(
  position('family invitation rate limit exceeded' in pg_catalog.pg_get_functiondef(
    'public.create_family_invitation(uuid,uuid,text,bytea,boolean,boolean,boolean,boolean)'::regprocedure
  )) > 0,
  'la emisión de invitaciones tiene un límite horario contra el abuso del correo'
);


select ok(
  exists (
    select 1 from pg_catalog.pg_proc p
    join pg_catalog.pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.proname = 'list_my_family_access'
      and p.pronargs = 0
      and p.prosecdef
      and p.provolatile = 's'
      and p.proconfig @> array['search_path=""']
  ),
  'el delegado puede consultar sus concesiones mediante una función estable y acotada'
);

select ok(
  has_function_privilege('authenticated', 'public.list_my_family_access()', 'execute')
  and not has_function_privilege('anon', 'public.list_my_family_access()', 'execute')
  and not has_function_privilege('public', 'public.list_my_family_access()', 'execute'),
  'la consulta de concesiones propias requiere autenticación'
);

select ok(
  position('g.member_user_id = ( SELECT auth.uid()' in pg_catalog.pg_get_functiondef(
    'public.list_my_family_access()'::regprocedure
  )) > 0
  and position('g.revoked_at IS NULL' in pg_catalog.pg_get_functiondef(
    'public.list_my_family_access()'::regprocedure
  )) > 0
  and position('fm.is_active' in pg_catalog.pg_get_functiondef(
    'public.list_my_family_access()'::regprocedure
  )) > 0,
  'la consulta solo devuelve permisos activos del usuario autenticado y familiares activos'
);

select * from finish();
rollback;
