# ADR 0004: Acceso delegado de familiares

- Estado: Aceptado para diseño; implementación por etapas.
- Fecha: 2026-12-22.
- Alcance: permitir que una persona titular invite a otra persona con cuenta Calendia para gestionar exclusivamente los turnos de un familiar dependiente.

## Contexto

`family_members` representa personas dependientes de la cuenta titular; no representa usuarios autenticados. Compartir credenciales o conceder acceso a toda la agenda no es aceptable. La autorización debe ser granular, revocable y aplicada en PostgreSQL mediante RLS, no solamente ocultando controles en la interfaz.

## Decisión

### Identidad y vínculo

- Cada familiar dependiente conserva su fila en `family_members`.
- El acceso delegado se vincula a un `auth.users.id` propio mediante una concesión independiente.
- Una concesión identifica al titular, al familiar dependiente y a la cuenta invitada.
- Una cuenta invitada nunca se convierte en titular de la agenda original ni obtiene acceso a otros familiares.
- No se usan `user_metadata`, datos enviados por el navegador ni claims editables como fuente de autorización.

### Permisos independientes

Cada concesión contiene cuatro permisos booleanos, administrados por el titular:

- `can_view`: consultar turnos e historial del familiar autorizado.
- `can_create`: crear turnos para ese familiar.
- `can_update`: editar los datos y reprogramar sus turnos.
- `can_cancel`: cancelar turnos, sin conceder por sí solo permiso para editar sus demás campos.

No existe permiso de eliminación de turnos para la cuenta delegada. El permiso de lectura es requisito para habilitar creación, modificación o cancelación: no sería coherente permitir operar sobre datos que la cuenta no puede consultar. El titular conserva el control total y puede revocar la concesión. La persona invitada puede desvincular su propia cuenta.

### Invitación y aceptación

- La invitación se crea en un entorno servidor confiable; el navegador nunca recibe una clave secreta ni escribe directamente una concesión.
- Se genera un token aleatorio de un solo uso. En la base solo se almacena su hash; nunca el token en claro.
- La invitación queda ligada al titular, al familiar, al correo destinatario, a los permisos propuestos y a una expiración corta (24 horas).
- La aceptación requiere sesión autenticada y correo confirmado que coincida con el destinatario. La aceptación consume el token de forma atómica y crea la concesión una sola vez.
- Reenvío, expiración, revocación y aceptación concurrente deben ser idempotentes o fallar de forma cerrada.
- El titular ve el estado de sus invitaciones, pero no puede leer hashes ni tokens.
- La entrega del correo debe ocurrir desde el servidor mediante el mecanismo de invitación autenticada de Supabase o un proveedor configurado como secreto del servidor. Nunca desde el cliente.

### Autorización en PostgreSQL

- Las políticas RLS de turnos, familiares e historial consultan concesiones activas en la base de datos.
- Las comprobaciones se realizan en cada operación, por lo que la revocación tiene efecto inmediato aunque la sesión de la persona invitada siga abierta.
- Las funciones auxiliares, si necesitan leer tablas privadas de concesiones, viven en el esquema no expuesto `private`, usan `SECURITY DEFINER` solo cuando sea imprescindible, fijan `search_path = ''`, califican todos los objetos y revocan ejecución a `PUBLIC`/roles que no correspondan.
- Las operaciones delegadas deben preservar `owner_user_id` y `family_member_id`. La cuenta invitada no puede mover un turno a otra persona, cambiar el titular ni eliminarlo.
- `can_cancel` no debe permitir modificar simultáneamente fecha, notas, profesional u otros campos. Una validación de servidor debe distinguir una cancelación pura de una edición.
- El historial registra el `auth.uid()` real que ejecutó la operación; la cuenta delegada no puede escribir ni alterar eventos de auditoría.
- El titular puede ver y administrar sus concesiones; la persona invitada solo puede ver y revocar su propia vinculación.

### Offline, sincronización y notificaciones

- Primera versión de acceso delegado: operaciones en línea únicamente. No se permite guardar turnos ajenos en la caché offline del usuario invitado hasta separar correctamente el ámbito de cifrado, propietario, cola de sincronización y revocación.
- La revocación invalida el acceso en servidor inmediatamente. Las cachés locales de la cuenta invitada deberán purgarse al detectar la revocación.
- Las notificaciones a familiares no se habilitan automáticamente por aceptar una invitación. Requieren consentimiento y registro explícito del dispositivo destinatario.
- Las cuentas delegadas no reciben acceso a preferencias ni suscripciones push del titular.

## Consecuencias

- Se necesitan tablas privadas de invitaciones y concesiones, políticas RLS específicas, una ruta servidor para emitir/aceptar invitaciones y pruebas negativas entre dos usuarios.
- La entrega de invitaciones debe verificarse sin revelar si un correo ya tiene cuenta.
- El modo delegado no reutiliza sin cambios la sincronización offline actual, que está diseñada para el titular.
- No se aplica ninguna migración ni se modifica el proyecto Supabase remoto como parte de este ADR.

## Criterios de aceptación

1. Usuario A solo ve turnos de la persona dependiente expresamente vinculada; no ve la agenda propia del titular ni otros familiares.
2. Usuario B sin concesión no puede consultar ni modificar esos turnos, aunque conozca sus UUID.
3. Cada permiso se prueba por separado: ver, crear, editar/reprogramar y cancelar.
4. `can_cancel` no permite editar campos ajenos a la cancelación.
5. El titular puede revocar y la persona invitada pierde acceso en la siguiente solicitud, sin cerrar sesión manualmente.
6. La persona invitada puede desvincularse sin afectar los turnos ni el historial del titular.
7. La aceptación requiere correo confirmado coincidente, token válido, no expirado, no revocado y de un solo uso.
8. El historial atribuye el cambio a la cuenta que realmente lo realizó.
9. No hay datos delegados en la caché offline ni notificaciones sin consentimiento.
10. Las pruebas incluyen intentos de IDOR, escalada de permisos, reuso de invitación, expiración, revocación y carreras de aceptación.
