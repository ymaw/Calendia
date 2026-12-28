begin;
select plan(9);

select ok(
  exists (
    select 1 from pg_catalog.pg_class c
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public'
      and c.relname = 'family_notification_preferences'
      and c.relkind = 'r'
      and c.relrowsecurity
  ),
  'las preferencias de notificación familiar tienen RLS habilitado'
);

select ok(
  not has_table_privilege('anon', 'public.family_notification_preferences', 'select')
  and has_table_privilege('authenticated', 'public.family_notification_preferences', 'select')
  and has_any_column_privilege('authenticated', 'public.family_notification_preferences', 'insert')
  and has_any_column_privilege('authenticated', 'public.family_notification_preferences', 'update')
  and not has_table_privilege('authenticated', 'public.family_notification_preferences', 'delete'),
  'solo cuentas autenticadas pueden consultar, aceptar o modificar su consentimiento'
);

select ok(
  not has_column_privilege('authenticated', 'public.family_notification_preferences', 'owner_user_id', 'update')
  and not has_column_privilege('authenticated', 'public.family_notification_preferences', 'recipient_user_id', 'update')
  and has_column_privilege('authenticated', 'public.family_notification_preferences', 'push_enabled', 'update'),
  'el destinatario no puede reasignar la preferencia a otra cuenta o vínculo'
);

select ok(
  exists (
    select 1 from pg_catalog.pg_constraint
    where conname = 'family_notification_preferences_not_self'
      and conrelid = 'public.family_notification_preferences'::regclass
  )
  and exists (
    select 1 from pg_catalog.pg_constraint
    where conname = 'family_notification_preferences_recipient_unique'
      and conrelid = 'public.family_notification_preferences'::regclass
  ),
  'el consentimiento no puede ser propio y existe una sola preferencia por vínculo'
);

select ok(
  exists (
    select 1 from pg_catalog.pg_attribute
    where attrelid = 'public.family_notification_preferences'::regclass
      and attname = 'push_enabled'
      and attnotnull
  )
  and (
    select column_default from information_schema.columns
    where table_schema = 'public'
      and table_name = 'family_notification_preferences'
      and column_name = 'push_enabled'
  ) = 'false',
  'el consentimiento comienza desactivado por defecto'
);

select ok(
  exists (
    select 1 from pg_catalog.pg_constraint
    where conname = 'family_notification_preferences_reminder_advance_days_check'
      and conrelid = 'public.family_notification_preferences'::regclass
  ),
  'el plazo individual anticipado queda limitado entre 1 y 30 días'
);

select ok(
  exists (
    select 1 from pg_catalog.pg_policies
    where schemaname = 'public'
      and tablename = 'family_notification_preferences'
      and policyname = 'family_notification_preferences_select_recipient'
      and qual like '%recipient_user_id%'
      and qual like '%has_family_permission%'
  )
  and exists (
    select 1 from pg_catalog.pg_policies
    where schemaname = 'public'
      and tablename = 'family_notification_preferences'
      and policyname = 'family_notification_preferences_insert_recipient'
      and with_check like '%recipient_user_id%'
      and with_check like '%has_family_permission%'
  ),
  'solo el destinatario con acceso delegado activo puede consultar o crear su consentimiento'
);

select ok(
  exists (
    select 1 from pg_catalog.pg_policies
    where schemaname = 'public'
      and tablename = 'family_notification_preferences'
      and policyname = 'family_notification_preferences_update_recipient'
      and cmd = 'UPDATE'
      and qual like '%recipient_user_id%'
      and qual like '%has_family_permission%'
      and with_check like '%recipient_user_id%'
      and with_check like '%has_family_permission%'
  ),
  'la actualización exige que el destinatario conserve el acceso delegado activo'
);

select ok(
  exists (
    select 1 from pg_catalog.pg_trigger
    where tgname = 'family_notification_preferences_set_updated_at'
      and tgrelid = 'public.family_notification_preferences'::regclass
      and not tgisinternal
  ),
  'la fecha de actualización se mantiene automáticamente'
);

select * from finish();
rollback;
