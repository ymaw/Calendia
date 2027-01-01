begin;
select plan(12);

select ok(
  (
    select count(*) = 5
    from pg_catalog.pg_class c
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public'
      and c.relname in (
        'family_members', 'appointments', 'notification_preferences',
        'push_subscriptions', 'appointment_reminders'
      )
      and c.relkind = 'r'
      and c.relrowsecurity
  ),
  'RLS está habilitado en las cinco tablas de agenda'
);

select ok(
  not has_table_privilege('anon', 'public.family_members', 'select')
  and not has_table_privilege('anon', 'public.appointments', 'select')
  and not has_table_privilege('anon', 'public.notification_preferences', 'select')
  and not has_table_privilege('anon', 'public.push_subscriptions', 'select'),
  'anon no puede leer datos personales de agenda'
);

select ok(
  not has_table_privilege('authenticated', 'public.appointment_reminders', 'select')
  and not has_table_privilege('authenticated', 'public.appointment_reminders', 'insert')
  and not has_table_privilege('authenticated', 'public.appointment_reminders', 'update')
  and not has_table_privilege('authenticated', 'public.appointment_reminders', 'delete'),
  'authenticated no tiene privilegios sobre la cola de recordatorios'
);

select ok(
  not exists (
    select 1 from pg_catalog.pg_policies
    where schemaname = 'public' and tablename = 'appointment_reminders'
  ),
  'la cola no expone políticas RLS para clientes'
);

select ok(
  exists (
    select 1 from pg_catalog.pg_constraint
    where conname = 'appointments_family_member_owner_fkey'
      and conrelid = 'public.appointments'::regclass
  ),
  'un turno solo puede referenciar un familiar de su misma cuenta'
);

select ok(
  exists (
    select 1 from pg_catalog.pg_constraint
    where conname = 'appointment_reminders_appointment_family_fkey'
      and conrelid = 'public.appointment_reminders'::regclass
  ),
  'un recordatorio familiar debe corresponder al familiar asociado al turno'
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
      and policyname = 'appointments_update_owner_or_delegated'
      and cmd = 'UPDATE'
      and qual is not null
      and with_check is not null
  ),
  'appointments tiene SELECT y UPDATE con validación de propiedad'
);

select ok(
  exists (
    select 1
    from information_schema.columns
    where table_schema = 'public'
      and table_name = 'appointments'
      and column_name = 'version'
      and column_default like '%1%'
  )
  and exists (
    select 1 from pg_catalog.pg_indexes
    where schemaname = 'public'
      and tablename = 'appointment_reminders'
      and indexname = 'appointment_reminders_schedule_unique'
      and indexdef ilike '%unique%'
  ),
  'los turnos tienen versión y la cola impide recordatorios duplicados por destinatario'
);

select ok(
  exists (
    select 1 from pg_catalog.pg_class c
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public'
      and c.relname = 'appointment_state_history'
      and c.relkind = 'r'
      and c.relrowsecurity
  ),
  'el historial de estados existe con RLS habilitado'
);

select ok(
  exists (
    select 1 from pg_catalog.pg_policies
    where schemaname = 'public'
      and tablename = 'appointment_state_history'
      and policyname = 'appointment_state_history_select_owner_or_delegated'
      and cmd = 'SELECT'
  ),
  'el historial solo se consulta mediante una política de propietario'
);

select ok(
  has_table_privilege('authenticated', 'public.appointment_state_history', 'select')
  and not has_table_privilege('authenticated', 'public.appointment_state_history', 'insert')
  and not has_table_privilege('authenticated', 'public.appointment_state_history', 'update')
  and not has_table_privilege('authenticated', 'public.appointment_state_history', 'delete'),
  'los clientes autenticados pueden leer, pero no falsificar ni alterar, el historial'
);

select ok(
  exists (
    select 1 from pg_catalog.pg_trigger
    where tgname = 'appointments_log_state_history'
      and tgrelid = 'public.appointments'::regclass
      and not tgisinternal
  )
  and exists (
    select 1 from information_schema.columns
    where table_schema = 'public'
      and table_name = 'appointments'
      and column_name in ('transport_status', 'rescheduled_at')
    group by table_schema, table_name
    having count(*) = 2
  ),
  'los cambios de estado, traslado y fecha tienen soporte de persistencia e historial'
);

select * from finish();
rollback;
