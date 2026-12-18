<script lang="ts">
  const currentYear = new Date().getFullYear();
</script>

<svelte:head>
  <meta name="color-scheme" content="light dark" />
</svelte:head>

<div class="app-shell">
  <header class="topbar">
    <a class="brand" href="/" aria-label="CitaMed, inicio">
      <span class="brand-mark" aria-hidden="true">
        <span></span>
        <span></span>
        <span></span>
        <span></span>
      </span>
      <span class="brand-name">CitaMed</span>
    </a>
    <span class="private-label">
      <span class="status-dot"></span>
      Espacio privado
    </span>
  </header>

  <main class="main-content">
    <section class="welcome" aria-labelledby="welcome-title">
      <p class="eyebrow">TU SALUD, MEJOR ORGANIZADA</p>
      <h1 id="welcome-title">Tus turnos,<br /><span>siempre bajo control.</span></h1>
      <p class="intro">
        Un espacio personal para organizar tus consultas, fechas y recordatorios
        en un solo lugar.
      </p>
    </section>

    <section class="setup-card" aria-labelledby="setup-title">
      <div class="calendar-art" aria-hidden="true">
        <div class="calendar-top"></div>
        <div class="calendar-grid">
          {#each Array(9) as _, index}
            <span class:highlighted={index === 4}></span>
          {/each}
        </div>
        <span class="calendar-check">✓</span>
      </div>
      <div class="setup-copy">
        <p class="card-kicker">PRÓXIMAMENTE</p>
        <h2 id="setup-title">Tu agenda médica empieza acá</h2>
        <p>
          Estamos preparando una forma simple y segura de registrar y consultar
          tus turnos médicos.
        </p>
      </div>
    </section>

    <p class="privacy-note">
      <span aria-hidden="true">✦</span>
      Diseñado con privacidad como prioridad.
    </p>
  </main>

  <footer class="footer">
    <span>CitaMed</span>
    <span>© {currentYear}</span>
  </footer>
</div>
