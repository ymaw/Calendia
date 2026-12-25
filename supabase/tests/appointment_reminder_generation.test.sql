begin;
select plan(13);

select ok(
  exists (
    select 1
    from pg_catalog.pg_indexes
    where schemaname = 'public'
      and tablename = 'appointment_reminders'
      and indexname = 'appointment_reminders_schedule_unique'
      and indexdef ilike '%recipient_user_id%'
  ),
  'la clave de idempotencia permite un recordatorio independiente por destinatario delegado'
);

select ok(
  exists (
    select 1
    from pg_catalog.pg_indexes
    where schemaname = 'public'
      and tablename = 'appointment_reminders'
      and indexname = 'appointment_reminders_recipient_group_origin_idx'
      and indexdef ilike '%recipient_user_id%'
      and indexdef ilike '%notification_date%'
      and indexdef ilike '%recipient_kind%'
      and indexdef ilike '%owner_user_id%'
      and indexdef ilike '%family_member_id%'
  ),
  'la consulta de avisos pendientes puede agrupar por destinatario, fecha y origen sin mezclar cuentas'
);

select ok(
  exists (
    select 1
    from pg_catalog.pg_proc p
    join pg_catalog.pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'private'
      and p.proname = 'rebuild_appointment_reminders'
      and p.prosecdef
      and p.proconfig @> array['search_path=""']
  ),
  'la generación de recordatorios se ejecuta con privilegios controlados y search_path vacío'
);

select ok(
  has_function_privilege('service_role', 'private.rebuild_appointment_reminders(uuid,uuid)', 'execute')
  and not has_function_privilege('authenticated', 'private.rebuild_appointment_reminders(uuid,uuid)', 'execute')
  and not has_function_privilege('anon', 'private.rebuild_appointment_reminders(uuid,uuid)', 'execute'),
  'solo el proceso servidor puede invocar directamente la generación de recordatorios'
);

select ok(
  exists (
    select 1
    from pg_catalog.pg_trigger
    where tgname = 'appointments_sync_reminders'
      and tgrelid = 'public.appointments'::regclass
      and not tgisinternal
  ),
  'crear o modificar un turno reconstruye su cola de recordatorios'
);

select ok(
  exists (
    select 1 from pg_catalog.pg_trigger
    where tgname = 'notification_preferences_refresh_reminders'
      and tgrelid = 'public.notification_preferences'::regclass
      and not tgisinternal
  )
  and exists (
    select 1 from pg_catalog.pg_trigger
    where tgname = 'family_notification_preferences_refresh_reminders'
      and tgrelid = 'public.family_notification_preferences'::regclass
      and not tgisinternal
  )
  and exists (
    select 1 from pg_catalog.pg_trigger
    where tgname = 'family_access_grants_refresh_reminders'
      and tgrelid = 'public.family_access_grants'::regclass
      and not tgisinternal
  )
  and exists (
    select 1 from pg_catalog.pg_trigger
    where tgname = 'family_members_refresh_reminders'
      and tgrelid = 'public.family_members'::regclass
      and not tgisinternal
  ),
  'cambiar consentimiento, permisos o estado del perfil actualiza los recordatorios pendientes'
);

select ok(
  position('p.push_enabled' in pg_catalog.pg_get_functiondef(
    'private.rebuild_appointment_reminders(uuid,uuid)'::regprocedure
  )) > 0
  and position('fp.push_enabled' in pg_catalog.pg_get_functiondef(
    'private.rebuild_appointment_reminders(uuid,uuid)'::regprocedure
  )) > 0
  and position('g.can_view' in pg_catalog.pg_get_functiondef(
    'private.rebuild_appointment_reminders(uuid,uuid)'::regprocedure
  )) > 0
  and position('g.revoked_at is null' in pg_catalog.pg_get_functiondef(
    'private.rebuild_appointment_reminders(uuid,uuid)'::regprocedure
  )) > 0
  and position('fm.is_active' in pg_catalog.pg_get_functiondef(
    'private.rebuild_appointment_reminders(uuid,uuid)'::regprocedure
  )) > 0,
  'solo se encolan avisos con consentimiento y acceso delegado activo'
);

select ok(
  position('appointment_row.status <> ''scheduled''' in pg_catalog.pg_get_functiondef(
    'private.rebuild_appointment_reminders(uuid,uuid)'::regprocedure
  )) > 0
  and position('appointment_row.starts_at <= pg_catalog.now()' in pg_catalog.pg_get_functiondef(
    'private.rebuild_appointment_reminders(uuid,uuid)'::regprocedure
  )) > 0,
  'no se generan recordatorios para turnos cancelados, completados o pasados'
);

select ok(
  position('status in (''pending'', ''processing'')' in pg_catalog.pg_get_functiondef(
    'private.rebuild_appointment_reminders(uuid,uuid)'::regprocedure
  )) > 0
  and position('notification_date' in pg_catalog.pg_get_functiondef(
    'private.rebuild_appointment_reminders(uuid,uuid)'::regprocedure
  )) > 0
  and position('select distinct' in pg_catalog.pg_get_functiondef(
    'private.rebuild_appointment_reminders(uuid,uuid)'::regprocedure
  )) > 0,
  'la reconstrucción cancela pendientes anteriores, evita offsets duplicados y conserva la fecha local'
);

select ok(
  exists (
    select 1
    from pg_catalog.pg_proc p
    join pg_catalog.pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'private'
      and p.proname = 'refresh_reminders_after_family_member_change'
      and p.prosecdef
      and p.proconfig @> array['search_path=""']
  ),
  'el cambio de estado de un perfil familiar utiliza una rutina separada y segura'
);

select ok(
  position('old.starts_at is not distinct from new.starts_at' in pg_catalog.pg_get_functiondef(
    'private.sync_appointment_reminders_after_change()'::regprocedure
  )) > 0
  and position('set appointment_version = new.version' in pg_catalog.pg_get_functiondef(
    'private.sync_appointment_reminders_after_change()'::regprocedure
  )) > 0
  and position('idempotency_key = pg_catalog.format' in pg_catalog.pg_get_functiondef(
    'private.sync_appointment_reminders_after_change()'::regprocedure
  )) > 0,
  'editar datos descriptivos no vuelve a programar avisos ni genera duplicados'
);

select ok(
  exists (
    select 1
    from pg_catalog.pg_trigger
    where tgname = 'family_access_grants_disable_notification_consent'
      and tgrelid = 'public.family_access_grants'::regclass
      and not tgisinternal
  )
  and position('set push_enabled = false' in pg_catalog.pg_get_functiondef(
    'private.disable_family_notification_consent_after_access_end()'::regprocedure
  )) > 0,
  'revocar o eliminar el acceso delegado desactiva el consentimiento y exige una nueva aceptación'
);

select ok(
  position('local_start::time' in pg_catalog.pg_get_functiondef(
    'private.rebuild_appointment_reminders(uuid,uuid)'::regprocedure
  )) = 0
  and position('notification_date >= (pg_catalog.now() at time zone appointment_row.time_zone)::date' in pg_catalog.pg_get_functiondef(
    'private.rebuild_appointment_reminders(uuid,uuid)'::regprocedure
  )) > 0
  and position('notification_date)::timestamp without time zone' in pg_catalog.pg_get_functiondef(
    'private.rebuild_appointment_reminders(uuid,uuid)'::regprocedure
  )) > 0,
  'los avisos vencen desde el inicio de su fecha local, se agrupan sin depender de la hora del turno y no se descartan si se generan ese mismo día'
);

select * from finish();
rollback;
