# Notificaciones push de Calendia

## Estado

El registro del dispositivo, el Service Worker, el endpoint de configuración pública y el procesador de recordatorios están implementados en el PR #12. El procesador permanece inactivo hasta que estén aplicadas las migraciones correspondientes y configuradas las variables privadas. No aplicar migraciones remotas ni activar el servicio sin autorización explícita.

## Variables de servidor

Configurar en Vercel, únicamente como variables de servidor:

- `SUPABASE_URL`
- `SUPABASE_SERVICE_ROLE_KEY` (secreto existente; nunca exponerlo al navegador)
- `VAPID_PUBLIC_KEY` (clave pública; el endpoint la entrega al cliente)
- `VAPID_PRIVATE_KEY` (secreto)
- `VAPID_SUBJECT` (por ejemplo, `mailto:calendia2026@gmail.com`)
- `CRON_SECRET` (secreto aleatorio de al menos 32 bytes)

No usar el prefijo `VITE_` en ninguna clave privada. La clave pública tampoco se incorpora al bundle: se obtiene desde `/api/push-config`.

Generar un único par VAPID y conservarlo para futuras renovaciones. No generar claves nuevas en cada despliegue; cambiar el par invalida las suscripciones creadas con la clave anterior. Guardar la clave privada y el secreto del programador en el almacén de secretos de Vercel. Nunca incluirlos en Git, logs o respuestas HTTP.

## Programación

`vercel.json` define un Vercel Schedule cada 15 minutos que invoca `GET /api/process-reminders`. En Hobby la ventana de variación es de hasta 15 minutos y el límite es de 5.000 ejecuciones mensuales; una ejecución cada 15 minutos representa aproximadamente 2.880 al mes. Los envíos se basan en la fecha local calculada para cada turno, no en la hora del turno.

El endpoint exige `Authorization: Bearer CRON_SECRET`. Sin esa variable no procesa recordatorios. Las ejecuciones programadas pueden demorarse, duplicarse o perderse; el proceso es idempotente a nivel de cola y recupera filas que quedaron en estado `processing` por más de diez minutos.

## Privacidad y autorización

- Cada suscripción pertenece a una sola cuenta autenticada y se gestiona bajo RLS.
- Al cerrar sesión se intenta eliminar la suscripción de este navegador y se la desuscribe localmente.
- El servidor vuelve a comprobar turno activo, consentimiento de notificaciones, perfil familiar activo y permiso de lectura delegado antes de enviar.
- Los grupos se separan por destinatario, fecha local, origen, titular y perfil familiar.
- Un mensaje push solo muestra «Tenés un recordatorio. Abrí Calendia para consultar tu agenda». No contiene especialidad, profesional, ubicación, notas ni datos del turno.
- Las respuestas y logs del worker no incluyen correos, identificadores de usuario, endpoints de push, claves ni contenido de agenda.

## Limitación de entrega

Web Push ofrece entrega de mejor esfuerzo, no una garantía de lectura ni una transacción exactamente-una-vez con el servicio push del navegador. El worker bloquea ejecuciones concurrentes y usa recuperación de bloqueos, pero una interrupción después de que el proveedor acepte un mensaje y antes de confirmar la fila podría producir una repetición posterior. Los errores temporales se reintentan hasta cinco intentos; endpoints vencidos se eliminan.

## Activación

Antes de activar envíos reales:

1. Revisar y autorizar por separado la aplicación remota de las migraciones familiares y de generación de recordatorios pendientes, más la migración de reclamación.
2. Configurar las variables VAPID y `CRON_SECRET` en el entorno autorizado.
3. Validar primero el registro y la revocación de un dispositivo en Preview.
4. Probar con cuentas de prueba los grupos propios y delegados, la revocación de consentimiento y el acceso.
5. Activar el Schedule en el entorno acordado. No mergear ni promover a producción sin autorización explícita.
