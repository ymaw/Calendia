<script lang="ts">
  import { onMount } from 'svelte';
  import { supabase, isSupabaseConfigured } from './lib/supabase';
  import { isPushSubscriptionRegistered, registerPushSubscription, unregisterPushSubscription } from './lib/push';
  import { offlineAppointments, type PendingAppointmentOperation } from './lib/offline';
  import { persistAppointmentLocally, syncPendingAppointments } from './lib/appointment-sync';
  import { withAccountLock } from './lib/account-lock';
  import { isSessionExpired, latestActivityTimestamp, SESSION_IDLE_TIMEOUT_MS } from './lib/session-policy';
  import type { Session } from '@supabase/supabase-js';

  type Theme = 'light' | 'dark';
  type AuthMode = 'login' | 'signup' | 'forgot' | 'update-password';

  let theme = $state<Theme>('light');
  type ZoomLevel = '100' | '110' | '125' | '150';
  let zoomLevel = $state<ZoomLevel>('100');
  let showPreferences = $state(false);
  let reminderPushEnabled = $state(false);
  let reminderAdvanceEnabled = $state(true);
  let reminderAdvanceDays = $state('5');
  let reminderOneDay = $state(true);
  let notificationPermission = $state<NotificationPermission>('default');
  let notificationSaving = $state(false);
  let notificationPreferencesLoaded = $state(false);
  let notificationPreferencesError = $state('');
  let notificationSaveFeedback = $state('');
  let pushSubscriptionRegistered = $state(false);
  let pushRegistrationError = $state('');
  let pushServiceStatus = $state<'checking' | 'ready' | 'unavailable' | 'unsupported'>('checking');
  let pushServiceMessage = $state('');
  let mode = $state<AuthMode>('login');
  let email = $state('');
  let password = $state('');
  let keepSessionSignedIn = $state(false);
  let rememberCredentials = $state(false);
  let lastActivityAt = Date.now();
  let lastActivityWriteAt = 0;
  let idleTimer: number | undefined;
  let sessionEnding = false;
  let confirmPassword = $state('');
  let showPassword = $state(false);
  let busy = $state(false);
  let session = $state<Session | null>(null);
  let message = $state('');
  let messageType = $state<'success' | 'error' | 'info'>('info');
  type ConfirmationRequest = { title: string; message: string; confirmLabel: string; destructive?: boolean };
  let confirmationRequest = $state<ConfirmationRequest | null>(null);
  let confirmationResolver: ((confirmed: boolean) => void) | null = null;

  function requestConfirmation(request: ConfirmationRequest): Promise<boolean> {
    return new Promise((resolve) => {
      confirmationResolver = resolve;
      confirmationRequest = request;
    });
  }

  function settleConfirmation(confirmed: boolean) {
    const resolve = confirmationResolver;
    confirmationResolver = null;
    confirmationRequest = null;
    resolve?.(confirmed);
  }


  function applyZoom(nextZoom: ZoomLevel) {
    zoomLevel = nextZoom;
    document.documentElement.style.fontSize = `${nextZoom}%`;
    try { localStorage.setItem('calendia-zoom', nextZoom); } catch { /* Se conserva en memoria. */ }
  }

  async function loadNotificationPreferences() {
    if (!supabase || !session) return;
    const { data, error } = await supabase
      .from('notification_preferences')
      .select('push_enabled, reminder_advance_enabled, reminder_advance_days, reminder_1_day_enabled')
      .eq('owner_user_id', session.user.id)
      .is('family_member_id', null)
      .maybeSingle();
    if (error) {
      notificationPreferencesError = 'No pudimos cargar las preferencias de notificación. Podés seguir usando la agenda.';
      notificationPreferencesLoaded = false;
      return;
    }
    reminderPushEnabled = data?.push_enabled ?? false;
    reminderAdvanceEnabled = data?.reminder_advance_enabled ?? true;
    reminderAdvanceDays = String(data?.reminder_advance_days ?? 5);
    reminderOneDay = data?.reminder_1_day_enabled ?? true;
    notificationPreferencesError = '';
    notificationPreferencesLoaded = true;
  }

  async function saveNotificationPreferences() {
    if (!supabase || !session || notificationSaving) return;
    notificationSaving = true;
    notificationPreferencesError = '';
    notificationSaveFeedback = '';
    try {
      if (reminderPushEnabled && !pushSubscriptionRegistered) {
        notificationPreferencesError = 'Primero registrá este dispositivo para poder activar los recordatorios.';
        return;
      }
      const { data: existing, error: lookupError } = await supabase
        .from('notification_preferences')
        .select('id')
        .eq('owner_user_id', session.user.id)
        .is('family_member_id', null)
        .maybeSingle();
      if (lookupError) throw lookupError;
      const advanceDays = Number(reminderAdvanceDays);
      if (!Number.isInteger(advanceDays) || advanceDays < 1 || advanceDays > 30) {
        notificationPreferencesError = 'Elegí entre 1 y 30 días para el recordatorio anticipado.';
        return;
      }
      const values = {
        owner_user_id: session.user.id,
        family_member_id: null,
        push_enabled: reminderPushEnabled,
        reminder_advance_enabled: reminderAdvanceEnabled,
        reminder_advance_days: advanceDays,
        reminder_1_day_enabled: reminderOneDay
      };
      const result = existing?.id
        ? await supabase.from('notification_preferences').update(values).eq('id', existing.id)
        : await supabase.from('notification_preferences').insert(values);
      if (result.error) throw result.error;
      notificationPreferencesLoaded = true;
      notificationSaveFeedback = `Cambios guardados correctamente. ${new Intl.DateTimeFormat('es-AR', { dateStyle: 'short', timeStyle: 'short' }).format(new Date())}`;
      notify('Guardamos tus preferencias de recordatorios.', 'success');
    } catch {
      notificationPreferencesError = 'No pudimos guardar los cambios. Revisá tu conexión e intentá nuevamente.';
      notify(notificationPreferencesError, 'error');
    } finally {
      notificationSaving = false;
    }
  }

  function delegatedNotificationMembers(): FamilyMember[] {
    const currentUserId = session?.user.id;
    if (!currentUserId) return [];
    return familyMembers.filter((member) =>
      member.owner_user_id !== currentUserId &&
      member.is_active &&
      myFamilyAccess.some((grant) =>
        grant.owner_user_id === member.owner_user_id &&
        grant.family_member_id === member.id &&
        grant.can_view
      )
    );
  }

  function familyNotificationPreference(familyMemberId: string): FamilyNotificationPreference {
    return familyNotificationPreferences.find((item) => item.family_member_id === familyMemberId) ?? {
      id: null,
      owner_user_id: familyMembers.find((member) => member.id === familyMemberId)?.owner_user_id ?? '',
      family_member_id: familyMemberId,
      recipient_user_id: session?.user.id ?? '',
      push_enabled: false,
      reminder_advance_enabled: true,
      reminder_advance_days: 5,
      reminder_1_day_enabled: true
    };
  }

  async function loadFamilyNotificationPreferences() {
    if (!supabase || !session) return;
    const recipientUserId = session.user.id;
    familyNotificationPreferencesLoading = true;
    familyNotificationPreferencesError = '';
   
    try {
      const delegatedMembers = delegatedNotificationMembers();
      if (delegatedMembers.length === 0) {
        familyNotificationPreferences = [];
        familyNotificationPreferencesAvailable = true;
        return;
      }
      const { data, error } = await supabase
        .from('family_notification_preferences')
        .select('id, owner_user_id, family_member_id, recipient_user_id, push_enabled, reminder_advance_enabled, reminder_advance_days, reminder_1_day_enabled')
        .eq('recipient_user_id', recipientUserId);
      if (error) {
        if (session?.user.id === recipientUserId) {
          familyNotificationPreferencesAvailable = false;
          familyNotificationPreferences = [];
          familyNotificationPreferencesError = 'La configuración de avisos para familiares todavía no está habilitada en la base de datos de este entorno.';
        }
        return;
      }
      if (session?.user.id !== recipientUserId) return;
      const allowedIds = new Set(delegatedMembers.map((member) => member.id));
      familyNotificationPreferences = ((data ?? []) as FamilyNotificationPreference[])
        .filter((item) => allowedIds.has(item.family_member_id));
      familyNotificationPreferencesAvailable = true;
    } catch {
      if (session?.user.id === recipientUserId) {
        familyNotificationPreferencesError = 'No pudimos cargar las preferencias de avisos familiares.';
      }
    } finally {
      familyNotificationPreferencesLoading = false;
    }
  }

  async function saveFamilyNotificationPreference(
    familyMemberId: string,
    changes: Partial<Pick<FamilyNotificationPreference, 'push_enabled' | 'reminder_advance_enabled' | 'reminder_advance_days' | 'reminder_1_day_enabled'>>
  ) {
    if (!supabase || !session || familyNotificationSavingId) return;
    const recipientUserId = session.user.id;
    const member = delegatedNotificationMembers().find((item) => item.id === familyMemberId);
    if (!member) {
      familyNotificationPreferencesError = 'Ya no tenés acceso a los turnos de este familiar. Actualizá la agenda.';
      return;
    }
    if (changes.push_enabled === true && !pushSubscriptionRegistered) {
      familyNotificationPreferencesError = 'Primero registrá este dispositivo para recibir avisos de familiares.';
      return;
    }
    const current = familyNotificationPreference(familyMemberId);
    const next = { ...current, ...changes };
    if (!Number.isInteger(next.reminder_advance_days) || next.reminder_advance_days < 1 || next.reminder_advance_days > 30) {
      familyNotificationPreferencesError = 'Elegí entre 1 y 30 días para el recordatorio anticipado.';
      return;
    }
    familyNotificationSavingId = familyMemberId;
    familyNotificationPreferencesError = '';
    notificationSaveFeedback = '';
    try {
      const values = {
        push_enabled: next.push_enabled,
        reminder_advance_enabled: next.reminder_advance_enabled,
        reminder_advance_days: next.reminder_advance_days,
        reminder_1_day_enabled: next.reminder_1_day_enabled
      };
      const result = current.id
        ? await supabase.from('family_notification_preferences')
            .update(values)
            .eq('id', current.id)
            .select('id, owner_user_id, family_member_id, recipient_user_id, push_enabled, reminder_advance_enabled, reminder_advance_days, reminder_1_day_enabled')
            .maybeSingle()
        : await supabase.from('family_notification_preferences')
            .insert({
              owner_user_id: member.owner_user_id,
              family_member_id: member.id,
              recipient_user_id: recipientUserId,
              ...values
            })
            .select('id, owner_user_id, family_member_id, recipient_user_id, push_enabled, reminder_advance_enabled, reminder_advance_days, reminder_1_day_enabled')
            .maybeSingle();
      if (result.error || !result.data) throw result.error ?? new Error('No se pudo guardar el consentimiento.');
      if (session?.user.id !== recipientUserId) return;
      const saved = result.data as FamilyNotificationPreference;
      familyNotificationPreferences = [
        ...familyNotificationPreferences.filter((item) => item.family_member_id !== familyMemberId),
        saved
      ];
      notificationSaveFeedback = 'Se guardaron las preferencias de avisos familiares.';
    } catch {
      familyNotificationPreferencesError = 'No pudimos guardar estos cambios. Revisá tu conexión y volvé a intentarlo.';
    } finally {
      familyNotificationSavingId = '';
    }
  }

  async function loadPushServiceAvailability() {
    if (!('Notification' in window) || !('serviceWorker' in navigator)
      || !('PushManager' in window) || !window.isSecureContext) {
      pushServiceStatus = 'unsupported';
      pushServiceMessage = 'Este dispositivo no admite notificaciones push seguras.';
      return;
    }

    try {
      const response = await fetch('/api/push-config', {
        headers: { Accept: 'application/json' },
        cache: 'no-store'
      });
      const config = await response.json() as { publicKey?: string; error?: string };
      if (!response.ok || !config.publicKey) {
        pushServiceStatus = 'unavailable';
        pushServiceMessage = config.error || 'El servicio de notificaciones todavía no está habilitado en este entorno.';
        return;
      }
      pushServiceStatus = 'ready';
      pushServiceMessage = '';
    } catch {
      pushServiceStatus = 'unavailable';
      pushServiceMessage = 'No pudimos comprobar la disponibilidad del servicio de notificaciones. Revisá tu conexión e intentá nuevamente.';
    }
  }

  async function openPreferences() {
    showPreferences = true;
    pushRegistrationError = '';
    pushServiceStatus = 'checking';
    pushServiceMessage = '';
    notificationPermission = 'Notification' in window ? Notification.permission : 'denied';
    if (!session) return;
    const availabilityCheck = loadPushServiceAvailability();
    try {
      if (familyMembers.length === 0) await loadFamilyMembers(session.user.id);
    } catch {
      familyNotificationPreferencesError = 'No pudimos consultar los perfiles familiares compartidos.';
    }
    await Promise.all([loadNotificationPreferences(), loadFamilyNotificationPreferences(), availabilityCheck]);
    try {
      pushSubscriptionRegistered = await isPushSubscriptionRegistered(supabase!, session.user.id);
    } catch {
      pushSubscriptionRegistered = false;
    }
  }

  async function requestNotificationPermission() {
    if (!supabase || !session) return;
    pushRegistrationError = '';
    if (pushServiceStatus !== 'ready') {
      pushRegistrationError = pushServiceMessage || 'El servicio de notificaciones todavía no está disponible.';
      return;
    }
    if (!('Notification' in window)) {
      pushRegistrationError = 'Este dispositivo no admite notificaciones push.';
      return;
    }
    try {
      // Pedir permiso directamente desde el gesto del usuario, antes de cualquier await.
      // Algunos sistemas, especialmente en PWA móviles, pierden la activación transitoria
      // si se realiza una consulta de red antes de Notification.requestPermission().
      const permissionRequest = Notification.permission === 'granted'
        ? null
        : Notification.requestPermission();
      notificationPermission = permissionRequest
        ? await permissionRequest
        : Notification.permission;

      if (notificationPermission !== 'granted') {
        pushRegistrationError = notificationPermission === 'denied'
          ? 'Las notificaciones están bloqueadas. Podés habilitarlas desde los ajustes de permisos de tu dispositivo.'
          : 'No se concedió el permiso para recibir notificaciones.';
        return;
      }
      await registerPushSubscription(supabase, session.user.id);
      pushSubscriptionRegistered = true;
      pushRegistrationError = '';
      notify('Este dispositivo quedó registrado para recibir recordatorios de Calendia.', 'success');
    } catch (error) {
      pushSubscriptionRegistered = false;
      const detail = error instanceof Error ? error.message : '';
      pushRegistrationError = detail || 'No pudimos registrar este dispositivo. Intentá nuevamente.';
    }
  }

  function applyTheme(nextTheme: Theme) {
    theme = nextTheme;
    document.documentElement.dataset.theme = nextTheme;
    document.documentElement.style.colorScheme = nextTheme;
    try {
      localStorage.setItem('calendia-theme', nextTheme);
    } catch {
      // La app sigue funcionando si el almacenamiento local no está disponible.
    }
  }

  function notify(text: string, type: 'success' | 'error' | 'info' = 'info') {
    message = text;
    messageType = type;
  }

  function signupErrorMessage(error: { code?: string; message?: string; status?: number }) {
    const code = error.code?.toLowerCase() ?? '';
    const detail = error.message?.toLowerCase() ?? '';

    if (code.includes('weak_password') || detail.includes('password') && (detail.includes('weak') || detail.includes('strength'))) {
      return 'La contraseña no cumple los requisitos de seguridad. Elegí una de al menos 8 caracteres.';
    }
    if (code.includes('email_address_invalid') || detail.includes('invalid email')) {
      return 'Revisá que la dirección de correo esté escrita correctamente.';
    }
    if (code.includes('over_email_send_rate_limit') || detail.includes('rate limit') || detail.includes('too many requests')) {
      return 'Se solicitaron demasiados correos en poco tiempo. Esperá unos minutos antes de volver a intentarlo.';
    }
    if (detail.includes('unauthorized ip address') || detail.includes('525')) {
      return 'El servicio de correo rechazó la conexión por una restricción de IP autorizadas en Brevo. Estamos revisando la configuración del envío; por ahora no vuelvas a intentar el registro.';
    }
    if (detail.includes('confirmation') && (detail.includes('email') || detail.includes('mail')) && (detail.includes('send') || detail.includes('smtp'))) {
      return 'La cuenta no pudo completar el envío del correo de confirmación. Esperá un momento y volvé a intentarlo; si persiste, tendremos que revisar el servicio de correo.';
    }
    if (code.includes('signup_disabled') || detail.includes('signups not allowed')) {
      return 'El registro de nuevas cuentas está temporalmente deshabilitado. Intentá más tarde.';
    }
    if (code.includes('user_already_exists') || code.includes('email_exists')) {
      return 'No pudimos crear la cuenta con esos datos. Si ya tenés una cuenta, probá iniciar sesión o recuperar tu contraseña.';
    }
    return 'No pudimos crear la cuenta. Revisá el correo y los requisitos de la contraseña. Si el problema continúa, vamos a necesitar revisar el error del servicio.';
  }

  let passwordRequirements = $derived([
    { label: 'Al menos 8 caracteres', met: password.length >= 8 },
    { label: '12 caracteres o más (recomendado)', met: password.length >= 12 },
    { label: 'Mayúsculas y minúsculas', met: /[a-z]/.test(password) && /[A-Z]/.test(password) },
    { label: 'Al menos un número', met: /[0-9]/.test(password) },
    { label: 'Al menos un símbolo', met: /[^A-Za-z0-9]/.test(password) }
  ]);
  let passwordStrength = $derived.by(() => {
    const score = passwordRequirements.filter((item) => item.met).length;
    const levels = ['Sin evaluar', 'Muy débil', 'Débil', 'Aceptable', 'Fuerte', 'Muy fuerte'];
    return { score, label: password.length === 0 ? 'Sin evaluar' : levels[score], percent: score * 20 };
  });

  function changeMode(nextMode: AuthMode) {
    mode = nextMode;
    password = '';
    confirmPassword = '';
    showPassword = false;
    notify('');
  }

  function readLastActivity(): number {
    let stored = 0;
    try {
      stored = Number(localStorage.getItem('calendia-last-activity'));
    } catch {
      // Se utiliza el valor en memoria si el almacenamiento no está disponible.
    }
    return latestActivityTimestamp(stored, lastActivityAt);
  }

  function hasStoredLastActivity(): boolean {
    try { return Number(localStorage.getItem('calendia-last-activity')) > 0; }
    catch { return false; }
  }

  function recordActivity() {
    if (!session || keepSessionSignedIn) return;
    // Una interacción posterior al vencimiento no debe reactivar una sesión caducada.
    if (isSessionExpired(false, readLastActivity())) {
      void expireIdleSession();
      return;
    }
    const now = Date.now();
    lastActivityAt = now;
    if (now - lastActivityWriteAt < 15000) return;
    lastActivityWriteAt = now;
    try { localStorage.setItem('calendia-last-activity', String(now)); } catch { /* El temporizador sigue activo en memoria. */ }
  }

  function saveLoginPreferences() {
    try {
      localStorage.setItem('calendia-keep-session', String(keepSessionSignedIn));
      localStorage.setItem('calendia-remember-credentials', String(rememberCredentials));
      if (rememberCredentials) localStorage.setItem('calendia-remembered-email', email.trim());
      else localStorage.removeItem('calendia-remembered-email');
    } catch {
      notify('No pudimos guardar tus preferencias en este dispositivo.', 'info');
    }
  }

  async function expireIdleSession() {
    if (!supabase || !session || busy) return;
    busy = true;
    sessionEnding = true;
    const ownerUserId = session.user.id;
    try {
      const result = await withAccountLock(ownerUserId, 'sync', () =>
        supabase!.auth.signOut({ scope: 'local' })
      );
      const { error } = result;
      if (error) {
        notify('No pudimos cerrar la sesión por inactividad. Volvé a intentarlo.', 'error');
        return;
      }
      try { localStorage.removeItem('calendia-last-activity'); } catch { /* Ignorado. */ }
      password = '';
      appointments = [];
      familyMembers = [];
      myFamilyAccess = [];
      formFamilyMemberId = '';
      labelMenuAppointmentId = null;
      labelMenuKind = null;
      pendingConflicts = [];
      syncPendingCount = 0;
      syncConflictCount = 0;
      notify('Cerramos tu sesión después de una hora sin actividad. Tus cambios offline cifrados siguen guardados en este dispositivo.', 'info');
    } finally {
      sessionEnding = false;
      busy = false;
    }
  }

  onMount(() => {
    let savedTheme: string | null = null;
    try {
      savedTheme = localStorage.getItem('calendia-theme');
      const savedZoom = localStorage.getItem('calendia-zoom');
      if (savedZoom === '100' || savedZoom === '110' || savedZoom === '125' || savedZoom === '150') {
        applyZoom(savedZoom);
      }
      notificationPermission = 'Notification' in window ? Notification.permission : 'denied';
      const storedLastActivity = Number(localStorage.getItem('calendia-last-activity'));
      if (Number.isFinite(storedLastActivity) && storedLastActivity > 0) {
        lastActivityAt = storedLastActivity;
        lastActivityWriteAt = storedLastActivity;
      }
      keepSessionSignedIn = localStorage.getItem('calendia-keep-session') === 'true';
      rememberCredentials = localStorage.getItem('calendia-remember-credentials') === 'true';
      if (rememberCredentials) email = localStorage.getItem('calendia-remembered-email') ?? '';
    } catch {
      // Se utiliza la preferencia del sistema.
    }
    const prefersDark = window.matchMedia('(prefers-color-scheme: dark)').matches;
    applyTheme(savedTheme === 'light' || savedTheme === 'dark' ? savedTheme : prefersDark ? 'dark' : 'light');
    const invitationHash = new URLSearchParams(window.location.hash.replace(/^#/, ''));
    const invitationToken = new URLSearchParams(window.location.search).get('family_invitation')
      ?? invitationHash.get('family_invitation') ?? '';
    if (/^[0-9a-f]{64}$/i.test(invitationToken)) pendingFamilyInvitationToken = invitationToken.toLowerCase();
    if (!supabase) return;

    void supabase.auth.getSession().then(({ data, error }) => {
      if (error || !data.session) return;
      session = data.session;
      void loadNotificationPreferences();
      if (pendingFamilyInvitationToken) void acceptPendingFamilyInvitation();
      if (isSessionExpired(keepSessionSignedIn, readLastActivity())) {
        void expireIdleSession();
      } else if (!keepSessionSignedIn && !hasStoredLastActivity()) {
        recordActivity();
      }
    });

    const { data: authListener } = supabase.auth.onAuthStateChange((event, nextSession) => {
      session = nextSession;
      if (nextSession) void loadNotificationPreferences();
      else { notificationPreferencesLoaded = false; reminderPushEnabled = false; reminderAdvanceEnabled = true; reminderAdvanceDays = '5'; reminderOneDay = true; familyNotificationPreferences = []; familyNotificationPreferencesAvailable = null; familyNotificationPreferencesError = ''; familyNotificationPreferencesLoading = false; familyNotificationSavingId = ''; }
      if (nextSession && pendingFamilyInvitationToken) void acceptPendingFamilyInvitation();
      if (nextSession && !keepSessionSignedIn && !hasStoredLastActivity()) recordActivity();
      if (event === 'PASSWORD_RECOVERY') {
        email = nextSession?.user.email ?? email;
        changeMode('update-password');
        notify('Elegí una contraseña nueva para tu cuenta.', 'info');
      }
    });

    const handleActivity = () => recordActivity();
    const handleStorage = (event: StorageEvent) => {
      if (event.key === 'calendia-last-activity' && event.newValue) {
        lastActivityAt = latestActivityTimestamp(Number(event.newValue), lastActivityAt);
      }
    };
    const handleOnline = () => {
      connectionOnline = true;
      if (session) void loadAppointments();
    };
    const handleOffline = () => {
      connectionOnline = false;
      // Los turnos delegados son online-only: no conservarlos visibles ni
      // permitir que queden disponibles desde memoria al perder conexión.
      appointments = appointments.filter((item) => item.owner_user_id === session?.user.id);
      familyMembers = familyMembers.filter((member) => member.owner_user_id === session?.user.id);
      myFamilyAccess = [];
      stateHistory = [];
      stateHistoryError = '';
      if (selectedFamilyMemberId && !familyMembers.some((member) => member.id === selectedFamilyMemberId)) {
        selectedFamilyMemberId = '';
      }
      familyAccessRecords = [];
      agendaNotice = 'Perdiste la conexión. Los turnos compartidos no están disponibles sin conexión; tus turnos propios siguen disponibles.';
    };
    window.addEventListener('pointerdown', handleActivity, { passive: true });
    window.addEventListener('keydown', handleActivity);
    window.addEventListener('touchstart', handleActivity, { passive: true });
    window.addEventListener('scroll', handleActivity, { passive: true });
    window.addEventListener('focus', handleActivity);
    window.addEventListener('storage', handleStorage);
    window.addEventListener('online', handleOnline);
    window.addEventListener('offline', handleOffline);
    idleTimer = window.setInterval(() => {
      if (session && isSessionExpired(keepSessionSignedIn, readLastActivity())) {
        void expireIdleSession();
      }
    }, Math.min(15000, SESSION_IDLE_TIMEOUT_MS / 4));

    return () => {
      authListener.subscription.unsubscribe();
      window.removeEventListener('pointerdown', handleActivity);
      window.removeEventListener('keydown', handleActivity);
      window.removeEventListener('touchstart', handleActivity);
      window.removeEventListener('scroll', handleActivity);
      window.removeEventListener('focus', handleActivity);
      window.removeEventListener('storage', handleStorage);
      window.removeEventListener('online', handleOnline);
      window.removeEventListener('offline', handleOffline);
      if (idleTimer !== undefined) window.clearInterval(idleTimer);
    };
  });

  async function handleSubmit(event: SubmitEvent) {
    event.preventDefault();
    if (!supabase || busy) return;

    notify('');
    busy = true;
    try {
      if (mode === 'login') {
        const { error } = await supabase.auth.signInWithPassword({ email: email.trim(), password });
        if (error) notify('No pudimos iniciar sesión. Revisá el correo y la contraseña e intentá nuevamente.', 'error');
        else {
          saveLoginPreferences();
          lastActivityAt = Date.now();
          lastActivityWriteAt = lastActivityAt;
          try { localStorage.setItem('calendia-last-activity', String(lastActivityAt)); } catch { /* Temporizador en memoria. */ }
        }
      } else if (mode === 'signup') {
        if (password.length < 8) {
          notify('La contraseña debe tener al menos 8 caracteres.', 'error');
          return;
        }
        if (password !== confirmPassword) {
          notify('Las contraseñas no coinciden.', 'error');
          return;
        }
        const { data, error } = await supabase.auth.signUp({
          email: email.trim(),
          password,
          options: { emailRedirectTo: pendingFamilyInvitationToken ? window.location.href : window.location.origin },
        });
        if (error) {
          notify(signupErrorMessage(error), 'error');
        } else if (!data.session) {
          changeMode('login');
          notify('La solicitud se procesó. Si el correo es válido, te enviamos un enlace para confirmar tu dirección. Revisá también spam.', 'success');
        } else {
          notify('Tu cuenta se creó correctamente. Ya podés continuar.', 'success');
        }
      } else if (mode === 'forgot') {
        const { error } = await supabase.auth.resetPasswordForEmail(email.trim(), {
          redirectTo: window.location.origin,
        });
        if (error) {
          notify('No pudimos procesar la solicitud. Intentá nuevamente más tarde.', 'error');
        } else {
          notify('Si existe una cuenta con ese correo, vas a recibir un enlace para restablecer la contraseña.', 'success');
        }
      } else {
        if (password.length < 8) {
          notify('La contraseña debe tener al menos 8 caracteres.', 'error');
          return;
        }
        if (password !== confirmPassword) {
          notify('Las contraseñas no coinciden.', 'error');
          return;
        }
        const { error } = await supabase.auth.updateUser({ password });
        if (error) {
          notify('No pudimos actualizar la contraseña. Volvé a abrir el enlace de recuperación e intentá otra vez.', 'error');
        } else {
          const { error: signOutError } = await supabase.auth.signOut();
          if (signOutError) {
            notify('La contraseña se actualizó, pero no pudimos cerrar la sesión automáticamente. Cerrá sesión manualmente antes de continuar.', 'info');
          } else {
            changeMode('login');
            notify('Tu contraseña se actualizó. Ya podés iniciar sesión.', 'success');
          }
        }
      }
    } catch {
      notify('No pudimos conectar con el servicio. Revisá tu conexión e intentá nuevamente.', 'error');
    } finally {
      busy = false;
    }
  }

  async function signOut() {
    if (!supabase || busy || savingAppointment) return;
    busy = true;
    sessionEnding = true;
    appointmentLoadSequence += 1;
    const ownerUserId = session?.user.id;
    try {
      let error: Error | null = null;
      if (ownerUserId) {
        const pending = await offlineAppointments.listPending(ownerUserId);
        if (pending.length && !(await requestConfirmation({
          title: 'Cerrar sesión',
          message: `Tenés ${pending.length} cambio(s) pendiente(s) de sincronización. Si cerrás sesión ahora, se eliminarán de este dispositivo. ¿Querés continuar?`,
          confirmLabel: 'Cerrar sesión',
          destructive: true
        }))) return;
        // Mantenemos ambos bloqueos hasta que Supabase confirme el cierre.
        // Las escrituras que esperaban el bloqueo comprobarán que la sesión siga activa.
        const result = await withAccountLock(ownerUserId, 'sync', () =>
          withAccountLock(ownerUserId, 'storage', async () => {
            // Unlink this browser before ending the account session. If remote cleanup
            // fails, unsubscribe locally so this shared device cannot keep receiving pushes.
            try {
              await unregisterPushSubscription(supabase!, ownerUserId);
            } catch {
              if ('serviceWorker' in navigator) {
                const registration = await navigator.serviceWorker.getRegistration('/');
                const subscription = await registration?.pushManager.getSubscription();
                await subscription?.unsubscribe().catch(() => false);
              }
            }
            await offlineAppointments.clearAccount(ownerUserId);
            return supabase!.auth.signOut();
          })
        );
        error = result.error;
      } else {
        const result = await supabase.auth.signOut();
        error = result.error;
      }

      if (error) {
        notify('Se eliminaron los datos locales de este dispositivo, pero no pudimos cerrar la sesión. Intentá nuevamente.', 'error');
      } else {
        session = null;
        pushSubscriptionRegistered = false;
        email = '';
        password = '';
        appointments = [];
        pendingConflicts = [];
        syncPendingCount = 0;
        syncConflictCount = 0;
        try { localStorage.removeItem('calendia-last-activity'); } catch { /* Ignorado. */ }
        notify('Cerraste tu sesión correctamente.', 'success');
      }
    } catch {
      notify('No pudimos verificar o eliminar los datos locales de forma segura. La sesión sigue abierta.', 'error');
    } finally {
      sessionEnding = false;
      busy = false;
    }
  }


  type Appointment = {
    id: string;
    title: string;
    category: string | null;
    starts_at: string;
    time_zone: string;
    location: string | null;
    notes: string | null;
    status: 'scheduled' | 'cancelled' | 'completed';
    family_member_id: string | null;
    owner_user_id: string;
    version: number;
    cancelled_at: string | null;
    transport_status: 'none' | 'requested' | 'approved';
    rescheduled_at: string | null;
  };

  type AppointmentStateHistory = {
    id: string;
    appointment_id: string;
    actor_user_id: string | null;
    field: 'status' | 'transport_status' | 'starts_at';
    from_value: string | null;
    to_value: string | null;
    created_at: string;
  };
  type FamilyMember = { id: string; owner_user_id: string; display_name: string; relationship_label: string | null; is_active: boolean };
  let familyMembers = $state<FamilyMember[]>([]);
  type FamilyNotificationPreference = {
    id: string | null;
    owner_user_id: string;
    family_member_id: string;
    recipient_user_id: string;
    push_enabled: boolean;
    reminder_advance_enabled: boolean;
    reminder_advance_days: number;
    reminder_1_day_enabled: boolean;
  };
  let familyNotificationPreferences = $state<FamilyNotificationPreference[]>([]);
  let familyNotificationPreferencesLoading = $state(false);
  let familyNotificationPreferencesAvailable = $state<boolean | null>(null);
  let familyNotificationPreferencesError = $state('');
  let familyNotificationSavingId = $state('');

  type MyFamilyAccess = {
    owner_user_id: string;
    family_member_id: string;
    can_view: boolean;
    can_create: boolean;
    can_update: boolean;
    can_cancel: boolean;
  };
  let myFamilyAccess = $state<MyFamilyAccess[]>([]);
  type FamilyPermission = 'can_view' | 'can_create' | 'can_update' | 'can_cancel';
  function hasFamilyPermission(ownerUserId: string, familyMemberId: string, permission: FamilyPermission): boolean {
    if (ownerUserId === session?.user.id) return true;
    return myFamilyAccess.some((grant) =>
      grant.owner_user_id === ownerUserId &&
      grant.family_member_id === familyMemberId &&
      grant[permission]
    );
  }
  function canAppointment(item: Appointment, permission: FamilyPermission): boolean {
    if (item.owner_user_id === session?.user.id) return true;
    return Boolean(item.family_member_id) &&
      hasFamilyPermission(item.owner_user_id, item.family_member_id!, permission);
  }
  function canSelectAppointmentFamily(member: FamilyMember): boolean {
    if (!member.is_active) return false;
    const currentUserId = session?.user.id;
    if (!currentUserId) return false;
    if (!editingAppointmentId) {
      return member.owner_user_id === currentUserId ||
        hasFamilyPermission(member.owner_user_id, member.id, 'can_create');
    }
    const previous = appointments.find((item) => item.id === editingAppointmentId);
    if (!previous) return member.owner_user_id === currentUserId;
    if (previous.owner_user_id !== currentUserId) {
      return member.owner_user_id === previous.owner_user_id &&
        member.id === previous.family_member_id &&
        hasFamilyPermission(member.owner_user_id, member.id, 'can_update');
    }
    return member.owner_user_id === currentUserId;
  }
  function familyPermissionSummary(member: FamilyMember): string {
    if (member.owner_user_id === session?.user.id) return 'Tu familiar';
    const grant = myFamilyAccess.find((item) =>
      item.owner_user_id === member.owner_user_id && item.family_member_id === member.id
    );
    if (!grant) return 'Acceso compartido';
    const permissions = [
      grant.can_view ? 'Consultar' : '',
      grant.can_create ? 'Crear' : '',
      grant.can_update ? 'Modificar' : '',
      grant.can_cancel ? 'Cancelar' : ''
    ].filter(Boolean);
    return permissions.length ? 'Compartido contigo · ' + permissions.join(', ') : 'Acceso compartido';
  }
  let showFamilyManager = $state(false);
  let selectedFamilyMemberId = $state('');
  let newFamilyName = $state('');
  let familyBusy = $state(false);
  let familyError = $state('');
  type FamilyAccessRecord = {
    record_kind: 'invitation' | 'grant';
    record_id: string;
    invited_email: string | null;
    member_user_id: string | null;
    can_view: boolean;
    can_create: boolean;
    can_update: boolean;
    can_cancel: boolean;
    created_at: string;
    expires_at: string | null;
    accepted_at: string | null;
    revoked_at: string | null;
  };
  let inviteEmail = $state('');
  let selectedInviteFamilyId = $state('');
  let inviteCanView = $state(true);
  let inviteCanCreate = $state(false);
  let inviteCanUpdate = $state(false);
  let inviteCanCancel = $state(false);
  let inviteBusy = $state(false);
  let inviteError = $state('');
  let familyAccessRecords = $state<FamilyAccessRecord[]>([]);
  let pendingFamilyInvitationToken = $state('');
  let acceptingFamilyInvitation = false;
  let lastInvitationAttemptUserId = '';
  let appointments = $state<Appointment[]>([]);
  let appointmentsOwnerId: string | null = null;
  let appointmentLoadSequence = 0;
  let loadingAppointments = $state(false);
  let agendaError = $state('');
  let agendaNotice = $state('');
  let visibleMonth = $state(new Date(new Date().getFullYear(), new Date().getMonth(), 1));
  let selectedDate = $state(toDateInput(new Date()));
  let showAppointmentForm = $state(false);
  let editingAppointmentId = $state<string | null>(null);
  let isReschedulingAppointment = $state(false);
  let formTitle = $state('');
  let formCategory = $state('');
  let formDate = $state(toDateInput(new Date()));
  let formDateManual = $state('');
  let showAppointmentDatePicker = $state(false);
  let showTimePicker = $state(false);
  const timePickerHours = Array.from({ length: 24 }, (_, hour) => String(hour).padStart(2, '0'));
  const timePickerMinutes = Array.from({ length: 60 }, (_, minute) => String(minute).padStart(2, '0'));
  let appointmentDatePickerMonth = $state(new Date(new Date().getFullYear(), new Date().getMonth(), 1));
  let formTime = $state('09:00');
  let formLocation = $state('');
  let formNotes = $state('');
  let formFamilyMemberId = $state('');
  let labelMenuAppointmentId = $state<string | null>(null);
  let labelMenuKind = $state<'transport' | 'state' | null>(null);
  let savingAppointment = $state(false);
  let showHistory = $state(false);
  let stateHistory = $state<AppointmentStateHistory[]>([]);
  let stateHistoryLoading = $state(false);
  let stateHistoryError = $state('');
  let showCalendar = $state(false);
  let syncPendingCount = $state(0);
  let syncConflictCount = $state(0);
  let pendingConflicts = $state<PendingAppointmentOperation[]>([]);
  let connectionOnline = $state(typeof navigator === 'undefined' ? true : navigator.onLine);

  async function loadFamilyMembers(ownerUserId: string) {
    if (!supabase) return;
    const { data, error } = await supabase.from('family_members')
      .select('id,owner_user_id,display_name,relationship_label,is_active')
      .eq('is_active', true).order('display_name', { ascending: true });
    if (error) throw error;
    const { data: accessRows, error: accessError } = await supabase.rpc('list_my_family_access');
    if (accessError) {
      // Compatibilidad con el proyecto remoto mientras la migración delegada
      // siga pendiente de autorización: conserva los familiares propios y
      // no habilita permisos compartidos si el RPC todavía no existe.
      if (accessError.code === 'PGRST202' || accessError.code === '42883') {
        myFamilyAccess = [];
      } else {
        throw accessError;
      }
    }
    if (session?.user.id === ownerUserId) {
      familyMembers = (data ?? []) as FamilyMember[];
      if (!accessError) myFamilyAccess = (accessRows ?? []) as MyFamilyAccess[];
      const ownedActiveMembers = familyMembers.filter((member) =>
        member.owner_user_id === ownerUserId && member.is_active
      );
      if (!ownedActiveMembers.some((member) => member.id === selectedInviteFamilyId)) {
        selectedInviteFamilyId = ownedActiveMembers[0]?.id ?? '';
        familyAccessRecords = [];
        if (selectedInviteFamilyId) void loadFamilyAccess(selectedInviteFamilyId);
      }
      if (selectedFamilyMemberId && !familyMembers.some((member) => member.id === selectedFamilyMemberId)) {
        selectedFamilyMemberId = '';
      }
    }
  }

  async function loadFamilyAccess(familyMemberId: string) {
    const ownerUserId = session?.user.id;
    if (!supabase || !ownerUserId || !familyMemberId) {
      familyAccessRecords = [];
      return;
    }
    if (!familyMembers.some((member) => member.id === familyMemberId && member.owner_user_id === ownerUserId)) {
      familyAccessRecords = [];
      return;
    }
    inviteError = '';
    const { data, error } = await supabase.rpc('list_family_access', {
      p_owner_user_id: ownerUserId,
      p_family_member_id: familyMemberId,
    });
    if (error) {
      inviteError = 'No pudimos cargar los accesos de este familiar.';
      familyAccessRecords = [];
      return;
    }
    familyAccessRecords = (data ?? []) as FamilyAccessRecord[];
  }

  async function sendFamilyInvitation(event: SubmitEvent) {
    event.preventDefault();
    if (!session || inviteBusy || !selectedInviteFamilyId) return;
    inviteBusy = true;
    inviteError = '';
    try {
      const response = await fetch('/api/family-invitations', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Authorization: `Bearer ${session.access_token}`,
        },
        body: JSON.stringify({
          family_member_id: selectedInviteFamilyId,
          email: inviteEmail.trim(),
          can_view: inviteCanView,
          can_create: inviteCanCreate,
          can_update: inviteCanUpdate,
          can_cancel: inviteCanCancel,
        }),
      });
      const result = await response.json() as { error?: string; message?: string };
      if (!response.ok) throw new Error(result.error || 'No pudimos enviar la invitación.');
      agendaNotice = result.message || 'Enviamos la invitación por correo.';
      inviteEmail = '';
      await loadFamilyAccess(selectedInviteFamilyId);
    } catch (error) {
      inviteError = error instanceof Error ? error.message : 'No pudimos enviar la invitación. Intentá nuevamente.';
    } finally {
      inviteBusy = false;
    }
  }

  async function revokeFamilyAccess(record: FamilyAccessRecord) {
    if (!supabase || !session || inviteBusy) return;
    const description = record.record_kind === 'invitation'
      ? `la invitación para ${record.invited_email ?? 'este correo'}`
      : 'el acceso de esta cuenta';
    if (!(await requestConfirmation({
      title: 'Revocar acceso',
      message: `¿Querés revocar ${description}? La persona perderá el acceso en su próxima solicitud.`,
      confirmLabel: 'Revocar acceso',
      destructive: true
    }))) return;
    inviteBusy = true;
    inviteError = '';
    try {
      const rpc = record.record_kind === 'invitation' ? 'revoke_family_invitation' : 'revoke_family_access';
      const parameter = record.record_kind === 'invitation' ? 'p_invitation_id' : 'p_grant_id';
      const { data, error } = await supabase.rpc(rpc, { [parameter]: record.record_id });
      if (error || data !== true) throw error ?? new Error('No se pudo revocar el acceso.');

      // Revocar una invitación o una concesión afecta únicamente a ese vínculo.
      // El perfil familiar y sus turnos pertenecen al titular y no deben archivarse
      // por revocar el acceso de una cuenta concreta.
      await loadFamilyAccess(selectedInviteFamilyId);
      agendaNotice = record.record_kind === 'invitation'
        ? 'La invitación quedó revocada. El perfil familiar y sus turnos se conservaron.'
        : 'El acceso de esa cuenta quedó revocado. El perfil familiar y sus turnos se conservaron.';
    } catch {
      inviteError = 'No pudimos revocar el acceso. Intentá nuevamente.';
    } finally {
      inviteBusy = false;
    }
  }

  async function acceptPendingFamilyInvitation() {
    if (!supabase || !session || !pendingFamilyInvitationToken || acceptingFamilyInvitation
      || lastInvitationAttemptUserId === session.user.id) return;
    lastInvitationAttemptUserId = session.user.id;
    acceptingFamilyInvitation = true;
    try {
      const tokenBytes = new Uint8Array(pendingFamilyInvitationToken.match(/.{2}/g)!.map((part) => Number.parseInt(part, 16)));
      const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', tokenBytes));
      const tokenHash = `\\x${Array.from(digest, (byte) => byte.toString(16).padStart(2, '0')).join('')}`;
      const { data, error } = await supabase.rpc('accept_family_invitation', { p_token_hash: tokenHash });
      if (error || data !== true) {
        notify('No pudimos aceptar la invitación. Verificá que hayas iniciado sesión con el correo destinatario y que el enlace siga vigente.', 'error');
        return;
      }
      pendingFamilyInvitationToken = '';
      const cleanUrl = new URL(window.location.href);
      cleanUrl.searchParams.delete('family_invitation');
      const remainingHash = new URLSearchParams(cleanUrl.hash.replace(/^#/, ''));
      remainingHash.delete('family_invitation');
      cleanUrl.hash = remainingHash.toString();
      window.history.replaceState({}, '', cleanUrl.toString());
      notify('Aceptaste la invitación. El vínculo quedó registrado; estamos completando la vista de turnos compartidos.', 'success');
      await loadAppointments();
    } catch {
      notify('No pudimos validar la invitación. Revisá tu conexión e intentá nuevamente.', 'error');
    } finally {
      acceptingFamilyInvitation = false;
    }
  }

  function historyFieldLabel(field: AppointmentStateHistory['field']) {
    return field === 'status' ? 'Estado del turno' : field === 'transport_status' ? 'Traslado' : 'Fecha reprogramada';
  }

  function historyValueLabel(field: AppointmentStateHistory['field'], value: string | null) {
    if (!value) return 'Sin dato';
    if (field === 'status') {
      return value === 'scheduled' ? 'Pendiente' : value === 'completed' ? 'Asistido' : value === 'cancelled' ? 'Cancelado' : value;
    }
    if (field === 'transport_status') {
      return value === 'none' ? 'Sin traslado' : value === 'requested' ? 'Traslado solicitado' : value === 'approved' ? 'Traslado aprobado' : value;
    }
    const parsed = new Date(value);
    return Number.isNaN(parsed.getTime()) ? value : new Intl.DateTimeFormat('es-AR', {
      dateStyle: 'medium', timeStyle: 'short'
    }).format(parsed);
  }

  function formatHistoryTimestamp(value: string) {
    const parsed = new Date(value);
    return Number.isNaN(parsed.getTime()) ? '' : new Intl.DateTimeFormat('es-AR', {
      dateStyle: 'medium', timeStyle: 'short'
    }).format(parsed);
  }

  function familyMemberName(id: string | null) {
    return familyMembers.find((member) => member.id === id)?.display_name ?? '';
  }

  function upcomingShareRows() {
    return upcomingAppointments.map((item) => ({
      date: formatLongDate(dateKey(item.starts_at)),
      time: formatAppointmentTime(item.starts_at),
      title: item.title,
      category: item.category ?? '',
      location: item.location ?? '',
      person: item.family_member_id ? familyMemberName(item.family_member_id) : 'Titular'
    }));
  }

  async function shareUpcomingAppointments() {
    if (!upcomingAppointments.length) return;
    const rows = upcomingShareRows();
    const canvas = document.createElement('canvas');
    const width = 1080;
    const rowHeight = 190;
    const height = 300 + rows.length * rowHeight + 90;
    canvas.width = width;
    canvas.height = Math.min(height, 12000);
    const context = canvas.getContext('2d');
    if (!context) {
      agendaError = 'No pudimos preparar la imagen. Probá imprimir o compartir nuevamente.';
      return;
    }
    context.fillStyle = '#F2F6FB';
    context.fillRect(0, 0, canvas.width, canvas.height);
    context.fillStyle = '#123D75';
    context.font = '700 52px Arial';
    context.fillText('Calendia', 64, 92);
    context.fillStyle = '#52677F';
    context.font = '32px Arial';
    context.fillText('Próximos turnos médicos', 64, 145);
    context.fillStyle = '#123D75';
    context.font = '600 25px Arial';
    context.fillText(new Intl.DateTimeFormat('es-AR', { dateStyle: 'long' }).format(new Date()), 64, 205);

    let y = 250;
    for (const row of rows) {
      if (y + 155 > canvas.height) break;
      context.fillStyle = '#FFFFFF';
      context.strokeStyle = '#DCE6F0';
      context.lineWidth = 2;
      context.beginPath();
      context.roundRect(48, y, width - 96, 150, 18);
      context.fill();
      context.stroke();
      context.fillStyle = '#1976C9';
      context.font = '700 27px Arial';
      context.fillText(row.date + ' · ' + row.time, 78, y + 42);
      context.fillStyle = '#123D75';
      context.font = '700 34px Arial';
      context.fillText(row.title.slice(0, 42), 78, y + 88);
      context.fillStyle = '#52677F';
      context.font = '24px Arial';
      const details = [row.category, row.location, row.person !== 'Titular' ? 'Para: ' + row.person : ''].filter(Boolean).join(' · ');
      context.fillText(details.slice(0, 68), 78, y + 126);
      y += rowHeight;
    }
    const blob = await new Promise<Blob | null>((resolve) => canvas.toBlob(resolve, 'image/png'));
    if (!blob) {
      agendaError = 'No pudimos generar la imagen de los turnos.';
      return;
    }
    const file = new File([blob], 'calendia-proximos-turnos.png', { type: 'image/png' });
    try {
      if (navigator.canShare?.({ files: [file] })) {
        await navigator.share({ files: [file], title: 'Próximos turnos médicos', text: 'Próximos turnos de Calendia' });
      } else {
        const url = URL.createObjectURL(blob);
        const link = document.createElement('a');
        link.href = url;
        link.download = file.name;
        link.click();
        URL.revokeObjectURL(url);
        agendaNotice = 'La imagen se descargó. Ya podés adjuntarla en WhatsApp u otra aplicación.';
      }
    } catch (error) {
      if (error instanceof DOMException && error.name === 'AbortError') return;
      agendaError = 'No pudimos compartir la imagen. Podés descargarla e intentarlo de nuevo.';
    }
  }

  async function addFamilyMember(event: SubmitEvent) {
    event.preventDefault();
    const ownerUserId = session?.user.id;
    const displayName = newFamilyName.trim();
    if (!supabase || !ownerUserId || familyBusy || !displayName || displayName.length > 100) return;
    familyBusy = true; familyError = '';
    try {
      const { data, error } = await supabase.from('family_members')
        .insert({ owner_user_id: ownerUserId, display_name: displayName })
        .select('id,owner_user_id,display_name,relationship_label,is_active').single();
      if (error) throw error;
      familyMembers = [...familyMembers, data as FamilyMember].sort((a, b) => a.display_name.localeCompare(b.display_name, 'es'));
      selectedInviteFamilyId = (data as FamilyMember).id;
      newFamilyName = '';
      agendaNotice = 'Agregamos a tu familiar. Ya podés asociarlo a un turno.';
    } catch { familyError = 'No pudimos agregar a este familiar. Revisá el nombre e intentá nuevamente.'; }
    finally { familyBusy = false; }
  }

  async function removeFamilyMember(member: FamilyMember) {
    const ownerUserId = session?.user.id;
    if (!supabase || !ownerUserId || familyBusy) return;
    familyBusy = true;
    familyError = '';
    try {
      const { count, error: countError } = await supabase.from('appointments')
        .select('id', { count: 'exact', head: true })
        .eq('owner_user_id', ownerUserId)
        .eq('family_member_id', member.id);
      if (countError) throw countError;

      if ((count ?? 0) > 0) {
        const confirmed = await requestConfirmation({
          title: 'Archivar familiar',
          message: `${member.display_name} tiene ${count} turno(s) asociado(s). Para conservar el historial y los datos de esos turnos, el registro quedará archivado y ya no aparecerá al crear nuevos turnos. ¿Querés continuar?`,
          confirmLabel: 'Archivar',
          destructive: true
        });
        if (!confirmed) return;
        const { error } = await supabase.from('family_members').update({ is_active: false })
          .eq('id', member.id).eq('owner_user_id', ownerUserId);
        if (error) throw error;
        familyMembers = familyMembers.map((item) => item.id === member.id ? { ...item, is_active: false } : item);
        if (selectedInviteFamilyId === member.id) {
          selectedInviteFamilyId = familyMembers.find((item) => item.is_active && item.owner_user_id === ownerUserId)?.id ?? '';
          familyAccessRecords = [];
          if (selectedInviteFamilyId) void loadFamilyAccess(selectedInviteFamilyId);
        }
        agendaNotice = 'El familiar quedó archivado. Los turnos anteriores conservan su asociación.';
      } else {
        const confirmed = await requestConfirmation({
          title: 'Eliminar familiar',
          message: `¿Eliminar definitivamente a ${member.display_name}? Esta acción no se puede deshacer.`,
          confirmLabel: 'Eliminar',
          destructive: true
        });
        if (!confirmed) return;
        const { error } = await supabase.from('family_members').delete()
          .eq('id', member.id).eq('owner_user_id', ownerUserId);
        if (error) throw error;
        familyMembers = familyMembers.filter((item) => item.id !== member.id);
        if (selectedInviteFamilyId === member.id) {
          selectedInviteFamilyId = familyMembers.find((item) => item.is_active && item.owner_user_id === ownerUserId)?.id ?? '';
          familyAccessRecords = [];
          if (selectedInviteFamilyId) void loadFamilyAccess(selectedInviteFamilyId);
        }
        agendaNotice = 'El familiar se eliminó correctamente.';
      }
      if (formFamilyMemberId === member.id) formFamilyMemberId = '';
    } catch {
      familyError = 'No pudimos eliminar este familiar. Intentá nuevamente.';
    } finally {
      familyBusy = false;
    }
  }

  async function refreshPendingCount(ownerUserId: string) {
    try {
      const operations = await offlineAppointments.listPending(ownerUserId);
      if (session?.user.id !== ownerUserId) return;
      pendingConflicts = operations.filter((operation) => operation.status === 'conflict');
      syncConflictCount = pendingConflicts.length;
      syncPendingCount = operations.length;
    } catch {
      // El guardado local ya fue confirmado; un fallo al refrescar el indicador
      // no debe presentarse como si el turno no se hubiera guardado.
    }
  }

  async function resolveAppointmentConflict(
    operationId: string,
    resolution: 'keep-local' | 'use-remote'
  ) {
    const ownerUserId = session?.user.id;
    if (!ownerUserId || busy) return;
    busy = true;
    try {
      await withAccountLock(ownerUserId, 'sync', () =>
        withAccountLock(ownerUserId, 'storage', async () => {
          if (session?.user.id !== ownerUserId) return;
          await offlineAppointments.resolveConflict(ownerUserId, operationId, resolution);
        })
      );
      const deletedRemotely = pendingConflicts.find((item) => item.operationId === operationId)?.remoteDeleted;
      agendaNotice = resolution === 'use-remote'
        ? deletedRemotely ? 'Se aceptó la eliminación del otro dispositivo.' : 'Se conservó la versión del otro dispositivo.'
        : deletedRemotely ? 'Se restaurará tu turno y se sincronizará como una nueva alta.' : 'Se conservó tu versión y se reintentará la sincronización.';
      await loadAppointments();
    } catch {
      agendaError = 'No pudimos resolver el conflicto. Tus cambios locales siguen protegidos.';
    } finally {
      busy = false;
    }
  }

  function toDateInput(date: Date) {
    const year = date.getFullYear();
    const month = String(date.getMonth() + 1).padStart(2, '0');
    const day = String(date.getDate()).padStart(2, '0');
    return `${year}-${month}-${day}`;
  }

  function dateKey(value: string | Date) {
    if (value instanceof Date) return toDateInput(value);
    const date = new Date(value);
    return toDateInput(date);
  }

  function formatAppointmentTime(value: string) {
    const parts = new Intl.DateTimeFormat('en-US', { hour: 'numeric', minute: '2-digit', hour12: true }).formatToParts(new Date(value));
    const hour = parts.find((part) => part.type === 'hour')?.value ?? '12';
    const minute = parts.find((part) => part.type === 'minute')?.value ?? '00';
    const periodPart = parts.find((part) => part.type === 'dayPeriod')?.value.toLowerCase() ?? 'am';
    const period = periodPart === 'pm' ? 'p.m.' : 'a.m.';
    return `${hour}.${minute} ${period}`;
  }
  function appointmentTimeClock(value: string) { return formatAppointmentTime(value).split(' ')[0]; }
  function appointmentTimePeriod(value: string) { return formatAppointmentTime(value).split(' ')[1]; }
  function displayDateInput(value: string) {
    if (!new RegExp('^[0-9]{4}-[0-9]{2}-[0-9]{2}$').test(value)) return '';
    const [year, month, day] = value.split('-');
    return `${day}/${month}/${year}`;
  }
  function setFormTimePart(part: 'hour' | 'minute', value: string) {
    const [currentHour = '09', currentMinute = '00'] = formTime.split(':');
    formTime = part === 'hour' ? `${value}:${currentMinute}` : `${currentHour}:${value}`;
    if (part === 'minute') showTimePicker = false;
  }

  function setAppointmentDate(value: string) {
    showTimePicker = false;
    formDate = value;
    formDateManual = displayDateInput(value);
    const parsed = new Date(`${value}T12:00:00`);
    appointmentDatePickerMonth = new Date(parsed.getFullYear(), parsed.getMonth(), 1);
    showAppointmentDatePicker = false;
  }
  function handleManualAppointmentDate(value: string) {
    formDateManual = value;
    const match = new RegExp('^([0-9]{2})/([0-9]{2})/([0-9]{4})$').exec(value.trim());
    if (!match) return;
    const [, day, month, year] = match;
    const parsed = new Date(Number(year), Number(month) - 1, Number(day));
    if (parsed.getFullYear() === Number(year) && parsed.getMonth() === Number(month) - 1 && parsed.getDate() === Number(day)) {
      formDate = toDateInput(parsed);
      appointmentDatePickerMonth = new Date(parsed.getFullYear(), parsed.getMonth(), 1);
    }
  }
  let appointmentDatePickerTitle = $derived(new Intl.DateTimeFormat('es-AR', { month: 'long', year: 'numeric' }).format(appointmentDatePickerMonth));
  let appointmentDatePickerDays = $derived.by(() => {
    const first = new Date(appointmentDatePickerMonth.getFullYear(), appointmentDatePickerMonth.getMonth(), 1);
    const offset = (first.getDay() + 6) % 7;
    const start = new Date(first.getFullYear(), first.getMonth(), 1 - offset);
    return Array.from({ length: 42 }, (_, index) => {
      const date = new Date(start.getFullYear(), start.getMonth(), start.getDate() + index);
      return { key: toDateInput(date), number: date.getDate(), inMonth: date.getMonth() === appointmentDatePickerMonth.getMonth(), selected: toDateInput(date) === formDate };
    });
  });

  function formatLongDate(value: string) {
    return new Intl.DateTimeFormat('es-AR', { weekday: 'long', day: 'numeric', month: 'long' }).format(new Date(`${value}T12:00:00`));
  }

  let monthTitle = $derived(new Intl.DateTimeFormat('es-AR', { month: 'long', year: 'numeric' }).format(visibleMonth));
  let calendarDays = $derived.by(() => {
    const first = new Date(visibleMonth.getFullYear(), visibleMonth.getMonth(), 1);
    const offset = (first.getDay() + 6) % 7;
    const start = new Date(first.getFullYear(), first.getMonth(), 1 - offset);
    return Array.from({ length: 42 }, (_, index) => {
      const date = new Date(start.getFullYear(), start.getMonth(), start.getDate() + index);
      const key = toDateInput(date);
      return {
        key,
        number: date.getDate(),
        inMonth: date.getMonth() === visibleMonth.getMonth(),
        selected: key === selectedDate,
        appointmentCount: appointments.filter((item) => dateKey(item.starts_at) === key).length,
        scheduledCount: appointments.filter((item) => dateKey(item.starts_at) === key && item.status === 'scheduled').length,
        completedCount: appointments.filter((item) => dateKey(item.starts_at) === key && item.status === 'completed').length,
        cancelledCount: appointments.filter((item) => dateKey(item.starts_at) === key && item.status === 'cancelled').length,
        hasAppointments: appointments.some((item) => dateKey(item.starts_at) === key),
        hasScheduled: appointments.some((item) => dateKey(item.starts_at) === key && item.status === 'scheduled'),
        hasCompleted: appointments.some((item) => dateKey(item.starts_at) === key && item.status === 'completed'),
        hasCancelled: appointments.some((item) => dateKey(item.starts_at) === key && item.status === 'cancelled')
      };
    });
  });
  const todayDate = toDateInput(new Date());
  let todayAppointments = $derived(
    appointments
      .filter((item) => dateKey(item.starts_at) === todayDate)
      .sort((a, b) => a.starts_at.localeCompare(b.starts_at))
  );
  let selectedAppointments = $derived(
    appointments
      .filter((item) => dateKey(item.starts_at) === selectedDate)
      .sort((a, b) => a.starts_at.localeCompare(b.starts_at))
  );
  let upcomingAppointments = $derived(
    appointments
      .filter((item) => item.status === 'scheduled' && dateKey(item.starts_at) > todayDate)
      .sort((a, b) => a.starts_at.localeCompare(b.starts_at))
  );
  let historyAppointments = $derived(
    appointments
      .filter((item) => item.status !== 'scheduled' || new Date(item.starts_at).getTime() < new Date().setHours(0, 0, 0, 0))
      .sort((a, b) => b.starts_at.localeCompare(a.starts_at))
  );

  async function loadAppointments() {
    if (!supabase || !session) return;
    const ownerUserId = session.user.id;
    const loadSequence = ++appointmentLoadSequence;

    // Nunca dejamos visible la agenda de una cuenta anterior mientras carga otra.
    if (appointmentsOwnerId !== ownerUserId) {
      appointments = [];
      familyMembers = [];
      myFamilyAccess = [];
      familyAccessRecords = [];
      selectedFamilyMemberId = '';
      selectedInviteFamilyId = '';
      pendingConflicts = [];
      syncPendingCount = 0;
      syncConflictCount = 0;
      appointmentsOwnerId = ownerUserId;
    }

    loadingAppointments = true;
    agendaError = '';

    try {
      const localRows = await offlineAppointments.listAppointments(ownerUserId);
      if (loadSequence !== appointmentLoadSequence || session?.user.id !== ownerUserId) return;
      appointments = localRows as Appointment[];
    } catch {
      // Si IndexedDB no está disponible, la agenda puede seguir funcionando online.
    }
    if (loadSequence !== appointmentLoadSequence || session?.user.id !== ownerUserId) return;

    if (!navigator.onLine) {
      connectionOnline = false;
      try {
        const pendingOperations = await offlineAppointments.listPending(ownerUserId);
        if (loadSequence !== appointmentLoadSequence || session?.user.id !== ownerUserId) return;
        pendingConflicts = pendingOperations.filter((operation) => operation.status === 'conflict');
        syncConflictCount = pendingConflicts.length;
        const pendingRows = pendingOperations.map((operation) => operation.payload as Appointment);
        const pendingIds = new Set(pendingRows.map((row) => row.id));
        appointments = [
          ...appointments.filter((row) => !pendingIds.has(row.id)),
          ...pendingRows
        ].sort((a, b) => a.starts_at.localeCompare(b.starts_at));
        syncPendingCount = pendingOperations.length;
        agendaNotice = 'Estás sin conexión. Mostramos los turnos guardados en este dispositivo.';
      } catch {
        if (loadSequence === appointmentLoadSequence && session?.user.id === ownerUserId) {
          agendaError = 'No pudimos verificar los cambios pendientes del dispositivo. No cierres sesión ni borres los datos locales; volvé a intentar cuando el almacenamiento esté disponible.';
        }
      } finally {
        if (loadSequence === appointmentLoadSequence) loadingAppointments = false;
      }
      return;
    }

    connectionOnline = true;
    try { await loadFamilyMembers(ownerUserId); } catch { familyError = 'No pudimos cargar la lista de familiares.'; }
    try {
      const sync = await syncPendingAppointments(supabase, ownerUserId, () =>
        !sessionEnding && session?.user.id === ownerUserId
      );
      if (loadSequence !== appointmentLoadSequence || session?.user.id !== ownerUserId) return;
      syncPendingCount = sync.pending;
      syncConflictCount = sync.conflicts;
      if (sync.conflicts) agendaNotice = 'Hay un turno con cambios en otro dispositivo. Conservamos tu versión local para que puedas revisarla.';

      const rows: Appointment[] = [];
      const pageSize = 500;
      for (let from = 0; ; from += pageSize) {
        const { data, error } = await supabase
          .from('appointments')
          .select('id,owner_user_id,title,category,starts_at,time_zone,location,notes,status,family_member_id,transport_status,rescheduled_at,version,cancelled_at')
            .order('starts_at', { ascending: true })
          .order('id', { ascending: true })
          .range(from, from + pageSize - 1);

        if (error) throw error;
        if (loadSequence !== appointmentLoadSequence || session?.user.id !== ownerUserId) return;
        const page = (data ?? []) as Appointment[];
        rows.push(...page);
        if (page.length < pageSize) break;
      }
      const pendingOperations = await offlineAppointments.listPending(ownerUserId);
      if (loadSequence !== appointmentLoadSequence || session?.user.id !== ownerUserId) return;
      pendingConflicts = pendingOperations.filter((operation) => operation.status === 'conflict');
      syncConflictCount = pendingConflicts.length;
      const localPending = pendingOperations.map((operation) => operation.payload as Appointment);
      const ownedRows = rows.filter((row) => row.owner_user_id === ownerUserId);
      const delegatedRows = rows.filter((row) => row.owner_user_id !== ownerUserId);
      // Solo los turnos propios entran en IndexedDB y en la cola offline.
      // Los compartidos permanecen online-only para evitar mezclar propietarios.
      await withAccountLock(ownerUserId, 'storage', async () => {
        if (loadSequence !== appointmentLoadSequence || session?.user.id !== ownerUserId) return;
        await offlineAppointments.reconcileAppointments(ownerUserId, ownedRows, localPending);
      });
      if (loadSequence !== appointmentLoadSequence || session?.user.id !== ownerUserId) return;
      const pendingIds = new Set(localPending.map((row) => row.id));
      appointments = [
        ...delegatedRows,
        ...ownedRows.filter((row) => !pendingIds.has(row.id)),
        ...localPending
      ].sort((a, b) => a.starts_at.localeCompare(b.starts_at));
      syncPendingCount = pendingOperations.length;

      // El historial es de solo lectura y se consulta separado para no bloquear la agenda
      // si el endpoint de auditoría no está disponible.
      stateHistoryLoading = true;
      stateHistoryError = '';
      try {
        const { data: historyRows, error: historyError } = await supabase
          .from('appointment_state_history')
          .select('id,appointment_id,actor_user_id,field,from_value,to_value,created_at')
          .order('created_at', { ascending: false })
          .limit(100);
        if (historyError) throw historyError;
        if (loadSequence !== appointmentLoadSequence || session?.user.id !== ownerUserId) return;
        stateHistory = (historyRows ?? []) as AppointmentStateHistory[];
      } catch {
        if (loadSequence === appointmentLoadSequence && session?.user.id === ownerUserId) {
          stateHistoryError = 'No pudimos cargar los cambios recientes. Volvé a intentarlo cuando tengas conexión.';
        }
      } finally {
        if (loadSequence === appointmentLoadSequence) stateHistoryLoading = false;
      }
    } catch {
      if (loadSequence === appointmentLoadSequence && session?.user.id === ownerUserId) {
        if (!appointments.length) {
          agendaError = 'No pudimos cargar los turnos. Revisá tu conexión e intentá nuevamente.';
        } else {
          agendaNotice = 'No pudimos actualizar desde el servidor. Mostramos los últimos turnos guardados en este dispositivo.';
        }
      }
    } finally {
      if (loadSequence === appointmentLoadSequence) loadingAppointments = false;
    }
  }

  $effect(() => {
    const userId = session?.user.id;
    if (userId) void loadAppointments();
    else {
      appointmentLoadSequence += 1;
      appointmentsOwnerId = null;
      appointments = [];
      familyMembers = [];
      myFamilyAccess = [];
      familyAccessRecords = [];
      selectedFamilyMemberId = '';
      selectedInviteFamilyId = '';
      pendingConflicts = [];
      stateHistory = [];
      stateHistoryError = '';
      stateHistoryLoading = false;
      syncPendingCount = 0;
      syncConflictCount = 0;
    }
  });

  function changeMonth(amount: number) {
    visibleMonth = new Date(visibleMonth.getFullYear(), visibleMonth.getMonth() + amount, 1);
  }

  function selectCalendarDate(date: string) {
    selectedDate = date;
    const parsed = new Date(`${date}T12:00:00`);
    if (parsed.getMonth() !== visibleMonth.getMonth() || parsed.getFullYear() !== visibleMonth.getFullYear()) {
      visibleMonth = new Date(parsed.getFullYear(), parsed.getMonth(), 1);
    }
  }

  function openNewAppointment(date = selectedDate) {
    editingAppointmentId = null;
    isReschedulingAppointment = false;
    formTitle = '';
    formCategory = '';
    setAppointmentDate(date);
    formTime = '09:00';
    showTimePicker = false;
    formLocation = '';
    formNotes = '';
    formFamilyMemberId = '';
    showAppointmentForm = true;
    agendaNotice = '';
  }

  function openEditAppointment(item: Appointment, reschedule = false) {
    if (!canAppointment(item, 'can_update')) {
      agendaError = 'No tenés permiso para modificar este turno.';
      return;
    }
    editingAppointmentId = item.id;
    isReschedulingAppointment = reschedule;
    formTitle = item.title;
    formCategory = item.category ?? '';
    const start = new Date(item.starts_at);
    setAppointmentDate(toDateInput(start));
    formTime = String(start.getHours()).padStart(2, '0') + ':' + String(start.getMinutes()).padStart(2, '0');
    showTimePicker = false;
    formLocation = item.location ?? '';
    formNotes = item.notes ?? '';
    formFamilyMemberId = item.family_member_id ?? '';
    showAppointmentForm = true;
    agendaNotice = '';
  }

  async function saveAppointment(event: SubmitEvent) {
    event.preventDefault();
    if (!supabase || !session || busy || savingAppointment) return;
    if (formDateManual !== displayDateInput(formDate)) {
      agendaError = 'Ingresá una fecha válida en formato DD/MM/AAAA o elegila en el calendario.';
      return;
    }
    if (!/^([01][0-9]|2[0-3]):[0-5][0-9]$/.test(formTime)) {
      agendaError = 'Ingresá una hora válida en formato HH:MM o elegila en el selector.';
      return;
    }
    const localStart = new Date(formDate + 'T' + formTime + ':00');
    if (!formTitle.trim() || Number.isNaN(localStart.getTime()) || localStart.getTime() < Date.now() - 60_000) {
      agendaError = 'Completá el motivo y elegí una fecha y hora válida, posterior al momento actual.';
      return;
    }

    const currentUserId = session.user.id;
    const previous = editingAppointmentId
      ? appointments.find((item) => item.id === editingAppointmentId)
      : null;
    if (editingAppointmentId && !previous) {
      agendaError = 'No encontramos el turno que querés modificar. Actualizá la agenda e intentá nuevamente.';
      return;
    }
    const selectedMember = formFamilyMemberId
      ? familyMembers.find((member) => member.id === formFamilyMemberId && member.is_active)
      : null;
    const appointmentOwnerId = previous?.owner_user_id ?? selectedMember?.owner_user_id ?? currentUserId;
    const targetFamilyMemberId = formFamilyMemberId || null;
    const delegated = appointmentOwnerId !== currentUserId;

    if (previous && previous.owner_user_id !== currentUserId &&
      (previous.owner_user_id !== appointmentOwnerId ||
       previous.family_member_id !== targetFamilyMemberId)) {
      agendaError = 'No se puede cambiar el propietario ni la persona asociada a un turno compartido.';
      return;
    }
    if (previous && previous.owner_user_id === currentUserId &&
      selectedMember && selectedMember.owner_user_id !== currentUserId) {
      agendaError = 'No podés transferir un turno propio a la agenda de otra persona.';
      return;
    }
    if (delegated && (!selectedMember ||
      selectedMember.owner_user_id !== appointmentOwnerId ||
      !hasFamilyPermission(appointmentOwnerId, selectedMember.id, previous ? 'can_update' : 'can_create'))) {
      agendaError = previous
        ? 'No tenés permiso para modificar este turno.'
        : 'No tenés permiso para crear turnos para este familiar.';
      return;
    }

    savingAppointment = true;
    agendaError = '';
    const appointment = {
      id: editingAppointmentId ?? crypto.randomUUID(),
      owner_user_id: appointmentOwnerId,
      version: previous?.version ?? 1,
      title: formTitle.trim(),
      category: formCategory.trim() || null,
      starts_at: localStart.toISOString(),
      time_zone: 'America/Argentina/Buenos_Aires',
      location: formLocation.trim() || null,
      notes: formNotes.trim() || null,
      status: 'scheduled' as const,
      cancelled_at: null,
      family_member_id: targetFamilyMemberId,
      transport_status: previous?.transport_status ?? 'none',
      rescheduled_at: previous?.rescheduled_at ?? null
    } as Appointment;
    if (previous && previous.starts_at !== appointment.starts_at) {
      appointment.rescheduled_at = new Date().toISOString();
    }

    try {
      if (!navigator.onLine) {
        if (delegated) {
          agendaError = 'Los turnos compartidos requieren conexión para verificar permisos y guardar cambios.';
          return;
        }
        await persistAppointmentLocally(
          currentUserId, appointment, editingAppointmentId ? 'update' : 'create',
          previous?.version ?? null,
          () => session?.user.id === currentUserId
        );
        appointments = [...appointments.filter((item) => item.id !== appointment.id), appointment];
        await refreshPendingCount(currentUserId);
        agendaNotice = 'Turno guardado en este dispositivo. Se sincronizará cuando vuelva la conexión.';
      } else if (editingAppointmentId) {
        const { data, error } = await supabase
          .from('appointments')
          .update({
            title: appointment.title,
            category: appointment.category,
            starts_at: appointment.starts_at,
            time_zone: appointment.time_zone,
            location: appointment.location,
            notes: appointment.notes,
            family_member_id: appointment.family_member_id,
            status: appointment.status,
            transport_status: appointment.transport_status,
            rescheduled_at: appointment.rescheduled_at,
            cancelled_at: null
          })
          .eq('id', appointment.id)
          .eq('owner_user_id', appointment.owner_user_id)
          .eq('version', previous?.version ?? 0)
          .select('id,owner_user_id,title,category,starts_at,time_zone,location,notes,status,family_member_id,transport_status,rescheduled_at,version,cancelled_at')
          .maybeSingle();

        if (error) throw error;
        if (!data) {
          agendaError = 'Este turno cambió desde otro dispositivo. Actualizá la agenda antes de guardar para evitar sobrescribir cambios.';
          return;
        }
        if (!delegated) {
          await withAccountLock(currentUserId, 'storage', async () => {
            if (session?.user.id !== currentUserId) return;
            await offlineAppointments.saveAppointment(currentUserId, data as Appointment);
          });
        }
        showAppointmentForm = false;
        agendaNotice = isReschedulingAppointment && previous && previous.starts_at !== appointment.starts_at
          ? 'Reprogramamos tu turno. Quedó pendiente y el cambio se guardó en el historial.'
          : 'Actualizamos tu turno.';
      } else {
        const { data, error } = await supabase
          .from('appointments')
          .insert(appointment)
          .select('id,owner_user_id,title,category,starts_at,time_zone,location,notes,status,family_member_id,transport_status,rescheduled_at,version,cancelled_at')
          .single();
        if (error) throw error;
        if (!delegated) {
          await withAccountLock(currentUserId, 'storage', async () => {
            if (session?.user.id !== currentUserId) return;
            await offlineAppointments.saveAppointment(currentUserId, data as Appointment);
          });
        }
        showAppointmentForm = false;
        agendaNotice = 'Agendamos tu turno.';
      }

      if (navigator.onLine) await loadAppointments();
      else {
        showAppointmentForm = false;
        appointments = [...appointments.filter((item) => item.id !== appointment.id), appointment];
      }
      selectedDate = formDate;
      visibleMonth = new Date(Number(formDate.slice(0, 4)), Number(formDate.slice(5, 7)) - 1, 1);
    } catch (error) {
      const networkFailure = !navigator.onLine ||
        (error instanceof Error && /fetch|network|failed to fetch|load failed/i.test(error.message));
      if (networkFailure && !delegated) {
        try {
          await persistAppointmentLocally(
            currentUserId, appointment, editingAppointmentId ? 'update' : 'create',
            previous?.version ?? null,
            () => session?.user.id === currentUserId
          );
          appointments = [...appointments.filter((item) => item.id !== appointment.id), appointment];
          syncPendingCount = (await offlineAppointments.listPending(currentUserId)).length;
          showAppointmentForm = false;
          agendaNotice = 'Turno guardado en este dispositivo. Se sincronizará cuando vuelva la conexión.';
          selectedDate = formDate;
        } catch {
          agendaError = 'No pudimos guardar el turno localmente. No se guardaron los cambios; verificá el espacio disponible en el dispositivo.';
        }
      } else if (networkFailure && delegated) {
        agendaError = 'No pudimos verificar el acceso compartido. Conectate a internet e intentá nuevamente; no guardamos el cambio localmente.';
      } else {
        agendaError = 'No pudimos guardar el turno. Revisá los datos e intentá nuevamente.';
      }
    } finally {
      savingAppointment = false;
    }
  }

  function appointmentStateLabel(item: Appointment) {
    if (item.status === 'cancelled') return 'Cancelado';
    if (item.status === 'completed') return 'Turno asistido';
    return item.rescheduled_at ? 'Reprogramado' : 'Turno pendiente';
  }

  function toggleLabelMenu(appointmentId: string, kind: 'transport' | 'state') {
    if (labelMenuAppointmentId === appointmentId && labelMenuKind === kind) {
      labelMenuAppointmentId = null;
      labelMenuKind = null;
    } else {
      labelMenuAppointmentId = appointmentId;
      labelMenuKind = kind;
    }
  }

  async function updateAppointmentLabels(
    item: Appointment,
    patch: Partial<Pick<Appointment, 'status' | 'transport_status' | 'cancelled_at'>>
  ) {
    if (!supabase || !session || savingAppointment || item.status === 'cancelled') return;
    if (!canAppointment(item, 'can_update')) {
      agendaError = 'No tenés permiso para modificar este turno.';
      return;
    }
    savingAppointment = true;
    agendaError = '';
    const currentUserId = session.user.id;
    const ownerUserId = item.owner_user_id;
    const delegated = ownerUserId !== currentUserId;
    const updated: Appointment = { ...item, ...patch };
    try {
      if (!navigator.onLine) {
        if (delegated) {
          agendaError = 'Los turnos compartidos requieren conexión para verificar permisos y guardar cambios.';
          return;
        }
        await persistAppointmentLocally(currentUserId, updated, 'update', item.version,
          () => session?.user.id === currentUserId);
        appointments = appointments.map((entry) => entry.id === item.id ? updated : entry);
        await refreshPendingCount(currentUserId);
        agendaNotice = 'Cambio guardado en este dispositivo. Se sincronizará cuando vuelva la conexión.';
      } else {
        const { data, error } = await supabase.from('appointments')
          .update(patch)
          .eq('id', item.id).eq('owner_user_id', ownerUserId).eq('version', item.version)
          .select('id,owner_user_id,title,category,starts_at,time_zone,location,notes,status,family_member_id,transport_status,rescheduled_at,version,cancelled_at').maybeSingle();
        if (error) throw error;
        if (!data) {
          agendaError = 'Este turno cambió desde otro dispositivo. Actualizá la agenda antes de modificarlo.';
          return;
        }
        if (!delegated) {
          await withAccountLock(currentUserId, 'storage', async () => {
            if (session?.user.id !== currentUserId) return;
            await offlineAppointments.saveAppointment(currentUserId, data as Appointment);
          });
        }
        appointments = appointments.map((entry) => entry.id === item.id ? data as Appointment : entry);
        agendaNotice = patch.status === 'completed'
          ? 'Marcamos el turno como asistido.'
          : patch.transport_status !== undefined ? 'Actualizamos el estado del traslado.' : 'Actualizamos el estado del turno.';
      }
      labelMenuAppointmentId = null;
      labelMenuKind = null;
    } catch {
      agendaError = 'No pudimos actualizar el turno. Tus cambios anteriores siguen guardados.';
    } finally {
      savingAppointment = false;
    }
  }

  function chooseAppointmentState(item: Appointment, value: 'pending' | 'completed' | 'reschedule' | 'cancel') {
    labelMenuAppointmentId = null;
    labelMenuKind = null;
    if (value === 'reschedule') {
      openEditAppointment(item, true);
      agendaNotice = 'Elegí la nueva fecha u hora. Al guardar, el cambio quedará registrado y el turno seguirá pendiente.';
    } else if (value === 'cancel') {
      void cancelAppointment(item);
    } else if (value === 'completed') {
      void updateAppointmentLabels(item, { status: 'completed', cancelled_at: null });
    } else if (item.status === 'completed') {
      void updateAppointmentLabels(item, { status: 'scheduled', cancelled_at: null });
    }
  }

  async function cancelAppointment(item: Appointment) {
    if (!supabase || !session || busy || savingAppointment || item.status !== 'scheduled') return;
    if (!canAppointment(item, 'can_cancel')) {
      agendaError = 'No tenés permiso para cancelar este turno.';
      return;
    }
    if (!(await requestConfirmation({
      title: 'Cancelar turno',
      message: '¿Querés cancelar este turno? Esta acción quedará registrada en el historial.',
      confirmLabel: 'Cancelar turno',
      destructive: true
    }))) return;
    savingAppointment = true;
    agendaError = '';
    const currentUserId = session.user.id;
    const ownerUserId = item.owner_user_id;
    const delegated = ownerUserId !== currentUserId;
    const cancelled = {
      ...item,
      status: 'cancelled' as const,
      cancelled_at: new Date().toISOString()
    };

    try {
      if (!navigator.onLine) {
        if (delegated) {
          agendaError = 'Los turnos compartidos requieren conexión para verificar permisos y cancelar el turno.';
          return;
        }
        await persistAppointmentLocally(currentUserId, cancelled, 'cancel', item.version,
          () => session?.user.id === currentUserId);
        appointments = appointments.map((entry) => entry.id === item.id ? cancelled : entry);
        syncPendingCount = (await offlineAppointments.listPending(currentUserId)).length;
        agendaNotice = 'Cancelación guardada en este dispositivo. Se sincronizará cuando vuelva la conexión.';
        return;
      }

      const { data, error } = await supabase
        .from('appointments')
        .update({ status: 'cancelled', cancelled_at: cancelled.cancelled_at })
        .eq('id', item.id)
        .eq('owner_user_id', ownerUserId)
        .eq('version', item.version)
        .select('id,owner_user_id,title,category,starts_at,time_zone,location,notes,status,family_member_id,transport_status,rescheduled_at,version,cancelled_at')
        .maybeSingle();

      if (error) {
        const networkFailure = !navigator.onLine ||
          (error instanceof Error && /fetch|network|failed to fetch|load failed/i.test(error.message));
        if (networkFailure && !delegated) {
          await persistAppointmentLocally(currentUserId, cancelled, 'cancel', item.version,
            () => session?.user.id === currentUserId);
          appointments = appointments.map((entry) => entry.id === item.id ? cancelled : entry);
          syncPendingCount = (await offlineAppointments.listPending(currentUserId)).length;
          agendaNotice = 'Cancelación guardada en este dispositivo. Se sincronizará cuando vuelva la conexión.';
        } else {
          agendaError = delegated
            ? 'No pudimos verificar el acceso compartido. Conectate a internet e intentá nuevamente.'
            : 'No pudimos cancelar el turno. Intentá nuevamente.';
        }
      } else if (!data) {
        agendaError = 'Este turno cambió desde otro dispositivo. Actualizá la agenda antes de cancelarlo.';
      } else {
        if (!delegated) {
          await withAccountLock(currentUserId, 'storage', async () => {
            if (session?.user.id !== currentUserId) return;
            await offlineAppointments.saveAppointment(currentUserId, data as Appointment);
          });
        }
        agendaNotice = 'El turno quedó cancelado.';
        await loadAppointments();
      }
    } finally {
      savingAppointment = false;
    }
  }

  const currentYear = new Date().getFullYear();
</script>

<svelte:head>
  <meta name="theme-color" content={theme === 'dark' ? '#101C2B' : '#F2F6FB'} />
  <meta name="color-scheme" content={theme} />
  <meta name="description" content="Calendia: tu agenda personal de salud." />
  <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover" />
  <title>Calendia · Tu agenda personal de salud</title>
</svelte:head>

<div class="app-shell">
  <header class="topbar">
    <a class="brand" href="/" aria-label="Calendia, inicio">
      <span class="brand-mark" aria-hidden="true">
        <svg viewBox="0 0 40 40" role="presentation">
          <rect x="5" y="8" width="30" height="27" rx="7" />
          <path d="M12 5v7M28 5v7M5 16h30" />
          <path d="M13 22h4M22 22h4M13 28h4" />
          <path class="brand-heart" d="M25 27c-3-2-4-4-2-6 2-2 4 0 4 1 1-2 4-3 5 0 1 2-2 4-7 7z" />
        </svg>
      </span>
      <span class="brand-name">Calendia</span>
    </a>
    <div class="header-actions">
      <span class="private-label"><span class="status-dot"></span>Tu espacio personal</span>
      <button class="preferences-toggle" type="button" aria-label="Abrir preferencias" title="Preferencias" onclick={openPreferences}>
        <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 8.5a3.5 3.5 0 1 0 0 7 3.5 3.5 0 0 0 0-7Z"/><path d="m19.4 15 .1.1a1.8 1.8 0 1 1-2.5 2.5l-.1-.1a1.8 1.8 0 0 0-3 .9v.2a1.8 1.8 0 1 1-3.6 0v-.2a1.8 1.8 0 0 0-3-.9l-.1.1a1.8 1.8 0 1 1-2.5-2.5l.1-.1a1.8 1.8 0 0 0-.9-3H3.7a1.8 1.8 0 1 1 0-3.6h.2a1.8 1.8 0 0 0 .9-3l-.1-.1a1.8 1.8 0 1 1 2.5-2.5l.1.1a1.8 1.8 0 0 0 3-.9v-.2a1.8 1.8 0 1 1 3.6 0v.2a1.8 1.8 0 0 0 3 .9l.1-.1a1.8 1.8 0 1 1 2.5 2.5l-.1.1a1.8 1.8 0 0 0 .9 3h.2a1.8 1.8 0 1 1 0 3.6h-.2a1.8 1.8 0 0 0-.9 3Z"/></svg>
      </button>
      <button class="theme-toggle" type="button" aria-label={theme === 'light' ? 'Activar tema oscuro' : 'Activar tema claro'} onclick={() => applyTheme(theme === 'light' ? 'dark' : 'light')}>
        {#if theme === 'light'}
          <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M20.2 15.4A8.5 8.5 0 0 1 8.6 3.8 8.6 8.6 0 1 0 20.2 15.4Z" /></svg>
        {:else}
          <svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="4" /><path d="M12 2v2m0 16v2M4.93 4.93l1.42 1.42m11.3 11.3 1.42 1.42M2 12h2m16 0h2M4.93 19.07l1.42-1.42m11.3-11.3 1.42-1.42" /></svg>
        {/if}
      </button>
    </div>
  </header>

  <main class="main-content">
    {#if !isSupabaseConfigured}
      <section class="auth-card config-card">
        <div class="security-icon" aria-hidden="true">!</div>
        <p class="eyebrow">CONFIGURACIÓN PENDIENTE</p>
        <h1>Estamos preparando tu espacio.</h1>
        <p class="auth-description">Falta configurar la conexión pública de Calendia con Supabase en las variables de entorno del despliegue.</p>
      </section>
    
    {:else if session && mode !== 'update-password'}
      <section class="agenda-page">
        <div class="agenda-heading">
          <div>
            <p class="eyebrow">TU ESPACIO PERSONAL</p>
            <h1>Mi agenda</h1>
            <p class="agenda-subtitle">Organizá tus consultas y tené todo a mano.</p>
          </div>
          <button class="primary-button agenda-add desktop-only" type="button" onclick={() => openNewAppointment()}>
            <span aria-hidden="true">＋</span> Nuevo turno
          </button>
        </div>

        <div class="agenda-sync-status" role="status" aria-live="polite">
          <span class:offline={!connectionOnline} class:pending={syncPendingCount > 0} class:conflict={syncConflictCount > 0} class="sync-indicator"></span>
          {#if !connectionOnline}
            Sin conexión · cambios guardados en este dispositivo
          {:else if syncConflictCount > 0}
            Hay cambios que requieren revisión
          {:else if syncPendingCount > 0}
            {syncPendingCount} cambio(s) pendiente(s) de sincronización
          {:else}
            Conectado · agenda sincronizada
          {/if}
        </div>

        {#if agendaNotice}
          <div class="agenda-notice" role="status">{agendaNotice}<button type="button" aria-label="Cerrar aviso" onclick={() => agendaNotice = ''}>×</button></div>
        {/if}
        {#if agendaError}
          <div class="agenda-error" role="alert">{agendaError}<button type="button" aria-label="Cerrar aviso" onclick={() => agendaError = ''}>×</button></div>
        {/if}

        {#if pendingConflicts.length > 0}
          <section class="conflict-review" aria-labelledby="conflict-review-title">
            <div>
              <p class="eyebrow">REVISIÓN NECESARIA</p>
              <h2 id="conflict-review-title">Un turno cambió en otro dispositivo</h2>
              <p>Conservamos ambas versiones. Elegí cuál querés mantener; no vamos a sobrescribir cambios automáticamente.</p>
            </div>
            {#each pendingConflicts as conflict (conflict.operationId)}
              {#if conflict.remoteSnapshot || conflict.remoteDeleted}
                <article class="conflict-comparison">
                  <div class="conflict-version">
                    <strong>Tu versión</strong>
                    <span>{conflict.payload.title}</span>
                    <small>{formatLongDate(dateKey(String(conflict.payload.starts_at)))} · {formatAppointmentTime(String(conflict.payload.starts_at))}</small>
                    {#if conflict.payload.location}<small>{conflict.payload.location}</small>{/if}
                    {#if conflict.payload.notes}<small>{conflict.payload.notes}</small>{/if}
                  </div>
                  <div class="conflict-version remote">
                    {#if conflict.remoteDeleted}
                      <strong>Eliminado en el otro dispositivo</strong>
                      <span>El turno ya no existe en el servidor.</span>
                    {:else if conflict.remoteSnapshot}
                      <strong>Versión del otro dispositivo</strong>
                      <span>{conflict.remoteSnapshot.title}</span>
                      <small>{formatLongDate(dateKey(String(conflict.remoteSnapshot.starts_at)))} · {formatAppointmentTime(String(conflict.remoteSnapshot.starts_at))}</small>
                      {#if conflict.remoteSnapshot.location}<small>{conflict.remoteSnapshot.location}</small>{/if}
                      {#if conflict.remoteSnapshot.notes}<small>{conflict.remoteSnapshot.notes}</small>{/if}
                    {/if}
                  </div>
                  <div class="conflict-actions">
                    <button class="secondary-button" type="button" disabled={busy} onclick={() => resolveAppointmentConflict(conflict.operationId, 'use-remote')}>{conflict.remoteDeleted ? 'Aceptar eliminación' : 'Usar versión remota'}</button>
                    <button class="primary-button" type="button" disabled={busy} onclick={() => resolveAppointmentConflict(conflict.operationId, 'keep-local')}>{conflict.remoteDeleted ? 'Restaurar mi turno' : 'Conservar mi versión'}</button>
                  </div>
                </article>
              {/if}
            {/each}
          </section>
        {/if}

        <section class="day-appointments" id="today-section">
          <div class="day-heading">
            <div><p class="eyebrow">TU DÍA</p><h2>{formatLongDate(todayDate)}</h2></div>
            <button class="secondary-button" type="button" onclick={() => openNewAppointment(todayDate)}>＋ Agregar</button>
          </div>
          {#if loadingAppointments}
            <p class="empty-agenda">Cargando tus turnos…</p>
          {:else if todayAppointments.length === 0}
            <div class="day-empty"><span aria-hidden="true">☼</span><div><strong>Hoy no tenés turnos</strong><p>Podés agregar una consulta o revisar los próximos turnos.</p></div></div>
          {:else}
            <div class="appointment-list">
              {#each todayAppointments as item (item.id)}
                <article class="appointment-card" class:cancelled={item.status === 'cancelled'} class:completed={item.status === 'completed'}>
                  <div class="appointment-time"><strong><span class="appointment-time-clock">{appointmentTimeClock(item.starts_at)}</span><small class="appointment-time-period">{appointmentTimePeriod(item.starts_at)}</small></strong><span class="appointment-time-status">{appointmentStateLabel(item)}</span></div>
                  <div class="appointment-details"><h3>{item.title}</h3>{#if item.category}<span class="appointment-category">{item.category}</span>{/if}{#if item.location}<p>{item.location}</p>{/if}{#if item.family_member_id && familyMemberName(item.family_member_id)}<p>Para: {familyMemberName(item.family_member_id)}</p>{/if}{#if item.notes}<p>{item.notes}</p>{/if}</div>
                  <div class="appointment-labels">
                    <div class="appointment-label-control">
                      <button type="button" class="state-label transport-{item.transport_status}" aria-expanded={labelMenuAppointmentId === item.id && labelMenuKind === 'transport'} disabled={!canAppointment(item, 'can_update')} onclick={() => toggleLabelMenu(item.id, 'transport')}>
                        {item.transport_status === 'requested' ? '🚐 Solicitado' : item.transport_status === 'approved' ? '🚐 Aprobado' : '🚫 Sin traslado'}
                      </button>
                      {#if canAppointment(item, 'can_update') && labelMenuAppointmentId === item.id && labelMenuKind === 'transport'}
                        <div class="label-menu" role="group" aria-label="Estado del traslado">
                          <button type="button" onclick={() => updateAppointmentLabels(item, { transport_status: 'none' })}>Sin traslado</button>
                          <button type="button" onclick={() => updateAppointmentLabels(item, { transport_status: 'requested' })}>Traslado solicitado</button>
                          <button type="button" onclick={() => updateAppointmentLabels(item, { transport_status: 'approved' })}>Traslado aprobado</button>
                        </div>
                      {/if}
                    </div>
                    <div class="appointment-label-control">
                      <button type="button" class="state-label appointment-state-{item.status === 'cancelled' ? 'cancelled' : item.status === 'completed' ? 'completed' : item.rescheduled_at ? 'rescheduled' : 'pending'}" disabled={item.status === 'cancelled' || (!canAppointment(item, 'can_update') && !canAppointment(item, 'can_cancel'))} aria-expanded={labelMenuAppointmentId === item.id && labelMenuKind === 'state'} onclick={() => toggleLabelMenu(item.id, 'state')}>
                        {appointmentStateLabel(item)}
                      </button>
                      {#if (canAppointment(item, 'can_update') || canAppointment(item, 'can_cancel')) && labelMenuAppointmentId === item.id && labelMenuKind === 'state'}
                        <div class="label-menu" role="group" aria-label="Estado del turno">
                          {#if item.status === 'scheduled'}
                            {#if canAppointment(item, 'can_update')}
                              <button type="button" onclick={() => chooseAppointmentState(item, 'completed')}>Turno asistido</button>
                              <button type="button" onclick={() => chooseAppointmentState(item, 'reschedule')}>Reprogramar</button>
                            {/if}
                            {#if canAppointment(item, 'can_cancel')}
                              <button type="button" class="cancel-action" onclick={() => chooseAppointmentState(item, 'cancel')}>Cancelar turno</button>
                            {/if}
                          {:else if item.status === 'completed' && canAppointment(item, 'can_update')}
                            <button type="button" onclick={() => chooseAppointmentState(item, 'pending')}>Volver a pendiente</button>
                          {/if}
                        </div>
                      {/if}
                    </div>
                  </div>
                  {#if item.status === 'scheduled' && (canAppointment(item, 'can_update') || canAppointment(item, 'can_cancel'))}
                    <div class="appointment-actions">
                      {#if canAppointment(item, 'can_update')}<button type="button" onclick={() => openEditAppointment(item)}>Editar</button>{/if}
                      {#if canAppointment(item, 'can_cancel')}<button type="button" class="cancel-action" onclick={() => cancelAppointment(item)}>Cancelar</button>{/if}
                    </div>
                  {/if}
                </article>
              {/each}
            </div>
          {/if}
        </section>

        <section class="family-section" id="family-section">
          <div class="section-title-row"><div><h2>Mi familia</h2><p>Organizá turnos de las personas que acompañás.</p></div><button class="secondary-button" type="button" onclick={() => { showFamilyManager = !showFamilyManager; familyError = ''; }}>{showFamilyManager ? 'Cerrar administración' : 'Administrar'}</button></div>
          {#if familyMembers.length === 0}
            <p class="empty-agenda">Todavía no agregaste familiares. Usá «Administrar» para agregar el primero.</p>
          {:else}
            <div class="family-member-grid">
              {#each familyMembers as member (member.id)}
                <button type="button" class="family-member-card" class:active={selectedFamilyMemberId === member.id} aria-pressed={selectedFamilyMemberId === member.id} onclick={() => { selectedFamilyMemberId = member.id; if (member.owner_user_id === session?.user.id) { selectedInviteFamilyId = member.id; inviteError = ''; void loadFamilyAccess(member.id); } else { familyAccessRecords = []; } }}>
                  <span class="family-member-avatar" aria-hidden="true">{member.display_name.trim().charAt(0).toLocaleUpperCase()}</span>
                  <span class="family-member-card-copy"><strong>{member.display_name}</strong><small>{member.relationship_label || 'Familiar'} · {member.is_active ? 'Activo' : 'Archivado'}{member.owner_user_id !== session?.user.id ? ' · ' + familyPermissionSummary(member) : ''}</small></span>
                  <span class="family-member-chevron" aria-hidden="true">›</span>
                </button>
              {/each}
            </div>
            {#if familyMembers.some((member) => member.id === selectedFamilyMemberId)}
              {@const selectedFamilyMember = familyMembers.find((member) => member.id === selectedFamilyMemberId)!}
              <div class="family-member-detail">
                <div class="family-member-detail-heading"><div><h3>{selectedFamilyMember.display_name}</h3><p>{selectedFamilyMember.relationship_label || 'Familiar'} · {selectedFamilyMember.is_active ? 'Activo' : 'Archivado'}</p></div><span class="family-member-status">{selectedFamilyMember.is_active ? 'Activo' : 'Archivado'}</span></div>
                <p class="family-member-turn-count">{appointments.filter((appointment) => appointment.family_member_id === selectedFamilyMember.id).length} turnos asociados</p>
                {#if selectedFamilyMember.owner_user_id === session?.user.id}
                  <div class="family-access-list">
                    <h3>Permisos y accesos</h3>
                    {#if familyAccessRecords.length === 0}
                      <p class="family-detail-empty">Todavía no hay invitaciones ni accesos para este familiar.</p>
                    {:else}
                      {#each familyAccessRecords as record (record.record_id)}
                        <article class="family-access-item">
                          <div><strong>{record.invited_email ?? 'Cuenta familiar vinculada'}</strong><small>{record.revoked_at ? 'Acceso revocado' : record.record_kind === 'grant' ? 'Acceso aceptado' : record.accepted_at ? 'Invitación aceptada' : record.expires_at && new Date(record.expires_at).getTime() < Date.now() ? 'Invitación vencida' : 'Invitación pendiente'}</small></div>
                          <p>{[record.can_view ? 'Ver turnos e historial' : '', record.can_create ? 'Crear turnos' : '', record.can_update ? 'Modificar y reprogramar' : '', record.can_cancel ? 'Cancelar turnos' : ''].filter(Boolean).join(' · ') || 'Sin permisos asignados'}</p>
                          {#if !record.revoked_at && (record.record_kind === 'grant' || !record.accepted_at)}<button class="text-button" type="button" disabled={inviteBusy} onclick={() => revokeFamilyAccess(record)}>Revocar acceso</button>{/if}
                        </article>
                      {/each}
                    {/if}
                  </div>
                {:else}
                  <p class="family-detail-empty">Esta persona compartió sus turnos con vos. Permisos: {familyPermissionSummary(selectedFamilyMember)}. Los turnos compartidos requieren conexión y no se guardan en este dispositivo.</p>
                {/if}
                {#if showFamilyManager && selectedFamilyMember.owner_user_id === session?.user.id}
                  <button type="button" class="text-button family-remove-button" disabled={familyBusy} onclick={() => removeFamilyMember(selectedFamilyMember)}>Eliminar familiar</button>
                {/if}
              </div>
            {/if}
          {/if}
          {#if showFamilyManager}
            <div class="family-management-panel">
              <h3>Administrar familiares</h3>
              <form onsubmit={addFamilyMember}>
                <label for="family-name">Nombre del familiar</label>
                <div class="family-add-row"><input id="family-name" bind:value={newFamilyName} maxlength="100" placeholder="Ej. María" required /><button class="primary-button" type="submit" disabled={familyBusy || !newFamilyName.trim()}>{familyBusy ? 'Guardando…' : 'Agregar'}</button></div>
              </form>
              {#if familyError}<p class="modal-error" role="alert">{familyError}</p>{/if}
              {#if familyMembers.some((member) => member.is_active && member.owner_user_id === session?.user.id)}
                <form class="family-invite-form" onsubmit={sendFamilyInvitation}>
                  <h3>Compartir acceso con un familiar</h3>
                  <p>La persona invitada necesita su propia cuenta de Calendia. El enlace vence en 24 horas.</p>
                  <label for="invite-family-member">Persona cuyos turnos vas a compartir</label>
                  <select id="invite-family-member" bind:value={selectedInviteFamilyId} onchange={() => { selectedFamilyMemberId = selectedInviteFamilyId; void loadFamilyAccess(selectedInviteFamilyId); }}>
                    {#each familyMembers.filter((member) => canSelectAppointmentFamily(member)) as member (member.id)}<option value={member.id}>{member.display_name}</option>{/each}
                  </select>
                  <label for="invite-family-email">Correo electrónico de la persona invitada</label>
                  <input id="invite-family-email" type="email" bind:value={inviteEmail} maxlength="320" autocomplete="email" placeholder="persona@correo.com" required />
                  <fieldset class="family-permissions">
                    <legend>Permisos que vas a conceder</legend>
                    <label><input type="checkbox" bind:checked={inviteCanView} disabled={inviteCanCreate || inviteCanUpdate || inviteCanCancel} /> Ver turnos e historial</label>
                    <label><input type="checkbox" bind:checked={inviteCanCreate} onchange={() => { if (inviteCanCreate) inviteCanView = true; }} /> Crear turnos</label>
                    <label><input type="checkbox" bind:checked={inviteCanUpdate} onchange={() => { if (inviteCanUpdate) inviteCanView = true; }} /> Modificar y reprogramar turnos</label>
                    <label><input type="checkbox" bind:checked={inviteCanCancel} onchange={() => { if (inviteCanCancel) inviteCanView = true; }} /> Cancelar turnos</label>
                  </fieldset>
                  {#if inviteError}<p class="modal-error" role="alert">{inviteError}</p>{/if}
                  <button class="primary-button" type="submit" disabled={inviteBusy || !inviteEmail.trim() || !selectedInviteFamilyId}>{inviteBusy ? 'Enviando…' : 'Enviar invitación'}</button>
                </form>
              {/if}
            </div>
          {/if}
        </section>

        <section class="agenda-summary-card" aria-label="Próximos turnos">
          <div class="summary-icon" aria-hidden="true">✦</div>
          <div><p>Próximos turnos</p><strong>{upcomingAppointments.length}</strong><span>{upcomingAppointments.length === 1 ? 'turno próximo' : 'turnos próximos'}</span></div>
        </section>

        <section class="upcoming-card">
          <div class="section-title-row"><h2>Lo que viene</h2><span>Fechas siguientes</span></div>
          {#if upcomingAppointments.length > 0}
            <div class="upcoming-export-actions">
              <button class="secondary-button" type="button" onclick={shareUpcomingAppointments}>Compartir imagen</button>
              
            </div>
          {/if}
          {#if loadingAppointments}
            <p class="empty-agenda">Cargando tus turnos…</p>
          {:else if upcomingAppointments.length === 0}
            <div class="empty-agenda"><span aria-hidden="true">♡</span><strong>No hay turnos próximos</strong><p>Cuando agendes uno, lo vas a encontrar acá.</p></div>
          {:else}
            {#each upcomingAppointments.slice(0, 3) as item (item.id)}
              <button class="upcoming-item" type="button" onclick={() => { selectCalendarDate(dateKey(item.starts_at)); showCalendar = true; }}>
                <span class="upcoming-date"><strong>{new Date(item.starts_at).getDate()}</strong><small>{new Intl.DateTimeFormat('es-AR',{month:'short'}).format(new Date(item.starts_at)).replace('.','')}</small></span>
                <span class="upcoming-info"><strong>{item.title}</strong><small>{formatLongDate(dateKey(item.starts_at))} · {formatAppointmentTime(item.starts_at)}{item.location ? ' · ' + item.location : ''}</small></span>
                <span class="upcoming-arrow" aria-hidden="true">›</span>
              </button>
            {/each}
          {/if}
        </section>

        <section class="calendar-section" id="calendar-section">
          <button class="calendar-toggle" type="button" aria-expanded={showCalendar} onclick={() => showCalendar = !showCalendar}>
            <span><strong>Calendario mensual</strong><small>Consultá otros días y navegá entre meses</small></span>
            <span class="calendar-toggle-action">{showCalendar ? 'Ocultar calendario −' : 'Ver calendario +'}</span>
          </button>
          {#if showCalendar}
            <section class="agenda-main-card" aria-label="Calendario de turnos">
            <div class="calendar-toolbar">
              <div>
                <h2>{monthTitle}</h2>
                <p>Seleccioná un día para ver tus turnos</p>
              </div>
              <div class="month-controls">
                <button type="button" aria-label="Mes anterior" onclick={() => changeMonth(-1)}>‹</button>
                <button type="button" aria-label="Mes siguiente" onclick={() => changeMonth(1)}>›</button>
              </div>
            </div>
            <div class="calendar-grid calendar-weekdays" aria-hidden="true">
              {#each ['Lun', 'Mar', 'Mié', 'Jue', 'Vie', 'Sáb', 'Dom'] as weekday}
                <span>{weekday}</span>
              {/each}
            </div>
            <div class="calendar-grid calendar-days">
              {#each calendarDays as day (day.key)}
                <button
                  class="calendar-day"
                  class:outside={!day.inMonth}
                  class:selected={day.selected}
                  class:has-events={day.hasAppointments}
                  class:has-scheduled={day.hasScheduled}
                  class:has-completed={day.hasCompleted}
                  class:has-cancelled={day.hasCancelled}
                  class:multiple-events={day.appointmentCount > 1}
                  type="button"
                  aria-label={`${day.key}: ${day.appointmentCount ? `${day.appointmentCount} turno(s), ${day.scheduledCount} pendiente(s), ${day.completedCount} asistido(s), ${day.cancelledCount} cancelado(s)` : 'sin turnos'}`}
                  aria-pressed={day.selected}
                  onclick={() => selectCalendarDate(day.key)}
                >
                  <span>{day.number}</span>
                  {#if day.hasAppointments}
                    <span class="calendar-day-indicators" aria-hidden="true">
                      {#if day.hasScheduled}<i class="scheduled"></i>{/if}
                      {#if day.hasCompleted}<i class="completed"></i>{/if}
                      {#if day.hasCancelled}<i class="cancelled"></i>{/if}
                    </span>
                    {#if day.appointmentCount > 1}<small class="calendar-day-count">{day.appointmentCount}</small>{/if}
                  {/if}
                </button>
              {/each}
            </div>
            <div class="calendar-legend" aria-label="Referencias del calendario">
              <span class="legend-dot scheduled"></span> Pendiente
              <span class="legend-dot completed"></span> Asistido
              <span class="legend-dot cancelled"></span> Cancelado
              <small>El número indica cuántos turnos hay ese día.</small>
            </div>
          </section>
          {/if}
        </section>

        {#if selectedDate !== todayDate}
          <section class="day-appointments selected-date-appointments">
            <div class="day-heading">
              <div><p class="eyebrow">FECHA SELECCIONADA</p><h2>{formatLongDate(selectedDate)}</h2></div>
              <button class="secondary-button" type="button" onclick={() => openNewAppointment(selectedDate)}>＋ Agregar</button>
            </div>
            {#if selectedAppointments.length === 0}
              <div class="day-empty"><span aria-hidden="true">☼</span><div><strong>No hay turnos para esta fecha</strong><p>Podés agregar una consulta en este día.</p></div></div>
            {:else}
              <div class="appointment-list">
                {#each selectedAppointments as item (item.id)}
                  <article class="appointment-card" class:cancelled={item.status === 'cancelled'} class:completed={item.status === 'completed'}>
                    <div class="appointment-time"><strong><span class="appointment-time-clock">{appointmentTimeClock(item.starts_at)}</span><small class="appointment-time-period">{appointmentTimePeriod(item.starts_at)}</small></strong><span class="appointment-time-status">{appointmentStateLabel(item)}</span></div>
                    <div class="appointment-details"><h3>{item.title}</h3>{#if item.category}<span class="appointment-category">{item.category}</span>{/if}{#if item.location}<p>{item.location}</p>{/if}{#if item.notes}<p>{item.notes}</p>{/if}</div>
                    <div class="appointment-labels">
                    <div class="appointment-label-control">
                      <button type="button" class="state-label transport-{item.transport_status}" aria-expanded={labelMenuAppointmentId === item.id && labelMenuKind === 'transport'} disabled={!canAppointment(item, 'can_update')} onclick={() => toggleLabelMenu(item.id, 'transport')}>
                        {item.transport_status === 'requested' ? '🚐 Solicitado' : item.transport_status === 'approved' ? '🚐 Aprobado' : '🚫 Sin traslado'}
                      </button>
                      {#if canAppointment(item, 'can_update') && labelMenuAppointmentId === item.id && labelMenuKind === 'transport'}
                        <div class="label-menu" role="group" aria-label="Estado del traslado">
                          <button type="button" onclick={() => updateAppointmentLabels(item, { transport_status: 'none' })}>Sin traslado</button>
                          <button type="button" onclick={() => updateAppointmentLabels(item, { transport_status: 'requested' })}>Traslado solicitado</button>
                          <button type="button" onclick={() => updateAppointmentLabels(item, { transport_status: 'approved' })}>Traslado aprobado</button>
                        </div>
                      {/if}
                    </div>
                    <div class="appointment-label-control">
                      <button type="button" class="state-label appointment-state-{item.status === 'cancelled' ? 'cancelled' : item.status === 'completed' ? 'completed' : item.rescheduled_at ? 'rescheduled' : 'pending'}" disabled={item.status === 'cancelled' || (!canAppointment(item, 'can_update') && !canAppointment(item, 'can_cancel'))} aria-expanded={labelMenuAppointmentId === item.id && labelMenuKind === 'state'} onclick={() => toggleLabelMenu(item.id, 'state')}>
                        {appointmentStateLabel(item)}
                      </button>
                      {#if (canAppointment(item, 'can_update') || canAppointment(item, 'can_cancel')) && labelMenuAppointmentId === item.id && labelMenuKind === 'state'}
                        <div class="label-menu" role="group" aria-label="Estado del turno">
                          {#if item.status === 'scheduled'}
                            {#if canAppointment(item, 'can_update')}
                              <button type="button" onclick={() => chooseAppointmentState(item, 'completed')}>Turno asistido</button>
                              <button type="button" onclick={() => chooseAppointmentState(item, 'reschedule')}>Reprogramar</button>
                            {/if}
                            {#if canAppointment(item, 'can_cancel')}
                              <button type="button" class="cancel-action" onclick={() => chooseAppointmentState(item, 'cancel')}>Cancelar turno</button>
                            {/if}
                          {:else if item.status === 'completed' && canAppointment(item, 'can_update')}
                            <button type="button" onclick={() => chooseAppointmentState(item, 'pending')}>Volver a pendiente</button>
                          {/if}
                        </div>
                      {/if}
                    </div>
                  </div>
                  {#if item.status === 'scheduled' && (canAppointment(item, 'can_update') || canAppointment(item, 'can_cancel'))}
                    <div class="appointment-actions">
                      {#if canAppointment(item, 'can_update')}<button type="button" onclick={() => openEditAppointment(item)}>Editar</button>{/if}
                      {#if canAppointment(item, 'can_cancel')}<button type="button" class="cancel-action" onclick={() => cancelAppointment(item)}>Cancelar</button>{/if}
                    </div>
                  {/if}
                  </article>
                {/each}
              </div>
            {/if}
          </section>
        {/if}

        <section class="history-section" id="history-section">
          <button class="history-toggle" type="button" aria-expanded={showHistory} onclick={() => showHistory = !showHistory}>
            <span><strong>Historial de turnos</strong><small>Turnos pasados y cambios importantes</small></span><span>{showHistory ? '−' : '+'}</span>
          </button>
          {#if showHistory}
            <div class="history-subsection">
              <h3>Últimos cambios (hasta 5)</h3>
              {#if stateHistoryLoading}
                <p class="history-feedback">Cargando cambios…</p>
              {:else if stateHistoryError}
                <p class="history-feedback" role="status">{stateHistoryError}</p>
              {:else if stateHistory.length === 0}
                <p class="history-feedback">Todavía no hay cambios registrados.</p>
              {:else}
                <div class="history-list state-history-list">
                  {#each stateHistory.slice(0, 5) as event (event.id)}
                    {@const appointment = appointments.find((item) => item.id === event.appointment_id)}
                    <details class="state-history-item">
                      <summary class="state-history-heading">
                        <strong>{appointment?.title ?? 'Turno'}</strong>
                        <time datetime={event.created_at}>{formatHistoryTimestamp(event.created_at)}</time>
                      </summary>
                      <p>{historyFieldLabel(event.field)}: <span>{historyValueLabel(event.field, event.from_value)}</span> → <strong>{historyValueLabel(event.field, event.to_value)}</strong></p>
                      <small>{event.actor_user_id === session.user.id ? 'Modificado por vos' : 'Modificado desde otra cuenta autorizada'}</small>
                    </details>
                  {/each}
                </div>
              {/if}
            </div>
            <div class="history-subsection appointment-history-subsection">
              <h3>Turnos anteriores y cancelados</h3>
              {#if historyAppointments.length === 0}
                <p class="empty-agenda history-empty">Todavía no hay turnos anteriores o cancelados.</p>
              {:else}
                <div class="history-list">
                  {#each historyAppointments as item (item.id)}
                    <div class="history-item"><span>{formatLongDate(dateKey(item.starts_at))}</span><strong>{item.title}</strong><small>{item.status === 'cancelled' ? 'Cancelado' : item.status === 'completed' ? 'Realizado' : 'Pendiente'}</small></div>
                  {/each}
                </div>
              {/if}
            </div>
          {/if}
        </section>

        <nav class="mobile-bottom-nav" aria-label="Navegación principal">
          <button type="button" onclick={() => document.getElementById('today-section')?.scrollIntoView({ behavior: 'smooth' })}><span aria-hidden="true">⌂</span><small>Inicio</small></button>
          <button type="button" onclick={() => { showCalendar = true; document.getElementById('calendar-section')?.scrollIntoView({ behavior: 'smooth' }); }}><span aria-hidden="true">▦</span><small>Agenda</small></button>
          <button class="mobile-add-button" type="button" aria-label="Nuevo turno" onclick={() => openNewAppointment()}><span aria-hidden="true">＋</span></button>
          <button type="button" onclick={() => document.getElementById('family-section')?.scrollIntoView({ behavior: 'smooth' })}><span aria-hidden="true">♡</span><small>Familia</small></button>
          <button type="button" onclick={() => document.getElementById('history-section')?.scrollIntoView({ behavior: 'smooth' })}><span aria-hidden="true">◷</span><small>Historial</small></button>
        </nav>
        <div class="agenda-account">
          <span>{session.user.email}</span>
          <button class="text-button" type="button" onclick={signOut} disabled={busy || savingAppointment}>{busy ? 'Cerrando…' : 'Cerrar sesión'}</button>
        </div>
      </section>

      {#if showPreferences}
        <div class="modal-backdrop preferences-backdrop" role="presentation" onclick={(event) => { if (event.target === event.currentTarget) showPreferences = false; }}>
          <div class="appointment-modal preferences-modal" role="dialog" aria-modal="true" aria-labelledby="preferences-title">
            <div class="modal-heading">
              <div><p class="eyebrow">PERSONALIZÁ CALENDIA</p><h2 id="preferences-title">Preferencias</h2></div>
              <button class="icon-button" type="button" aria-label="Cerrar preferencias" onclick={() => showPreferences = false}>×</button>
            </div>
            <section class="preference-group" aria-labelledby="zoom-title">
              <div><h3 id="zoom-title">Tamaño de la aplicación</h3><p>Elegí el tamaño que te resulte más cómodo. Se aplica a toda la interfaz.</p></div>
              <div class="zoom-options" role="group" aria-label="Nivel de zoom">
                {#each ['100', '110', '125', '150'] as level}
                  <button type="button" class:active={zoomLevel === level} aria-pressed={zoomLevel === level} onclick={() => applyZoom(level as ZoomLevel)}>{level}%</button>
                {/each}
              </div>
            </section>
            {#if session}
            <section class="preference-group" aria-labelledby="reminders-title">
              <div><h3 id="reminders-title">Recordatorios de turnos</h3><p>Elegí cuándo querés recibir avisos antes de cada turno. El plazo se calcula desde la fecha agendada del turno.</p></div>
              {#if notificationPreferencesLoaded}<small class="preference-loaded">Preferencias sincronizadas con tu cuenta.</small>{/if}
              <label class="preference-switch"><span><strong>Recibir notificaciones de mis turnos</strong><small>Podés desactivar todos los recordatorios de tu cuenta cuando quieras.</small></span><input type="checkbox" bind:checked={reminderPushEnabled} onchange={() => notificationSaveFeedback = ''} /></label>
              <label class="preference-switch"><span><strong>Recordatorio anticipado</strong><small>Activá o desactivá el aviso previo.</small></span><input type="checkbox" bind:checked={reminderAdvanceEnabled} onchange={() => notificationSaveFeedback = ''} /></label>
              <label class="preference-day-field" for="reminder-advance-days"><span><strong>¿Cuántos días antes?</strong><small>Podés elegir entre 1 y 30 días. El valor inicial es 5.</small></span><input id="reminder-advance-days" type="number" class="preference-days-input" min="1" max="30" step="1" bind:value={reminderAdvanceDays} oninput={() => notificationSaveFeedback = ''} disabled={!reminderAdvanceEnabled} /></label>
              <label class="preference-switch"><span><strong>1 día antes</strong><small>Un recordatorio cercano al turno.</small></span><input type="checkbox" bind:checked={reminderOneDay} onchange={() => notificationSaveFeedback = ''} /></label>
            </section>
            <section class="preference-group" aria-labelledby="family-notification-title">
              <div>
                <h3 id="family-notification-title">Avisos de turnos compartidos</h3>
                <p>Como persona con acceso delegado, podés aceptar o rechazar por separado los recordatorios de cada perfil familiar. El titular no puede activar este consentimiento por vos.</p>
              </div>
              {#if familyNotificationPreferencesLoading}
                <p class="preference-note" role="status">Cargando preferencias familiares…</p>
              {:else if delegatedNotificationMembers().length === 0}
                <p class="preference-note">Todavía no tenés perfiles familiares compartidos con permiso para consultar turnos.</p>
              {:else if familyNotificationPreferencesAvailable === false}
                <p class="preference-note" role="status">{familyNotificationPreferencesError || 'La configuración de avisos familiares todavía no está disponible.'}</p>
              {:else}
                {#each delegatedNotificationMembers() as member (member.id)}
                  <div class="family-notification-card">
                    <div class="family-notification-heading">
                      <strong>{member.display_name}</strong>
                      <small>{familyNotificationPreference(member.id).push_enabled ? 'Consentimiento activado' : 'Consentimiento desactivado'}</small>
                    </div>
                    <label class="preference-switch">
                      <span><strong>Recibir avisos de sus turnos</strong><small>Es un consentimiento independiente para este familiar.</small></span>
                      <input type="checkbox"
                        checked={familyNotificationPreference(member.id).push_enabled}
                        disabled={familyNotificationSavingId !== ''}
                        onchange={(event) => void saveFamilyNotificationPreference(member.id, { push_enabled: event.currentTarget.checked })} />
                    </label>
                    <label class="preference-switch">
                      <span><strong>Recordatorio anticipado</strong><small>Configuralo según tu preferencia.</small></span>
                      <input type="checkbox"
                        checked={familyNotificationPreference(member.id).reminder_advance_enabled}
                        disabled={!familyNotificationPreference(member.id).push_enabled || familyNotificationSavingId !== ''}
                        onchange={(event) => void saveFamilyNotificationPreference(member.id, { reminder_advance_enabled: event.currentTarget.checked })} />
                    </label>
                    <label class="preference-day-field" for={'family-reminder-days-' + member.id}>
                      <span><strong>¿Cuántos días antes?</strong><small>Entre 1 y 30 días. Valor inicial: 5.</small></span>
                      <input id={'family-reminder-days-' + member.id} type="number" class="preference-days-input" min="1" max="30" step="1"
                        value={familyNotificationPreference(member.id).reminder_advance_days}
                        disabled={!familyNotificationPreference(member.id).push_enabled || !familyNotificationPreference(member.id).reminder_advance_enabled || familyNotificationSavingId !== ''}
                        onchange={(event) => void saveFamilyNotificationPreference(member.id, { reminder_advance_days: Number(event.currentTarget.value) })} />
                    </label>
                    <label class="preference-switch">
                      <span><strong>1 día antes</strong><small>Un aviso adicional el día previo.</small></span>
                      <input type="checkbox"
                        checked={familyNotificationPreference(member.id).reminder_1_day_enabled}
                        disabled={!familyNotificationPreference(member.id).push_enabled || familyNotificationSavingId !== ''}
                        onchange={(event) => void saveFamilyNotificationPreference(member.id, { reminder_1_day_enabled: event.currentTarget.checked })} />
                    </label>
                    {#if familyNotificationSavingId === member.id}
                      <small class="preference-loaded" role="status">Guardando cambios…</small>
                    {/if}
                  </div>
                {/each}
                <p class="preference-note">Los turnos propios y los compartidos se notificarán por separado. Estos avisos no se enviarán hasta que Calendia tenga habilitado el servicio seguro de notificaciones.</p>
              {/if}
              {#if familyNotificationPreferencesError && familyNotificationPreferencesAvailable !== false}
                <p class="form-error" role="alert">{familyNotificationPreferencesError}</p>
              {/if}
            </section>
            <section class="preference-group" aria-labelledby="push-title">
              <div><h3 id="push-title">Notificaciones en este dispositivo</h3><p>Autorizá a Calendia a enviar recordatorios a este dispositivo. Podés cambiar el permiso desde sus ajustes cuando quieras.</p></div>
              <div class="permission-status"><span>Permiso del dispositivo</span><strong>{notificationPermission === 'granted' ? 'Permitido' : notificationPermission === 'denied' ? 'Bloqueado en los ajustes' : 'Todavía no solicitado'}</strong></div>
              <div class="permission-status"><span>Registro en Calendia</span><strong>{pushSubscriptionRegistered ? 'Registrado' : 'Sin registrar'}</strong></div>
              {#if pushServiceStatus === 'checking'}
                <p class="preference-note" role="status">Comprobando la disponibilidad de las notificaciones…</p>
              {:else if pushServiceStatus === 'unsupported' || pushServiceStatus === 'unavailable'}
                <p class="preference-note" role="status">{pushServiceMessage}</p>
              {:else if !pushSubscriptionRegistered && notificationPermission !== 'denied'}
                <button class="secondary-button" type="button" onclick={requestNotificationPermission}>{notificationPermission === 'granted' ? 'Registrar este dispositivo' : 'Activar notificaciones en este dispositivo'}</button>
              {:else if notificationPermission === 'denied' && !pushSubscriptionRegistered}
                <p class="preference-note">Las notificaciones están bloqueadas para Calendia. Habilitalas desde los ajustes de permisos de este dispositivo y volvé a abrir esta sección.</p>
              {:else}
                <p class="preference-note">Este dispositivo está registrado. Podés desactivar los recordatorios desde las preferencias o revocar el permiso desde los ajustes del dispositivo.</p>
              {/if}
              {#if pushRegistrationError}
                <p class="form-error" role="alert" aria-live="polite">{pushRegistrationError}</p>
              {/if}
            </section>
            {:else}
              <p class="preference-note">Iniciá sesión para configurar los recordatorios de tu cuenta.</p>
            {/if}
            {#if notificationPreferencesError}<p class="form-error" role="alert">{notificationPreferencesError}</p>{/if}
            {#if notificationSaveFeedback}<p class="preference-save-success" role="status" aria-live="polite">✓ {notificationSaveFeedback}</p>{/if}
            <div class="modal-actions">
              <button class="secondary-button" type="button" onclick={() => showPreferences = false}>Cerrar</button>
              {#if session}
                <button class="primary-button" type="button" onclick={saveNotificationPreferences} disabled={notificationSaving}>{notificationSaving ? 'Guardando…' : 'Guardar preferencias'}</button>
              {/if}
            </div>
          </div>
        </div>
      {/if}

      {#if confirmationRequest}
        <div class="modal-backdrop confirmation-backdrop" role="presentation" onclick={(event) => { if (event.target === event.currentTarget) settleConfirmation(false); }}>
          <div class="appointment-modal confirmation-modal" role="alertdialog" aria-modal="true" aria-labelledby="confirmation-title" aria-describedby="confirmation-message">
            <div class="modal-heading"><div><p class="eyebrow">CONFIRMAR ACCIÓN</p><h2 id="confirmation-title">{confirmationRequest.title}</h2></div></div>
            <p id="confirmation-message" class="confirmation-message">{confirmationRequest.message}</p>
            <div class="modal-actions">
              <button class="secondary-button" type="button" onclick={() => settleConfirmation(false)}>Volver</button>
              <button class:danger-button={confirmationRequest.destructive} class="primary-button" type="button" onclick={() => settleConfirmation(true)}>{confirmationRequest.confirmLabel}</button>
            </div>
          </div>
        </div>
      {/if}

      {#if showAppointmentForm}
        <div class="modal-backdrop" role="presentation" onclick={(event) => { if (event.target === event.currentTarget) showAppointmentForm = false; }}>
          <div class="appointment-modal" role="dialog" aria-modal="true" aria-labelledby="appointment-modal-title">
            <div class="modal-heading"><div><p class="eyebrow">{editingAppointmentId ? isReschedulingAppointment ? 'REPROGRAMÁ TU AGENDA' : 'ACTUALIZÁ TU AGENDA' : 'NUEVA CONSULTA'}</p><h2 id="appointment-modal-title">{editingAppointmentId ? isReschedulingAppointment ? 'Reprogramar turno' : 'Editar turno' : 'Agendar un turno'}</h2></div><button type="button" aria-label="Cerrar" onclick={() => showAppointmentForm = false}>×</button></div>
            <form class="appointment-form" onsubmit={saveAppointment}>
              <label for="appointment-title">Motivo o especialidad</label>
              <input id="appointment-title" bind:value={formTitle} maxlength="120" placeholder="Ej. Consulta clínica" required />
              <label for="appointment-category">Categoría <span>(opcional)</span></label>
              <input id="appointment-category" bind:value={formCategory} maxlength="80" placeholder="Ej. Control, estudio, consulta" />
              <div class="form-two-columns">
                <div class="appointment-date-field"><label for="appointment-date">Fecha</label><div class="appointment-date-input-row"><input id="appointment-date" type="text" inputmode="numeric" autocomplete="off" placeholder="DD/MM/AAAA" value={formDateManual} oninput={(event) => handleManualAppointmentDate(event.currentTarget.value)} required /><button type="button" class="date-picker-trigger" aria-label="Abrir calendario de fecha" aria-expanded={showAppointmentDatePicker} onclick={() => { showTimePicker = false; showAppointmentDatePicker = !showAppointmentDatePicker; }}>▦</button></div>{#if showAppointmentDatePicker}<div class="appointment-date-picker"><div class="appointment-date-picker-heading"><button type="button" aria-label="Mes anterior" onclick={() => appointmentDatePickerMonth = new Date(appointmentDatePickerMonth.getFullYear(), appointmentDatePickerMonth.getMonth() - 1, 1)}>‹</button><strong>{appointmentDatePickerTitle}</strong><button type="button" aria-label="Mes siguiente" onclick={() => appointmentDatePickerMonth = new Date(appointmentDatePickerMonth.getFullYear(), appointmentDatePickerMonth.getMonth() + 1, 1)}>›</button></div><div class="appointment-date-picker-grid appointment-date-picker-weekdays">{#each ['Lu','Ma','Mi','Ju','Vi','Sá','Do'] as weekday}<span>{weekday}</span>{/each}</div><div class="appointment-date-picker-grid">{#each appointmentDatePickerDays as day (day.key)}<button type="button" class:outside={!day.inMonth} class:selected={day.selected} onclick={() => setAppointmentDate(day.key)}>{day.number}</button>{/each}</div></div>{/if}</div>
                <div class="appointment-time-field"><label for="appointment-time">Hora</label><div class="appointment-time-input-row"><input id="appointment-time" type="text" inputmode="numeric" autocomplete="off" placeholder="HH:MM" bind:value={formTime} maxlength="5" pattern="([01][0-9]|2[0-3]):[0-5][0-9]" required /><button type="button" class="time-picker-trigger" aria-label="Abrir selector de hora" aria-expanded={showTimePicker} onclick={() => { showAppointmentDatePicker = false; showTimePicker = !showTimePicker; }}>◷</button></div>{#if showTimePicker}<div class="appointment-time-picker" role="group" aria-label="Seleccionar hora"><div class="time-picker-column"><strong>Hora</strong><div>{#each timePickerHours as hour}<button type="button" class:selected={formTime.split(':')[0] === hour} aria-pressed={formTime.split(':')[0] === hour} onclick={() => setFormTimePart('hour', hour)}>{hour}</button>{/each}</div></div><span class="time-picker-separator">:</span><div class="time-picker-column"><strong>Minutos</strong><div>{#each timePickerMinutes as minute}<button type="button" class:selected={formTime.split(':')[1] === minute} aria-pressed={formTime.split(':')[1] === minute} onclick={() => setFormTimePart('minute', minute)}>{minute}</button>{/each}</div></div></div>{/if}</div>
              </div>
              <label for="appointment-location">Dirección o nombre de la clínica <span>(opcional)</span></label>
              <input id="appointment-location" bind:value={formLocation} maxlength="240" placeholder="Ej. Clínica Modelo o Av. Mitre 1234, Quilmes" />
              <label for="appointment-family">¿Para quién es el turno? <span>(opcional)</span></label>
              <select id="appointment-family" bind:value={formFamilyMemberId}><option value="">Para mí</option>{#each familyMembers.filter((member) => canSelectAppointmentFamily(member)) as member (member.id)}<option value={member.id}>{member.display_name}</option>{/each}</select>
              <label for="appointment-notes">Notas <span>(opcional)</span></label>
              <textarea id="appointment-notes" bind:value={formNotes} maxlength="4000" rows="3" placeholder="Información que quieras recordar…"></textarea>
              {#if agendaError}<p class="modal-error" role="alert">{agendaError}</p>{/if}
              <div class="modal-actions"><button class="secondary-button" type="button" onclick={() => showAppointmentForm = false}>Volver</button><button class="primary-button" type="submit" disabled={savingAppointment}>{savingAppointment ? 'Guardando…' : isReschedulingAppointment ? 'Confirmar reprogramación' : editingAppointmentId ? 'Guardar cambios' : 'Agendar turno'}</button></div>
            </form>
          </div>
        </div>
      {/if}
    {:else}
      <section class="auth-intro">
        <div class="welcome-icon" aria-hidden="true">
          <svg viewBox="0 0 28 28"><path d="M14 3v22M3 14h22" /><path d="M7.5 7.5 20.5 20.5M20.5 7.5 7.5 20.5" /></svg>
        </div>
        <p class="eyebrow">TU SALUD, MEJOR ORGANIZADA</p>
        <h1 class="auth-title">{#if mode === 'login'}<span>Tus turnos, siempre</span><span>en orden.</span>{:else if mode === 'signup'}Creá tu espacio.{:else if mode === 'forgot'}Recuperá el acceso.{:else}Una nueva contraseña.{/if}</h1>
        <p class="intro">{pendingFamilyInvitationToken ? 'Recibiste una invitación. Ingresá o creá tu cuenta con el mismo correo al que llegó el mensaje para poder aceptarla.' : mode === 'signup' ? 'Un lugar privado para organizar tus consultas y cuidar tu salud.' : mode === 'forgot' ? 'Te vamos a enviar un enlace seguro para recuperar tu cuenta.' : mode === 'update-password' ? 'Elegí una contraseña nueva para seguir usando Calendia.' : 'Tu agenda personal de salud, simple y segura.'}</p>
      </section>

      <section class="auth-card" aria-labelledby="form-title">
        <div class="form-heading">
          <h2 id="form-title">{mode === 'signup' ? 'Crear cuenta' : mode === 'forgot' ? 'Restablecer contraseña' : mode === 'update-password' ? 'Cambiar contraseña' : 'Iniciar sesión'}</h2>
          <p>{mode === 'signup' ? 'Empezá creando tu cuenta personal.' : mode === 'forgot' ? 'Ingresá el correo asociado a tu cuenta.' : mode === 'update-password' ? 'Usá una contraseña segura de al menos 8 caracteres.' : 'Ingresá para acceder a tu agenda.'}</p>
        </div>

        <form onsubmit={handleSubmit}>
          <label for="email">Correo electrónico</label>
          <input id="email" type="email" bind:value={email} autocomplete="email" placeholder="tu@correo.com" required disabled={mode === 'update-password'} />

          {#if mode !== 'forgot'}
            <div class="field-label-row">
              <label for="password">{mode === 'update-password' ? 'Nueva contraseña' : 'Contraseña'}</label>
              {#if mode === 'login'}
                <button class="text-button" type="button" onclick={() => changeMode('forgot')}>¿La olvidaste?</button>
              {/if}
            </div>
            <div class="password-field">
              <input id="password" type={showPassword ? 'text' : 'password'} bind:value={password} autocomplete={mode === 'signup' || mode === 'update-password' ? 'new-password' : rememberCredentials ? 'current-password' : 'off'} placeholder="Mínimo 8 caracteres" minlength="8" required />
              <button class="password-toggle" type="button" aria-label={showPassword ? 'Ocultar contraseña' : 'Mostrar contraseña'} onclick={() => showPassword = !showPassword}>
                {#if showPassword}
                  <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M3 3 21 21M10.6 10.6a2 2 0 0 0 2.8 2.8" /><path d="M9.9 5.2A10.8 10.8 0 0 1 12 5c5.5 0 9 7 9 7a15 15 0 0 1-3 3.8M6.2 6.2C3.9 7.8 3 12 3 12s3.5 7 9 7c1.2 0 2.3-.3 3.3-.8" /></svg>
                {:else}
                  <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M2.5 12s3.5-7 9.5-7 9.5 7 9.5 7-3.5 7-9.5 7-9.5-7-9.5-7Z" /><circle cx="12" cy="12" r="3" /></svg>
                {/if}
              </button>
            </div>
            {#if mode === 'signup' || mode === 'update-password'}
              <div class="password-strength" aria-live="polite">
                <div class="strength-heading">
                  <span>Seguridad de la contraseña</span>
                  <strong>{passwordStrength.label}</strong>
                </div>
                <div class="strength-track" role="progressbar" aria-label="Fortaleza de la contraseña" aria-valuemin="0" aria-valuemax="100" aria-valuenow={passwordStrength.percent}>
                  <span class="strength-fill strength-{passwordStrength.score}" style:width="{passwordStrength.percent}%"></span>
                </div>
                <ul class="password-requirements">
                  {#each passwordRequirements as requirement}
                    <li class:met={requirement.met}>
                      <span aria-hidden="true">{requirement.met ? '✓' : '○'}</span>
                      {requirement.label}
                    </li>
                  {/each}
                </ul>
              </div>
            {/if}
          {/if}

          {#if mode === 'login'}
            <div class="auth-options">
              <label class="auth-option"><input type="checkbox" bind:checked={keepSessionSignedIn} /> Mantener sesión iniciada</label>
              <label class="auth-option"><input type="checkbox" bind:checked={rememberCredentials} /> Recordar mis credenciales</label>
              {#if rememberCredentials}<p class="auth-options-note">El correo se recuerda en este dispositivo. La contraseña queda a cargo del gestor seguro de tu navegador.</p>{/if}
            </div>
          {/if}

          {#if mode === 'signup' || mode === 'update-password'}
            <label for="confirm-password">Repetir contraseña</label>
            <div class="password-field">
              <input id="confirm-password" type={showPassword ? 'text' : 'password'} bind:value={confirmPassword} autocomplete="new-password" placeholder="Volvé a escribirla" minlength="8" required />
            </div>
          {/if}

          {#if message}
            <div class="form-message {messageType}" role="status" aria-live="polite">{message}</div>
          {/if}

          <button class="primary-button" type="submit" disabled={busy}>
            {busy ? 'Un momento…' : mode === 'signup' ? 'Crear mi cuenta' : mode === 'forgot' ? 'Enviar enlace' : mode === 'update-password' ? 'Guardar contraseña' : 'Iniciar sesión'}
          </button>
        </form>

        <div class="form-footer">
          {#if mode === 'login'}
            <span>¿Todavía no tenés cuenta?</span>
            <button class="text-button" type="button" onclick={() => changeMode('signup')}>Crear cuenta</button>
          {:else if mode === 'signup'}
            <span>¿Ya tenés una cuenta?</span>
            <button class="text-button" type="button" onclick={() => changeMode('login')}>Iniciar sesión</button>
          {:else}
            <button class="text-button" type="button" onclick={() => changeMode('login')}>Volver al inicio de sesión</button>
          {/if}
        </div>
      </section>
    {/if}

    <p class="privacy-note">
      <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 3 19 6v5c0 4.7-2.9 8-7 10-4.1-2-7-5.3-7-10V6l7-3Z" /><path d="m9 12 2 2 4-4" /></svg>
      Tu información personal merece estar protegida.
    </p>
  </main>

  <footer class="footer">
    <span class="footer-brand">Calendia</span>
    <span>© {currentYear}</span>
  </footer>
</div>