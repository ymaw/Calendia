# ADR 0005: Consentimiento y preferencias de notificaciones familiares

- Estado: Implementación local en curso; pendiente de CI, validación funcional y autorización para aplicar cambios remotos.
- Fecha: 2026-12-24.
- Alcance: recordatorios push de turnos compartidos mediante acceso familiar delegado.

## Contexto

El titular puede compartir el acceso a los turnos de un perfil familiar con otra cuenta Calendia. La cuenta delegada debe poder decidir por separado si recibe recordatorios de esos turnos. El consentimiento para recibir avisos no debe derivarse de los permisos para consultar o modificar turnos.

La tabla `notification_preferences` existente representa las preferencias del titular y vincula `owner_user_id` con `family_member_id`. No debe reutilizarse para almacenar el consentimiento de la cuenta delegada: hacerlo confundiría quién es titular de la preferencia y quién recibe el aviso.

## Decisión

Crear una tabla independiente `family_notification_preferences`, con una fila por vínculo:

- `owner_user_id`: cuenta titular de los turnos.
- `family_member_id`: perfil familiar compartido.
- `recipient_user_id`: cuenta delegada que recibiría los avisos.
- `push_enabled`: consentimiento explícito, desactivado por defecto.
- `reminder_advance_enabled` y `reminder_advance_days`: configuración anticipada individual.
- `reminder_1_day_enabled`: configuración individual del recordatorio del día anterior.

La clave única será la combinación de titular, perfil familiar y destinatario. Una misma cuenta delegada podrá aceptar notificaciones para un perfil y rechazarlas para otro.

## Autorización y privacidad

- Solo el destinatario autenticado puede consultar y modificar su propio consentimiento.
- La fila solo puede crearse o actualizarse mientras exista un acceso delegado activo con permiso de consulta para ese perfil.
- El titular no puede activar el consentimiento en nombre del familiar.
- Revocar el acceso delegado impide nuevos envíos aunque la preferencia histórica siga habilitada.
- El proceso servidor debe volver a comprobar el consentimiento, el acceso activo y el estado del perfil inmediatamente antes de enviar.
- Los turnos propios del destinatario y los turnos compartidos por el titular se agrupan por separado, aunque correspondan al mismo día.
- El payload push no incluirá especialidad, profesional, ubicación, notas ni otros datos médicos; debe ser genérico y abrir Calendia para consultar los detalles autenticados.

## Reglas de agrupación

La agrupación lógica se hará por destinatario, fecha local de notificación y origen de los turnos:

1. Recordatorios de turnos propios del destinatario.
2. Recordatorios de turnos compartidos por cada titular/perfil familiar autorizado.

Nunca se combinarán turnos propios y compartidos en una misma notificación. Varios turnos de un mismo grupo y fecha podrán formar una única notificación lógica, entregada a los dispositivos registrados de esa cuenta.

## Fuera de alcance de esta decisión

- No habilita todavía el envío push real.
- No registra suscripciones de dispositivos ni claves VAPID.
- No despliega Edge Functions ni programa tareas.
- No aplica migraciones a Supabase remoto.
- No incluye WhatsApp.

## Secuencia de implementación

1. Incorporar la tabla y sus políticas RLS en una migración local, con pruebas de permisos y consentimiento por vínculo.
2. Agregar en Preferencias una sección para que cada cuenta delegada acepte o rechace avisos por cada perfil compartido y configure sus plazos.
3. Implementar la generación idempotente de recordatorios separados por origen.
4. Implementar registro seguro de dispositivos y envío Web Push.
5. Validar revocaciones, cancelaciones, reprogramaciones, duplicados y agrupación antes de habilitar envíos reales.
6. Aplicar cambios remotos y activar el servicio solo con autorización explícita y después de validar la etapa correspondiente.

## Implementación local incorporada en PR #12

- La cuenta titular tiene un control explícito para activar o desactivar sus propios recordatorios (`notification_preferences.push_enabled`).
- La cuenta delegada puede activar o desactivar el consentimiento por cada perfil compartido y configurar sus propios plazos. La interfaz no permite al titular activar ese consentimiento en nombre del delegado.
- La tabla `family_notification_preferences` conserva el consentimiento desactivado por defecto y limita lectura/escritura al destinatario que mantiene acceso delegado de consulta.
- La generación local de la cola es idempotente y separa destinatarios propios y delegados. Cada delegado recibe una fila independiente por turno, aunque existan otros destinatarios para el mismo perfil.
- La cola guarda la fecha local del aviso y permite agrupar por destinatario, fecha y origen. El servicio de envío todavía debe consolidar las filas en una notificación por grupo.
- Cambios de turno, preferencias, consentimiento, concesiones de acceso o estado activo del perfil reconstruyen la cola. Los avisos pendientes/en proceso anteriores se cancelan; los ya enviados no se repiten.
- Al finalizar o eliminar una concesión de acceso, el consentimiento de ese vínculo se desactiva. Si el acceso se concede nuevamente, el familiar debe aceptar otra vez los avisos.
- `scheduled_for` representa el comienzo de la fecha local de notificación, no la hora del turno. Así, turnos con horarios distintos del mismo día quedan disponibles para un único envío agrupado por destinatario, fecha y origen.
- Si un recordatorio se genera después de la medianoche de su fecha local, permanece pendiente para que el sender pueda enviarlo cuanto antes ese mismo día. No se encolan avisos cuya fecha de notificación ya pasó.
- No se fija una hora diaria de envío como preferencia de producto. La condición funcional es avisar en la fecha correspondiente: con el valor predeterminado, cinco días antes y un día antes; cada destinatario puede ajustar o desactivar esos plazos según sus preferencias.
- La migración de consentimiento familiar y la generación de recordatorios permanecen únicamente en el repositorio; no se aplicaron a Supabase remoto.
