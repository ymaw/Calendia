# Calendia

Agenda personal de salud para organizar turnos, consultas, cambios y recordatorios.

## Identidad visual

- Marca: Calendia
- Lema: Tu agenda personal de salud.
- Personalidad: profesional, moderna, cercana y sencilla.
- Paleta: azul confianza + turquesa.
- Temas: claro y oscuro, ambos diseñados como experiencias completas.
- Tipografía: Inter, con fuentes de sistema como alternativa.

## Stack inicial
- Svelte 5
- TypeScript
- Vite 8
- Supabase (integración pendiente de autorización y configuración)
- PWA (implementación pendiente)

## Requisitos
- Node.js 22.12 o superior dentro de la versión 22
- npm

## Desarrollo local

```bash
npm install
npm run dev
```

## Validaciones

```bash
npm run check
npm run build
```

La aplicación se encuentra en la etapa de fundamentos. Todavía no procesa ni almacena datos médicos.

## Temas

La preferencia manual se guarda localmente en el navegador bajo la clave `calendia-theme`. Si no existe una preferencia guardada, se utiliza inicialmente la preferencia de apariencia del dispositivo.
