begin;

select plan(5);

select has_column(
  'public',
  'appointment_reminders',
  'processing_started_at',
  'reminders track when a worker claimed a row'
);

select has_function(
  'public',
  'claim_due_appointment_reminders',
  array[]::text[],
  'service worker has an atomic claim RPC'
);

select ok(
  not has_function_privilege('anon', 'public.claim_due_appointment_reminders()', 'EXECUTE'),
  'anonymous users cannot claim reminder rows'
);

select ok(
  not has_function_privilege('authenticated', 'public.claim_due_appointment_reminders()', 'EXECUTE'),
  'authenticated users cannot claim reminder rows'
);

select ok(
  has_function_privilege('service_role', 'public.claim_due_appointment_reminders()', 'EXECUTE'),
  'only the server service role can claim reminder rows'
);

select * from finish();
rollback;
