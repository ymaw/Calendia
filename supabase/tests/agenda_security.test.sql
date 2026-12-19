-- Verificaciones estructurales de seguridad para la migración de agenda.
-- Se ejecuta después de aplicar las migraciones en Supabase local.
begin;

do $$
declare
  table_name text;
  expected_tables text[] := array[
    'family_members',
    'appointments',
    'notification_preferences',
    'push_subscriptions',
    'appointment_reminders'
  ];
begin
  foreach table_name in array expected_tables loop
    if not exists (
      select 1
      from pg_catalog.pg_class c
      join pg_catalog.pg_namespace n on n.oid = c.relnamespace
      where n.nspname = 'public'
        and c.relname = table_name
        and c.relkind = 'r'
        and c.relrowsecurity
    ) then
      raise exception 'RLS no está habilitado o falta la tabla public.%', table_name;
    end if;
  end loop;

  if has_table_privilege('anon', 'public.family_members', 'select')
    or has_table_privilege('anon', 'public.appointments', 'select')
    or has_table_privilege('anon', 'public.notification_preferences', 'select')
    or has_table_privilege('anon', 'public.push_subscriptions', 'select') then
    raise exception 'El rol anon tiene acceso de lectura a datos privados de agenda';
  end if;

  if has_table_privilege('authenticated', 'public.appointment_reminders', 'select')
    or has_table_privilege('authenticated', 'public.appointment_reminders', 'insert')
    or has_table_privilege('authenticated', 'public.appointment_reminders', 'update')
    or has_table_privilege('authenticated', 'public.appointment_reminders', 'delete') then
    raise exception 'El rol authenticated tiene privilegios sobre la cola privada de recordatorios';
  end if;

  if exists (
    select 1
    from pg_catalog.pg_policies
    where schemaname = 'public'
      and tablename = 'appointment_reminders'
  ) then
    raise exception 'La cola de recordatorios no debe exponer políticas RLS al cliente';
  end if;

  if not exists (
    select 1 from pg_catalog.pg_constraint
    where conname = 'appointments_family_member_owner_fkey'
      and conrelid = 'public.appointments'::regclass
  ) then
    raise exception 'Falta la FK compuesta que protege la propiedad del familiar';
  end if;

  if not exists (
    select 1 from pg_catalog.pg_constraint
    where conname = 'appointment_reminders_appointment_family_fkey'
      and conrelid = 'public.appointment_reminders'::regclass
  ) then
    raise exception 'Falta la FK que vincula el destinatario familiar con el familiar del turno';
  end if;

  if not exists (
    select 1 from pg_catalog.pg_policies
    where schemaname = 'public'
      and tablename = 'appointments'
      and policyname = 'appointments_select_own'
      and cmd = 'SELECT'
  ) or not exists (
    select 1 from pg_catalog.pg_policies
    where schemaname = 'public'
      and tablename = 'appointments'
      and policyname = 'appointments_update_own'
      and cmd = 'UPDATE'
      and qual is not null
      and with_check is not null
  ) then
    raise exception 'Faltan políticas de lectura o actualización protegidas para appointments';
  end if;
end;
$$;

rollback;
