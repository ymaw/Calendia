# Invitaciones familiares: configuración del servidor

El envío de invitaciones familiares se ejecuta en la función privada de Vercel `/api/family-invitations`. El navegador solo envía el token de sesión del usuario autenticado y los datos de la invitación. Nunca recibe la clave de administración de Supabase ni la API key de Brevo.

## Variables de entorno

Configurar en Vercel, en **Settings → Environment Variables**:

| Variable | Entorno | Uso |
|---|---|---|
| `SUPABASE_URL` | Server | URL del proyecto Supabase. |
| `SUPABASE_PUBLISHABLE_KEY` | Server | Clave pública para validar el access token con Auth. |
| `BREVO_API_KEY` | Server only | Enviar el correo transaccional por la API de Brevo. |
| `BREVO_SENDER_EMAIL` | Server | Remitente verificado en Brevo. |
| `BREVO_SENDER_NAME` | Server | Nombre visible, por ejemplo Calendia. |
| `APP_BASE_URL` | Server, opcional | URL pública estable. Si se omite, se utiliza el host de la implementación de Vercel. |

La función utiliza `SUPABASE_PUBLISHABLE_KEY` junto con el access token del titular para ejecutar el RPC bajo su identidad y respetar la validación `auth.uid()`. No necesita una clave `service_role`. La clave de Supabase utilizada por el navegador sigue siendo `VITE_SUPABASE_PUBLISHABLE_KEY`.

## Configuración de Brevo

1. Crear una API key desde la sección SMTP & API de Brevo.
2. Guardarla como `BREVO_API_KEY` en Vercel, sin compartirla ni incorporarla al repositorio.
3. Confirmar que `BREVO_SENDER_EMAIL` sea un remitente verificado.
4. Aplicar las variables al entorno Preview para probar esta rama y al entorno Production solo cuando la funcionalidad esté aprobada para producción.

El correo familiar se envía mediante la API transaccional de Brevo con HTML en español y un enlace de un solo uso. El correo de confirmación de alta continúa utilizando la plantilla de Supabase Auth `supabase/templates/confirmation.html`. La plantilla `invite.html` de Supabase Auth es independiente del flujo de invitación a un familiar de Calendia.

## Seguridad y operación

- La función valida la sesión contra Supabase Auth y deriva el titular del usuario autenticado; no confía en un `owner_user_id` enviado por el navegador.
- El token se genera con 256 bits aleatorios. Solo se almacena su hash SHA-256.
- La invitación vence a las 24 horas y queda vinculada al correo destinatario.
- La aceptación exige una sesión autenticada con correo confirmado coincidente.
- Reenviar reemplaza la invitación pendiente anterior para ese titular, familiar y correo.
- `BREVO_API_KEY` se mantiene exclusivamente en variables de entorno de servidor; la clave publishable no es secreta y nunca sustituye al token de sesión.
- El RPC de emisión se invoca con el JWT del titular, no con una clave privilegiada, y verifica que `auth.uid()` coincida con el titular del familiar.
- La migración de acceso delegado debe estar aplicada en el proyecto antes de que el endpoint pueda emitir invitaciones. Esta rama no la aplica automáticamente.

## Pruebas pendientes antes de habilitar producción

- Configurar variables solo en Preview y comprobar el envío a un correo de prueba controlado.
- Confirmar que el enlace no funciona con otra cuenta ni después de expirar o revocarse.
- Confirmar que una invitación aceptada crea únicamente los permisos seleccionados.
- Probar la revocación y comprobar que la siguiente consulta ya no devuelve turnos compartidos.
