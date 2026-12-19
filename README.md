# Calendia

Agenda personal de salud para organizar turnos, consultas, cambios y recordatorios.

## Identidad visual

- Marca: Calendia
- Lema: Tu agenda personal de salud.
- Personalidad: profesional, moderna, cercana y sencilla.
- Paleta: azul confianza + turquesa.
- Temas: claro y oscuro, ambos diseñados como experiencias completas.
- Diseño: mobile-first, con controles táctiles cómodos y adaptación progresiva a escritorio.
- Tipografía: Inter, con fuentes de sistema como alternativa.

## Stack

- Svelte 5 + TypeScript
- Vite 8
- Supabase Auth + PostgreSQL (los datos de turnos se incorporarán después de definir y verificar RLS)
- PWA (etapa posterior)

## Configuración local

Requiere Node.js 22.12 o superior dentro de la versión 22.

```bash
npm install
cp .env.example .env.local
npm run dev
```

Completar `.env.local` con la URL y la clave pública (publishable o anon) del proyecto Calendia en Supabase. Nunca usar una service_role key ni una secret key en el navegador.

## Variables de entorno

- `VITE_SUPABASE_URL`
- `VITE_SUPABASE_PUBLISHABLE_KEY` (preferida) o `VITE_SUPABASE_ANON_KEY` (compatibilidad)

En Vercel deben configurarse para Preview y Production. Los valores con prefijo `VITE_` se incluyen en el bundle del navegador y solo deben contener datos públicos.

## Autenticación

- Registro con correo y contraseña.
- Confirmación de correo obligatoria.
- Inicio y cierre de sesión.
- Recuperación y cambio de contraseña.
- Flujo PKCE.
- Los errores de autenticación no revelan si una dirección está registrada.
- El contenido de turnos no se habilita hasta implementar y verificar RLS.

Los redirects deben permitirse en Supabase Auth > URL Configuration para localhost, el dominio de producción y los previews de Vercel que se quieran probar.

## Validaciones

```bash
npm run check
npm run build
```
