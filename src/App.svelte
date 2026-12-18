<script lang="ts">
  import { onMount } from 'svelte';

  type Theme = 'light' | 'dark';

  const currentYear = new Date().getFullYear();
  let theme = $state<Theme>('light');

  function applyTheme(nextTheme: Theme) {
    theme = nextTheme;
    document.documentElement.dataset.theme = nextTheme;
    document.documentElement.style.colorScheme = nextTheme;
    try {
      localStorage.setItem('calendia-theme', nextTheme);
    } catch {
      // La aplicación sigue funcionando si el navegador bloquea el almacenamiento local.
    }
  }

  onMount(() => {
    let savedTheme: string | null = null;
    try {
      savedTheme = localStorage.getItem('calendia-theme');
    } catch {
      // Se utiliza la preferencia del sistema como alternativa.
    }

    const systemPrefersDark = window.matchMedia('(prefers-color-scheme: dark)').matches;
    applyTheme(savedTheme === 'light' || savedTheme === 'dark'
      ? savedTheme
      : systemPrefersDark ? 'dark' : 'light');
  });
</script>

<svelte:head>
  <meta name="theme-color" content={theme === 'dark' ? '#101C2B' : '#F2F6FB'} />
  <meta name="color-scheme" content={theme} />
  <meta name="description" content="Calendia: tu agenda personal de salud. Organizá tus turnos, consultas y recordatorios en un solo lugar." />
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
      <button
        class="theme-toggle"
        type="button"
        aria-label={theme === 'light' ? 'Activar tema oscuro' : 'Activar tema claro'}
        title={theme === 'light' ? 'Activar tema oscuro' : 'Activar tema claro'}
        onclick={() => applyTheme(theme === 'light' ? 'dark' : 'light')}
      >
        {#if theme === 'light'}
          <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M20.2 15.4A8.5 8.5 0 0 1 8.6 3.8 8.6 8.6 0 1 0 20.2 15.4Z" /></svg>
        {:else}
          <svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="4" /><path d="M12 2v2m0 16v2M4.93 4.93l1.42 1.42m11.3 11.3 1.42 1.42M2 12h2m16 0h2M4.93 19.07l1.42-1.42m11.3-11.3 1.42-1.42" /></svg>
        {/if}
      </button>
    </div>
  </header>

  <main class="main-content">
    <section class="welcome" aria-labelledby="welcome-title">
      <p class="eyebrow">TU SALUD, MEJOR ORGANIZADA</p>
      <h1 id="welcome-title">Tus turnos,<br /><span>siempre en orden.</span></h1>
      <p class="intro">
        Un espacio personal para organizar tus consultas, fechas y recordatorios
        de salud, todo en un mismo lugar.
      </p>
    </section>

    <section class="setup-card" aria-labelledby="setup-title">
      <div class="calendar-art" aria-hidden="true">
        <div class="calendar-rings"><span></span><span></span></div>
        <div class="calendar-heading"></div>
        <div class="calendar-grid">
          {#each Array(9) as _, index}
            <span class:highlighted={index === 4}></span>
          {/each}
        </div>
        <span class="calendar-check" aria-hidden="true">✓</span>
      </div>
      <div class="setup-copy">
        <p class="card-kicker">PRÓXIMAMENTE</p>
        <h2 id="setup-title">Tu agenda de salud, en un solo lugar</h2>
        <p>
          Estamos preparando una forma simple y segura de registrar, consultar
          y recordar tus turnos médicos.
        </p>
      </div>
    </section>

    <div class="feature-row" aria-label="Funciones principales">
      <div class="feature"><span class="feature-icon">▦</span><span>Turnos</span></div>
      <div class="feature"><span class="feature-icon">↺</span><span>Historial</span></div>
      <div class="feature"><span class="feature-icon">♧</span><span>Recordatorios</span></div>
    </div>

    <p class="privacy-note">
      <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 3 19 6v5c0 4.7-2.9 8-7 10-4.1-2-7-5.3-7-10V6l7-3Z" /><path d="m9 12 2 2 4-4" /></svg>
      Diseñado con privacidad como prioridad.
    </p>
  </main>

  <footer class="footer">
    <span class="footer-brand">Calendia</span>
    <span>© {currentYear}</span>
  </footer>
</div>
