<script lang="ts">
  import { onMount } from 'svelte';
  import { supabase, isSupabaseConfigured } from './lib/supabase';
  import { offlineAppointments, type PendingAppointmentOperation } from './lib/offline';
  import { persistAppointmentLocally, syncPendingAppointments } from './lib/appointment-sync';
  import { withAccountLock } from './lib/account-lock';
  import { isSessionExpired, latestActivityTimestamp, SESSION_IDLE_TIMEOUT_MS } from './lib/session-policy';
  import type { Session } from '@supabase/supabase-js';

  type Theme = 'light' | 'dark';
  type AuthMode = 'login' | 'signup' | 'forgot' | 'update-password';

  let theme = $state<Theme>('light');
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
    const invitationTokenFromUrl = new URLSearchParams(window.location.search).get('family_invitation')
      ?? invitationHash.get('family_invitation') ?? '';
    try {
      const storedInvitationToken = sessionStorage.getItem('calendia-pending-family-invitation') ?? '';
      const invitationToken = /^[0-9a-f]{64}$/i.test(invitationTokenFromUrl)
        ? invitationTokenFromUrl.toLowerCase()
        : /^[0-9a-f]{64}$/i.test(storedInvitationToken) ? storedInvitationToken.toLowerCase() : '';
      if (invitationToken) {
        pendingFamilyInvitationToken = invitationToken;
        sessionStorage.setItem('calendia-pending-family-invitation', invitationToken);
      } else {
        sessionStorage.removeItem('calendia-pending-family-invitation');
      }
    } catch {
      // Si el almacenamiento de sesión está bloqueado, se conserva el token de la URL.
      if (/^[0-9a-f]{64}$/i.test(invitationTokenFromUrl)) {
        pendingFamilyInvitationToken = invitationTokenFromUrl.toLowerCase();
      }
    }
    if (!supabase) return;

    void supabase.auth.getSession().then(({ data, error }) => {
      if (error || !data.session) return;
      session = data.session;
      if (pendingFamilyInvitationToken) void acceptPendingFamilyInvitation();
      if (isSessionExpired(keepSessionSignedIn, readLastActivity())) {
        void expireIdleSession();
      } else if (!keepSessionSignedIn && !hasStoredLastActivity()) {
        recordActivity();
      }
    });

    const { data: authListener } = supabase.auth.onAuthStateChange((event, nextSession) => {
      session = nextSession;
      // Supabase recomienda no ejecutar llamadas async al cliente Auth dentro
      // de su propio callback: diferimos la aceptación para evitar bloquear el lock.
      if (nextSession && pendingFamilyInvitationToken) {
        queueMicrotask(() => {
          if (session?.user.id === nextSession.user.id && pendingFamilyInvitationToken) {
            void acceptPendingFamilyInvitation();
          }
        });
      }
      if (nextSession && !keepSessionSignedIn && !hasStoredLastActivity()) recordActivity();
      if (event === 'PASSWORD_RECOVERY') {
        email = nextSession?.user.email ?? email;
        changeMode('update-password');
        notify('Elegí una contraseña nueva para tu cuenta.', 'info');
      }
    });

    const handleActivity = () => {
      recordActivity();
      if (session && selectedFamilyMemberId && familyMembers.some((member) => member.id === selectedFamilyMemberId && member.owner_user_id === session?.user.id)) {
        void loadFamilyAccess(selectedFamilyMemberId);
      }
    };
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
      pendingFamilyInvitations = [];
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
    const handleAppResume = () => {
      if (document.visibilityState !== 'visible' || !session) return;
      // Si quedó una invitación sin aceptar por un fallo transitorio, reintentamos
      // al volver a la app. Si ya fue aceptada, sincronizamos permisos y turnos.
      if (pendingFamilyInvitationToken) void acceptPendingFamilyInvitation();
      else void loadAppointments();
    };
    window.addEventListener('focus', handleActivity);
    window.addEventListener('focus', handleAppResume);
    window.addEventListener('pageshow', handleAppResume);
    document.addEventListener('visibilitychange', handleAppResume);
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
      window.removeEventListener('focus', handleAppResume);
      window.removeEventListener('pageshow', handleAppResume);
      document.removeEventListener('visibilitychange', handleAppResume);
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
  type MyFamilyAccess = {
    owner_user_id: string;
    family_member_id: string;
    can_view: boolean;
    can_create: boolean;
    can_update: boolean;
    can_cancel: boolean;
  };
  let myFamilyAccess = $state<MyFamilyAccess[]>([]);
  type PendingFamilyInvitation = { invitation_id: string; family_member_name: string; created_at: string; expires_at: string };
  let pendingFamilyInvitations = $state<PendingFamilyInvitation[]>([]);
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
  let selectedFamilyMemberId = $state('');
  let familyPanelMode = $state<'add' | 'edit' | 'invite' | ''>('');
  let familyPanelMemberId = $state('');
  let familyFormName = $state('');
  let familyFormEmail = $state('');
  let familyFormCanView = $state(true);
  let familyFormCanCreate = $state(false);
  let familyFormCanUpdate = $state(false);
  let familyFormCanCancel = $state(false);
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
  let selectedInviteFamilyId = $state('');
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
  let hasExplicitlySelectedDate = $state(false);
  let expandedUpcomingAppointmentId = $state<string | null>(null);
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

  async function loadMyPendingFamilyInvitations() {
    if (!supabase || !session || !navigator.onLine) {
      pendingFamilyInvitations = [];
      return;
    }
    const currentUserId = session.user.id;
    const { data, error } = await supabase.rpc('list_my_pending_family_invitations');
    if (session?.user.id !== currentUserId) return;
    if (error) {
      // La consulta se habilita mediante una migración; si todavía no está
      // desplegada, la agenda y los turnos compartidos siguen funcionando.
      pendingFamilyInvitations = [];
      return;
    }
    pendingFamilyInvitations = (data ?? []) as PendingFamilyInvitation[];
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

  async function deliverFamilyInvitation(
    familyMemberId: string,
    email: string,
    permissions: { can_view: boolean; can_create: boolean; can_update: boolean; can_cancel: boolean }
  ) {
    if (!session) throw new Error('Iniciá sesión nuevamente para enviar la invitación.');
    const response = await fetch('/api/family-invitations', {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        Authorization: `Bearer ${session.access_token}`,
      },
      body: JSON.stringify({ family_member_id: familyMemberId, email: email.trim(), ...permissions }),
    });
    let result: { error?: string; message?: string } = {};
    try { result = await response.json() as { error?: string; message?: string }; }
    catch { throw new Error('El servidor respondió de forma inesperada. Intentá nuevamente.'); }
    if (!response.ok) throw new Error(result.error || 'No pudimos enviar la invitación.');
    await loadFamilyAccess(familyMemberId);
    return result.message || 'Enviamos la invitación por correo.';
  }

  function openFamilyPanel(mode: 'add' | 'edit' | 'invite', member?: FamilyMember) {
    familyPanelMode = mode;
    familyPanelMemberId = member?.id ?? '';
    familyFormName = member?.display_name ?? '';
    familyFormEmail = '';
    familyFormCanView = true;
    familyFormCanCreate = false;
    familyFormCanUpdate = false;
    familyFormCanCancel = false;
    familyError = '';
    inviteError = '';
    if (member) {
      selectedFamilyMemberId = member.id;
      selectedInviteFamilyId = member.id;
      void loadFamilyAccess(member.id);
    }
  }

  async function saveFamilyMember(event: SubmitEvent) {
    event.preventDefault();
    const ownerUserId = session?.user.id;
    const displayName = familyFormName.trim();
    if (!supabase || !ownerUserId || familyBusy || !displayName || displayName.length > 100) return;
    familyBusy = true;
    familyError = '';
    try {
      let member: FamilyMember;
      if (familyPanelMode === 'edit') {
        const current = familyMembers.find((item) => item.id === familyPanelMemberId && item.owner_user_id === ownerUserId);
        if (!current) throw new Error('No encontramos el familiar que querés editar.');
        const { data, error } = await supabase.from('family_members')
          .update({ display_name: displayName })
          .eq('id', current.id).eq('owner_user_id', ownerUserId)
          .select('id,owner_user_id,display_name,relationship_label,is_active').single();
        if (error) throw error;
        member = data as FamilyMember;
        familyMembers = familyMembers.map((item) => item.id === member.id ? member : item);
      } else {
        const { data, error } = await supabase.from('family_members')
          .insert({ owner_user_id: ownerUserId, display_name: displayName })
          .select('id,owner_user_id,display_name,relationship_label,is_active').single();
        if (error) throw error;
        member = data as FamilyMember;
        familyMembers = [...familyMembers, member].sort((a, b) => a.display_name.localeCompare(b.display_name, 'es'));
      }
      selectedFamilyMemberId = member.id;
      selectedInviteFamilyId = member.id;
      familyPanelMemberId = member.id;
      if (familyFormEmail.trim()) {
        try {
          const sent = await deliverFamilyInvitation(member.id, familyFormEmail, {
            can_view: familyFormCanView, can_create: familyFormCanCreate,
            can_update: familyFormCanUpdate, can_cancel: familyFormCanCancel,
          });
          agendaNotice = `${familyPanelMode === 'edit' ? 'Actualizamos el familiar.' : 'Agregamos a tu familiar.'} ${sent}`;
        } catch (error) {
          familyError = error instanceof Error ? error.message : 'Guardamos el familiar, pero no pudimos enviar la invitación.';
          agendaNotice = familyPanelMode === 'edit' ? 'Actualizamos los datos del familiar.' : 'Agregamos a tu familiar. Podés invitarlo desde su tarjeta.';
        }
      } else {
        agendaNotice = familyPanelMode === 'edit'
          ? 'Actualizamos los datos del familiar.'
          : 'Agregamos a tu familiar. Ya podés asociarlo a un turno o invitarlo.';
      }
      familyPanelMode = '';
      familyFormName = '';
      familyFormEmail = '';
    } catch (error) {
      familyError = error instanceof Error ? error.message : 'No pudimos guardar los datos del familiar. Intentá nuevamente.';
    } finally {
      familyBusy = false;
    }
  }

  async function sendFamilyInvitation(event: SubmitEvent) {
    event.preventDefault();
    if (!familyPanelMemberId || inviteBusy || !familyFormEmail.trim()) return;
    inviteBusy = true;
    inviteError = '';
    try {
      const message = await deliverFamilyInvitation(familyPanelMemberId, familyFormEmail, {
        can_view: familyFormCanView, can_create: familyFormCanCreate,
        can_update: familyFormCanUpdate, can_cancel: familyFormCanCancel,
      });
      agendaNotice = message;
      familyFormEmail = '';
      familyPanelMode = '';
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
    acceptingFamilyInvitation = true;
    try {
      const tokenBytes = new Uint8Array(pendingFamilyInvitationToken.match(/.{2}/g)!.map((part) => Number.parseInt(part, 16)));
      const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', tokenBytes));
      const tokenHash = `\\x${Array.from(digest, (byte) => byte.toString(16).padStart(2, '0')).join('')}`;
      const { data, error } = await supabase.rpc('accept_family_invitation', { p_token_hash: tokenHash });
      if (error || data !== true) {
        notify(error
          ? 'No pudimos completar la aceptación por un problema de conexión. El enlace se conservó para que puedas volver a intentarlo.'
          : 'La invitación no pudo validarse. Comprobá que estés usando la cuenta del correo destinatario y que el enlace siga vigente. Podés volver a intentarlo con el mismo enlace.',
          'error');
        return;
      }
      lastInvitationAttemptUserId = session.user.id;
      pendingFamilyInvitationToken = '';
      try {
        sessionStorage.removeItem('calendia-pending-family-invitation');
      } catch {
        // La aceptación ya quedó confirmada en el servidor.
      }
      const cleanUrl = new URL(window.location.href);
      cleanUrl.searchParams.delete('family_invitation');
      const remainingHash = new URLSearchParams(cleanUrl.hash.replace(/^#/, ''));
      remainingHash.delete('family_invitation');
      cleanUrl.hash = remainingHash.toString();
      window.history.replaceState({}, '', cleanUrl.toString());
      notify('Invitación aceptada. Estamos actualizando los turnos compartidos.', 'success');
      await loadAppointments();
    } catch {
      notify('No pudimos validar la invitación por un problema de conexión. El enlace se conservó para que puedas volver a intentarlo.', 'error');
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

  function appointmentRecipientLabel(item: Appointment) {
    if (!item.family_member_id) return item.owner_user_id === session?.user.id ? 'Para vos' : 'Turno compartido contigo';
    const person = familyMemberName(item.family_member_id) || 'un familiar';
    return item.owner_user_id === session?.user.id ? `Para: ${person}` : `Compartido contigo · Para: ${person}`;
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
      pendingFamilyInvitations = [];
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
    await loadMyPendingFamilyInvitations();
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
      pendingFamilyInvitations = [];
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
    hasExplicitlySelectedDate = true;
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

  async function assignAppointmentManager(item: Appointment, familyMemberId: string) {
    if (!supabase || !session || savingAppointment || item.owner_user_id !== session.user.id) return;
    const ownerId = session.user.id;
    const member = familyMemberId
      ? familyMembers.find((candidate) => candidate.id === familyMemberId && candidate.owner_user_id === ownerId && candidate.is_active)
      : null;
    if (familyMemberId && !member) {
      agendaError = 'No encontramos ese familiar activo. Actualizá la agenda e intentá nuevamente.';
      return;
    }
    if (item.family_member_id === (member?.id ?? null)) return;
    savingAppointment = true;
    agendaError = '';
    try {
      const { data, error } = await supabase.from('appointments')
        .update({ family_member_id: member?.id ?? null })
        .eq('id', item.id).eq('owner_user_id', session.user.id).eq('version', item.version)
        .select('id,owner_user_id,title,category,starts_at,time_zone,location,notes,status,family_member_id,transport_status,rescheduled_at,version,cancelled_at')
        .maybeSingle();
      if (error) throw error;
      if (!data) throw new Error('El turno cambió desde otro dispositivo. Actualizá la agenda e intentá nuevamente.');
      const updated = data as Appointment;
      appointments = appointments.map((appointment) => appointment.id === updated.id ? updated : appointment);
      await withAccountLock(session.user.id, 'storage', async () => {
        if (session?.user.id === updated.owner_user_id) await offlineAppointments.saveAppointment(updated.owner_user_id, updated);
      });
      agendaNotice = member
        ? `Ahora ${member.display_name} puede ver y gestionar este turno según los permisos concedidos.`
        : 'El turno volvió a quedar visible solo para vos.';
    } catch (error) {
      agendaError = error instanceof Error && error.message
        ? error.message
        : 'No pudimos actualizar quién gestiona este turno. Intentá nuevamente.';
    } finally {
      savingAppointment = false;
    }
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

        {#if pendingFamilyInvitations.length > 0}
          <section class="agenda-notice" aria-label="Invitaciones familiares pendientes">
            <strong>Tenés una invitación familiar pendiente.</strong>
            {#each pendingFamilyInvitations as invitation (invitation.invitation_id)}
              <p>Te invitaron a compartir los turnos de {invitation.family_member_name}. Para aceptar el acceso, abrí el enlace que recibiste por correo antes de su vencimiento.</p>
            {/each}
          </section>
        {/if}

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
                  <div class="appointment-details"><h3>{item.title}</h3><p class="appointment-recipient-detail" class:shared-recipient={item.owner_user_id !== session?.user.id}>{appointmentRecipientLabel(item)}</p>{#if item.category}<span class="appointment-category">{item.category}</span>{/if}{#if item.location}<p>{item.location}</p>{/if}{#if item.notes}<p>{item.notes}</p>{/if}</div>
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
          <div class="section-title-row">
            <div><h2>Mi familia</h2><p>Organizá turnos de las personas que acompañás.</p></div>
            <button class="primary-button" type="button" onclick={() => openFamilyPanel('add')}>Agregar familiar</button>
          </div>
          {#if familyMembers.length === 0}
            <p class="empty-agenda">Todavía no agregaste familiares. Usá «Agregar familiar» para crear el primero.</p>
          {:else}
            <div class="family-member-grid">
              {#each familyMembers as member (member.id)}
                <article class="family-member-entry">
                  <div class="family-member-card-wrap">
                    <button type="button" class="family-member-card" class:active={selectedFamilyMemberId === member.id} aria-pressed={selectedFamilyMemberId === member.id} aria-expanded={selectedFamilyMemberId === member.id} onclick={() => { const closing = selectedFamilyMemberId === member.id; selectedFamilyMemberId = closing ? '' : member.id; if (closing) { familyAccessRecords = []; familyPanelMode = ''; } else if (member.owner_user_id === session?.user.id) { selectedInviteFamilyId = member.id; inviteError = ''; void loadFamilyAccess(member.id); } else { familyAccessRecords = []; } }}>
                      <span class="family-member-avatar" aria-hidden="true">{member.display_name.trim().charAt(0).toLocaleUpperCase()}</span>
                      <span class="family-member-card-copy"><strong>{member.display_name}</strong><small>{member.relationship_label || 'Familiar'} · {member.is_active ? 'Activo' : 'Archivado'}{member.owner_user_id !== session?.user.id ? ' · ' + familyPermissionSummary(member) : ''}</small></span>
                      <span class="family-member-chevron" aria-hidden="true">{selectedFamilyMemberId === member.id ? '⌄' : '›'}</span>
                    </button>
                    {#if member.owner_user_id === session?.user.id}
                      <div class="family-member-actions" aria-label={`Acciones para ${member.display_name}`}>
                        <button type="button" class="family-icon-action" aria-label={`Editar ${member.display_name}`} title="Editar familiar" onclick={() => openFamilyPanel('edit', member)}><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 20h9M16.5 3.5a2.12 2.12 0 0 1 3 3L8 18l-4 1 1-4Z"/></svg></button>
                        <button type="button" class="family-icon-action invite" aria-label={`Invitar a ${member.display_name}`} title="Invitar" onclick={() => openFamilyPanel('invite', member)}><svg viewBox="0 0 24 24" aria-hidden="true"><rect x="3" y="5" width="18" height="14" rx="2"/><path d="m3 7 9 6 9-6"/></svg></button>
                        <button type="button" class="family-icon-action danger" aria-label={`Eliminar ${member.display_name}`} title="Eliminar familiar" disabled={familyBusy} onclick={() => removeFamilyMember(member)}><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M3 6h18M8 6V4h8v2m3 0-1 14H6L5 6m4 4v6m6-6v6"/></svg></button>
                      </div>
                    {/if}
                  </div>
                </article>
              {/each}
            </div>
            {#if familyMembers.some((member) => member.id === selectedFamilyMemberId)}
              {@const selectedFamilyMember = familyMembers.find((member) => member.id === selectedFamilyMemberId)!}
              <div class="family-member-detail">
                <div class="family-member-detail-heading"><div><h3>{selectedFamilyMember.display_name}</h3><p>{selectedFamilyMember.relationship_label || 'Familiar'} · {selectedFamilyMember.is_active ? 'Activo' : 'Archivado'}</p></div><span class="family-member-status">{selectedFamilyMember.is_active ? 'Activo' : 'Archivado'}</span></div>
                <p class="family-member-turn-count">{appointments.filter((appointment) => appointment.family_member_id === selectedFamilyMember.id).length} turnos asociados</p>
                {#if selectedFamilyMember.owner_user_id === session?.user.id}
                  <div class="family-access-list">
                    <h3>Permisos y accesos</h3><p class="family-access-hint">La confirmación del correo no activa el acceso por sí sola: la persona debe abrir el enlace de Calendia e iniciar sesión con ese mismo correo para aceptar la invitación.</p>
                    {#if familyAccessRecords.length === 0}
                      <p class="family-detail-empty">Todavía no hay invitaciones ni accesos para este familiar.</p>
                    {:else}
                      {#each familyAccessRecords.filter((record) => !(record.record_kind === 'invitation' && familyAccessRecords.some((grant) => grant.record_kind === 'grant' && grant.member_user_id && grant.member_user_id === record.member_user_id))) as record (record.record_id)}
                        <article class="family-access-item family-access-compact">
                          <div class="family-access-identity"><strong>{record.invited_email ?? 'Cuenta familiar vinculada'}</strong><span class:accepted={record.record_kind === 'grant' || Boolean(record.accepted_at)} class:revoked={Boolean(record.revoked_at)}>{record.revoked_at ? 'Revocado' : record.record_kind === 'grant' || record.accepted_at ? 'Acceso aceptado' : record.expires_at && new Date(record.expires_at).getTime() < Date.now() ? 'Vencida' : 'Pendiente'}</span></div>
                          <div class="family-permission-chips" aria-label="Permisos concedidos">
                            {#if record.can_view}<span>Ver turnos</span>{/if}
                            {#if record.can_create}<span>Crear</span>{/if}
                            {#if record.can_update}<span>Modificar y estados</span>{/if}
                            {#if record.can_cancel}<span>Cancelar</span>{/if}
                            {#if !record.can_view && !record.can_create && !record.can_update && !record.can_cancel}<span>Sin permisos</span>{/if}
                          </div>
                          {#if !record.revoked_at && (record.record_kind === 'grant' || !record.accepted_at)}<button class="text-button" type="button" disabled={inviteBusy} onclick={() => revokeFamilyAccess(record)}>Revocar acceso</button>{/if}
                        </article>
                      {/each}
                    {/if}
                  </div>
                {:else}
                  <p class="family-detail-empty">Esta persona compartió sus turnos con vos. Permisos: {familyPermissionSummary(selectedFamilyMember)}. Los turnos compartidos requieren conexión y no se guardan en este dispositivo.</p>
                {/if}
              </div>
            {/if}
          {/if}
          {#if familyPanelMode === 'add' || familyPanelMode === 'edit'}
            <div class="family-management-panel">
              <h3>{familyPanelMode === 'edit' ? 'Editar familiar' : 'Agregar familiar'}</h3>
              <form onsubmit={saveFamilyMember}>
                <label for="family-profile-name">Nombre del familiar</label>
                <input id="family-profile-name" bind:value={familyFormName} maxlength="100" placeholder="Ej. María" required />
                <label for="family-profile-email">Correo para invitar (opcional)</label>
                <input id="family-profile-email" type="email" bind:value={familyFormEmail} maxlength="320" autocomplete="email" placeholder="persona@correo.com" />
                <p class="family-form-hint">Si completás el correo, enviaremos la invitación al guardar el familiar. La persona deberá tener o crear su propia cuenta de Calendia.</p>
                <fieldset class="family-permissions">
                  <legend>Permisos de acceso</legend>
                  <label><input type="checkbox" bind:checked={familyFormCanView} disabled={familyFormCanCreate || familyFormCanUpdate || familyFormCanCancel} /> Ver turnos e historial</label>
                  <label><input type="checkbox" bind:checked={familyFormCanCreate} onchange={() => { if (familyFormCanCreate) familyFormCanView = true; }} /> Crear turnos</label>
                  <label><input type="checkbox" bind:checked={familyFormCanUpdate} onchange={() => { if (familyFormCanUpdate) familyFormCanView = true; }} /> Modificar, cambiar estados y reprogramar turnos</label>
                  <label><input type="checkbox" bind:checked={familyFormCanCancel} onchange={() => { if (familyFormCanCancel) familyFormCanView = true; }} /> Cancelar turnos</label>
                </fieldset>
                {#if familyError}<p class="modal-error" role="alert">{familyError}</p>{/if}
                <div class="family-form-actions">
                  <button class="primary-button" type="submit" disabled={familyBusy || !familyFormName.trim()}>{familyBusy ? 'Guardando…' : familyPanelMode === 'edit' ? 'Guardar cambios' : 'Crear familiar'}</button>
                  <button class="secondary-button" type="button" onclick={() => { familyPanelMode = ''; familyError = ''; }}>Cerrar</button>
                </div>
              </form>
            </div>
          {:else if familyPanelMode === 'invite'}
            <div class="family-management-panel family-invite-panel">
              <h3>Invitar a {familyMembers.find((member) => member.id === familyPanelMemberId)?.display_name ?? 'un familiar'}</h3>
              <p>La persona necesita su propia cuenta de Calendia. El enlace vence en 24 horas.</p>
              <form onsubmit={sendFamilyInvitation}>
                <label for="family-invite-email">Correo electrónico de la persona invitada</label>
                <input id="family-invite-email" type="email" bind:value={familyFormEmail} maxlength="320" autocomplete="email" placeholder="persona@correo.com" required />
                <fieldset class="family-permissions">
                  <legend>Permisos que vas a conceder</legend>
                  <label><input type="checkbox" bind:checked={familyFormCanView} disabled={familyFormCanCreate || familyFormCanUpdate || familyFormCanCancel} /> Ver turnos e historial</label>
                  <label><input type="checkbox" bind:checked={familyFormCanCreate} onchange={() => { if (familyFormCanCreate) familyFormCanView = true; }} /> Crear turnos</label>
                  <label><input type="checkbox" bind:checked={familyFormCanUpdate} onchange={() => { if (familyFormCanUpdate) familyFormCanView = true; }} /> Modificar y estados turnos</label>
                  <label><input type="checkbox" bind:checked={familyFormCanCancel} onchange={() => { if (familyFormCanCancel) familyFormCanView = true; }} /> Cancelar turnos</label>
                </fieldset>
                {#if inviteError}<p class="modal-error" role="alert">{inviteError}</p>{/if}
                <div class="family-form-actions">
                  <button class="primary-button" type="submit" disabled={inviteBusy || !familyFormEmail.trim()}>{inviteBusy ? 'Enviando…' : 'Enviar invitación'}</button>
                  <button class="secondary-button" type="button" onclick={() => { familyPanelMode = ''; inviteError = ''; }}>Cerrar</button>
                </div>
              </form>
            </div>
          {/if}
          {#if familyError && familyPanelMode === ''}<p class="modal-error" role="alert">{familyError}</p>{/if}
        </section>

        <section class="agenda-summary-card" aria-label="Próximos turnos">
          <div class="summary-icon" aria-hidden="true">✦</div>
          <div><p>Próximos turnos</p><strong>{upcomingAppointments.length}</strong><span>{upcomingAppointments.length === 1 ? 'turno próximo' : 'turnos próximos'}</span></div>
        </section>

        <section class="upcoming-card">
          <div class="section-title-row"><h2>Próximos turnos</h2><span>Fechas siguientes</span></div>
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
              <div class="upcoming-entry" class:expanded={expandedUpcomingAppointmentId === item.id}>
                <button class="upcoming-item" type="button" aria-expanded={expandedUpcomingAppointmentId === item.id} onclick={() => { expandedUpcomingAppointmentId = expandedUpcomingAppointmentId === item.id ? null : item.id; labelMenuAppointmentId = null; labelMenuKind = null; }}>
                  <span class="upcoming-date"><strong>{new Date(item.starts_at).getDate()}</strong><small>{new Intl.DateTimeFormat('es-AR',{month:'short'}).format(new Date(item.starts_at)).replace('.','')}</small></span>
                  <span class="upcoming-info"><strong>{item.title}</strong><small>{formatLongDate(dateKey(item.starts_at))} · {formatAppointmentTime(item.starts_at)}{item.location ? ' · ' + item.location : ''}</small><small class="appointment-recipient" class:shared-recipient={item.owner_user_id !== session?.user.id}>{appointmentRecipientLabel(item)}</small></span>
                  <span class="upcoming-arrow" aria-hidden="true">{expandedUpcomingAppointmentId === item.id ? '⌄' : '›'}</span>
                </button>
                {#if expandedUpcomingAppointmentId === item.id}
                  <article class="appointment-card upcoming-expanded-card" class:cancelled={item.status === 'cancelled'} class:completed={item.status === 'completed'}>
                    <div class="appointment-time"><strong><span class="appointment-time-clock">{appointmentTimeClock(item.starts_at)}</span><small class="appointment-time-period">{appointmentTimePeriod(item.starts_at)}</small></strong><span class="appointment-time-status">{appointmentStateLabel(item)}</span></div>
                    <div class="appointment-details"><h3>{item.title}</h3><p class="appointment-recipient-detail" class:shared-recipient={item.owner_user_id !== session?.user.id}>{appointmentRecipientLabel(item)}</p>{#if item.category}<span class="appointment-category">{item.category}</span>{/if}{#if item.location}<p>{item.location}</p>{/if}{#if item.notes}<p>{item.notes}</p>{/if}</div>
                    <div class="appointment-labels">
                      <div class="appointment-label-control">
                        <button type="button" class="state-label transport-{item.transport_status}" aria-expanded={labelMenuAppointmentId === item.id && labelMenuKind === 'transport'} disabled={!canAppointment(item, 'can_update')} onclick={() => toggleLabelMenu(item.id, 'transport')}>{item.transport_status === 'requested' ? '🚐 Solicitado' : item.transport_status === 'approved' ? '🚐 Aprobado' : '🚫 Sin traslado'}</button>
                        {#if canAppointment(item, 'can_update') && labelMenuAppointmentId === item.id && labelMenuKind === 'transport'}
                          <div class="label-menu" role="group" aria-label="Estado del traslado">
                            <button type="button" onclick={() => updateAppointmentLabels(item, { transport_status: 'none' })}>Sin traslado</button>
                            <button type="button" onclick={() => updateAppointmentLabels(item, { transport_status: 'requested' })}>Traslado solicitado</button>
                            <button type="button" onclick={() => updateAppointmentLabels(item, { transport_status: 'approved' })}>Traslado aprobado</button>
                          </div>
                        {/if}
                      </div>
                      <div class="appointment-label-control">
                        <button type="button" class="state-label appointment-state-{item.status === 'cancelled' ? 'cancelled' : item.status === 'completed' ? 'completed' : item.rescheduled_at ? 'rescheduled' : 'pending'}" disabled={item.status === 'cancelled' || (!canAppointment(item, 'can_update') && !canAppointment(item, 'can_cancel'))} aria-expanded={labelMenuAppointmentId === item.id && labelMenuKind === 'state'} onclick={() => toggleLabelMenu(item.id, 'state')}>{appointmentStateLabel(item)}</button>
                        {#if (canAppointment(item, 'can_update') || canAppointment(item, 'can_cancel')) && labelMenuAppointmentId === item.id && labelMenuKind === 'state'}
                          <div class="label-menu" role="group" aria-label="Estado del turno">
                            {#if item.status === 'scheduled'}
                              {#if canAppointment(item, 'can_update')}<button type="button" onclick={() => chooseAppointmentState(item, 'completed')}>Turno asistido</button><button type="button" onclick={() => chooseAppointmentState(item, 'reschedule')}>Reprogramar</button>{/if}
                              {#if canAppointment(item, 'can_cancel')}<button type="button" class="cancel-action" onclick={() => chooseAppointmentState(item, 'cancel')}>Cancelar turno</button>{/if}
                            {:else if item.status === 'completed' && canAppointment(item, 'can_update')}
                              <button type="button" onclick={() => chooseAppointmentState(item, 'pending')}>Volver a pendiente</button>
                            {/if}
                          </div>
                        {/if}
                      </div>
                    </div>
                    {#if item.owner_user_id === session?.user.id && item.status === 'scheduled' && familyMembers.some((member) => member.owner_user_id === session?.user.id && member.is_active)}
                      <div class="appointment-sharing-control">
                        <label for={`upcoming-share-${item.id}`}>Compartir gestión con</label>
                        <select id={`upcoming-share-${item.id}`} value={item.family_member_id ?? ''} disabled={savingAppointment} onchange={(event) => assignAppointmentManager(item, event.currentTarget.value)}>
                          <option value="">Nadie por ahora</option>
                          {#each familyMembers.filter((member) => member.owner_user_id === session?.user.id && member.is_active) as member (member.id)}<option value={member.id}>{member.display_name}</option>{/each}
                        </select>
                      </div>
                    {/if}
                    {#if item.status === 'scheduled' && (canAppointment(item, 'can_update') || canAppointment(item, 'can_cancel'))}
                      <div class="appointment-actions">{#if canAppointment(item, 'can_update')}<button type="button" onclick={() => openEditAppointment(item)}>Editar</button>{/if}{#if canAppointment(item, 'can_cancel')}<button type="button" class="cancel-action" onclick={() => cancelAppointment(item)}>Cancelar</button>{/if}</div>
                    {/if}
                  </article>
                {/if}
              </div>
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

        {#if hasExplicitlySelectedDate}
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
                    <div class="history-item">
                      <span>{formatLongDate(dateKey(item.starts_at))}</span>
                      <strong>{item.title}</strong>
                      <span class="history-status-badge {item.status === 'cancelled' ? 'cancelled' : item.status === 'completed' ? 'completed' : item.rescheduled_at ? 'rescheduled' : 'pending'}">{item.status === 'cancelled' ? 'Cancelado' : item.status === 'completed' ? 'Asistido' : item.rescheduled_at ? 'Reprogramado' : 'Pendiente'}</span>
                    </div>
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
                <div class="appointment-time-field"><label for="appointment-time">Hora</label><div class="appointment-time-input-row"><input id="appointment-time" type="text" inputmode="numeric" autocomplete="off" placeholder="HH:MM" bind:value={formTime} maxlength="5" pattern="([01][0-9]|2[0-3]):[0-5][0-9]" required /><button type="button" class="time-picker-trigger" aria-label="Abrir selector de hora" aria-expanded={showTimePicker} onclick={() => { showAppointmentDatePicker = false; showTimePicker = !showTimePicker; }}>◷</button></div>{#if showTimePicker}
                    <div class="appointment-time-picker" role="group" aria-label="Seleccionar hora">
                      <div class="time-picker-heading">
                        <div><span>SELECCIONÁ EL HORARIO</span><strong>{formTime || '—:—'}</strong></div>
                        <button type="button" class="time-picker-close" aria-label="Cerrar selector de hora" onclick={() => showTimePicker = false}>×</button>
                      </div>
                      <div class="time-picker-columns">
                        <div class="time-picker-column">
                          <strong>Hora</strong>
                          <div>{#each timePickerHours as hour}<button type="button" class:selected={formTime.split(':')[0] === hour} aria-pressed={formTime.split(':')[0] === hour} onclick={() => setFormTimePart('hour', hour)}>{hour}</button>{/each}</div>
                        </div>
                        <div class="time-picker-column">
                          <strong>Minutos</strong>
                          <div>{#each timePickerMinutes as minute}<button type="button" class:selected={formTime.split(':')[1] === minute} aria-pressed={formTime.split(':')[1] === minute} onclick={() => setFormTimePart('minute', minute)}>{minute}</button>{/each}</div>
                        </div>
                      </div>
                      <p class="time-picker-help">Elegí primero la hora y después los minutos.</p>
                    </div>
                  {/if}</div>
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