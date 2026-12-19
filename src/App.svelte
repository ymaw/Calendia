<script lang="ts">
  import { onMount } from 'svelte';
  import { supabase, isSupabaseConfigured } from './lib/supabase';
  import type { Session } from '@supabase/supabase-js';

  type Theme = 'light' | 'dark';
  type AuthMode = 'login' | 'signup' | 'forgot' | 'update-password';

  let theme = $state<Theme>('light');
  let mode = $state<AuthMode>('login');
  let email = $state('');
  let password = $state('');
  let confirmPassword = $state('');
  let showPassword = $state(false);
  let busy = $state(false);
  let session = $state<Session | null>(null);
  let message = $state('');
  let messageType = $state<'success' | 'error' | 'info'>('info');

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

  onMount(() => {
    let savedTheme: string | null = null;
    try {
      savedTheme = localStorage.getItem('calendia-theme');
    } catch {
      // Se utiliza la preferencia del sistema.
    }
    const prefersDark = window.matchMedia('(prefers-color-scheme: dark)').matches;
    applyTheme(savedTheme === 'light' || savedTheme === 'dark' ? savedTheme : prefersDark ? 'dark' : 'light');

    if (!supabase) return;

    void supabase.auth.getSession().then(({ data, error }) => {
      if (!error) session = data.session;
    });

    const { data: authListener } = supabase.auth.onAuthStateChange((event, nextSession) => {
      session = nextSession;
      if (event === 'PASSWORD_RECOVERY') {
        email = nextSession?.user.email ?? email;
        changeMode('update-password');
        notify('Elegí una contraseña nueva para tu cuenta.', 'info');
      }
    });

    return () => authListener.subscription.unsubscribe();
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
          options: { emailRedirectTo: window.location.origin },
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
    if (!supabase || busy) return;
    busy = true;
    try {
      const { error } = await supabase.auth.signOut();
      if (error) {
        notify('No pudimos cerrar la sesión. Intentá nuevamente.', 'error');
      } else {
        session = null;
        email = '';
        password = '';
        notify('Cerraste tu sesión correctamente.', 'success');
      }
    } catch {
      notify('No pudimos conectar con el servicio. Revisá tu conexión e intentá nuevamente.', 'error');
    } finally {
      busy = false;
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
      <section class="auth-card signed-in-card">
        <div class="welcome-icon" aria-hidden="true">✓</div>
        <p class="eyebrow">SESIÓN INICIADA</p>
        <h1>Hola, qué bueno verte.</h1>
        <p class="auth-description">Tu cuenta de Calendia está conectada.</p>
        <p class="account-email">{session.user.email}</p>
        <button class="primary-button" type="button" onclick={signOut} disabled={busy}>{busy ? 'Cerrando sesión…' : 'Cerrar sesión'}</button>
        <p class="coming-soon">La agenda de turnos estará disponible en la próxima etapa.</p>
      </section>
    {:else}
      <section class="auth-intro">
        <div class="welcome-icon" aria-hidden="true">
          <svg viewBox="0 0 28 28"><path d="M14 3v22M3 14h22" /><path d="M7.5 7.5 20.5 20.5M20.5 7.5 7.5 20.5" /></svg>
        </div>
        <p class="eyebrow">TU SALUD, MEJOR ORGANIZADA</p>
        <h1 class="auth-title">{#if mode === 'login'}<span>Tus turnos, siempre</span><span>en orden.</span>{:else if mode === 'signup'}Creá tu espacio.{:else if mode === 'forgot'}Recuperá el acceso.{:else}Una nueva contraseña.{/if}</h1>
        <p class="intro">{mode === 'signup' ? 'Un lugar privado para organizar tus consultas y cuidar tu salud.' : mode === 'forgot' ? 'Te vamos a enviar un enlace seguro para recuperar tu cuenta.' : mode === 'update-password' ? 'Elegí una contraseña nueva para seguir usando Calendia.' : 'Tu agenda personal de salud, simple y segura.'}</p>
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
              <input id="password" type={showPassword ? 'text' : 'password'} bind:value={password} autocomplete={mode === 'signup' ? 'new-password' : mode === 'update-password' ? 'new-password' : 'current-password'} placeholder="Mínimo 8 caracteres" minlength="8" required />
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