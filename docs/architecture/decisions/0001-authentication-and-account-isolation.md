# ADR 0001: autenticación y aislamiento de cuentas

- Estado: propuesta técnica para revisión; no implementada.
- Fecha: 2026-12-18.
- Alcance: autenticación, sesiones y límites de acceso de Calendia.
- Restricción: esta decisión no autoriza cambios en el proyecto Supabase.

## Contexto

Calendia debe mantener los turnos privados por usuario. La aplicación está iniciada con Svelte 5 + TypeScript + Vite como SPA. El proyecto Supabase conectado todavía no tiene tablas propias de la aplicación ni migraciones.

La autenticación no debe confundirse con autorización: iniciar sesión no habilita por sí solo el acceso a todos los registros. Cada operación sobre datos deberá quedar limitada al propietario en PostgreSQL mediante Row Level Security (RLS).

## Propuesta

1. Usar Supabase Auth como proveedor de identidad.
2. Preferir identificación por correo electrónico y contraseña, con confirmación de correo habilitada. La recuperación de contraseña debe responder de forma genérica para no revelar si una cuenta existe.
3. Configurar explícitamente el flujo PKCE para el cliente JavaScript y validar los redirects permitidos. No aceptar destinos de redirección arbitrarios.
4. Mantener el cliente público de Supabase únicamente en el navegador. Solo se podrá usar la publishable key (o la clave anon heredada si el proyecto todavía la requiere); nunca incluir service_role, secret keys ni credenciales administrativas en el bundle, repositorio o variables públicas.
5. No activar acceso a turnos hasta que las tablas tengan RLS y políticas de propiedad verificadas.
6. No usar user_metadata editable por el usuario para decisiones de autorización.
7. No registrar correos, contraseñas, tokens, contenido de turnos ni datos médicos en logs, telemetría o analítica.
8. No agregar trackers ni SDKs de terceros.

## Consideración de sesiones: SPA frente a cookies HttpOnly

La arquitectura actual es una SPA Vite. Con @supabase/supabase-js en navegador, la persistencia habitual usa almacenamiento accesible a JavaScript (por defecto, localStorage). PKCE protege el intercambio del código de autenticación, pero no convierte ese almacenamiento en una cookie HttpOnly ni protege los tokens frente a un XSS exitoso.

Mitigaciones necesarias antes de producción:
- política CSP restrictiva y sin scripts de terceros;
- dependencias fijadas y lockfile revisado;
- evitar HTML no confiable y cualquier ejecución dinámica;
- actualizar dependencias con control y ejecutar auditorías;
- limitar la duración de los access tokens según el riesgo y mantener la rotación/uso único de refresh tokens que ofrece Auth.

Si se decide que las sesiones deban residir exclusivamente en cookies HttpOnly, la arquitectura deberá incorporar un servidor/BFF o migrar a SvelteKit con el paquete SSR de Supabase. Eso cambia el stack aprobado y requiere una decisión explícita; no se hará como parte de esta etapa.

## Reglas RLS obligatorias antes de guardar turnos

Cada tabla que contenga información de usuario deberá tener una columna de propietario (por ejemplo, user_id) vinculada a auth.users.id, NOT NULL, con RLS habilitada.

Las políticas deberán:
- limitar SELECT y DELETE al propietario autenticado;
- limitar INSERT para que el propietario de la fila sea auth.uid();
- limitar UPDATE tanto en USING como en WITH CHECK para impedir transferir registros a otra cuenta;
- aplicar el mismo criterio a tablas auxiliares, archivos y relaciones;
- evitar vistas que eludan RLS; en PostgreSQL 15+, las vistas expuestas deberán usar security_invoker = true, o permanecer en esquemas no expuestos/restringidos;
- probar expresamente que dos usuarios distintos no pueden leer, modificar ni eliminar los datos del otro.

No se considerará suficiente una política que solo exija el rol authenticated: debe comprobar también la propiedad de cada fila.

## Flujos de cuenta a implementar

- Crear cuenta: correo + contraseña, validación y confirmación por correo.
- Iniciar sesión: correo + contraseña.
- Cerrar sesión: invalidar la sesión local y finalizar la sesión en Auth.
- Recuperar contraseña: mensaje neutral y enlace de recuperación con redirect allowlisted.
- Cambiar contraseña: solo con sesión válida y flujo de recuperación confirmado.
- Sesión vencida o revocada: bloquear el área privada y pedir autenticación nuevamente.
- Estado de red: mostrar claramente cuándo una acción no puede completarse; nunca aparentar que se guardó.

## Decisiones pendientes del producto

Antes de habilitar altas reales hay que definir:
1. Si el registro será abierto (cualquier persona puede crear una cuenta) o por invitación/alta controlada.
2. Qué proveedor SMTP/correo se utilizará en producción. Los correos de confirmación y recuperación salen del servicio de Auth y, por tanto, el correo del usuario se transmite al proveedor configurado.
3. Si se mantiene la SPA con las mitigaciones anteriores o se aprueba una capa servidor para cookies HttpOnly.

Hasta resolver esos puntos, no se habilitarán registros reales ni se conectará la interfaz a Auth.

## Criterios de aceptación

- No hay secretos administrativos en el cliente.
- Confirmación de correo y recuperación funcionan solo con redirects permitidos.
- No hay datos personales ni tokens en logs.
- Todas las tablas con datos privados tienen RLS y políticas de propiedad.
- Las pruebas con dos cuentas confirman aislamiento total.
- CI ejecuta comprobación de tipos, build y pruebas de seguridad/RLS cuando se incorporen.
- La interfaz nunca presenta un estado de sesión o guardado ficticio.

## Referencias oficiales consultadas

- Supabase Password-based Auth: https://supabase.com/docs/guides/auth/passwords
- Supabase PKCE flow: https://supabase.com/docs/guides/auth/sessions/pkce-flow
- Supabase JavaScript Auth reference: https://supabase.com/docs/reference/javascript/auth
- Supabase Server-side Auth: https://supabase.com/docs/guides/auth/server-side
- Supabase security guidance: https://supabase.com/docs/guides/security
