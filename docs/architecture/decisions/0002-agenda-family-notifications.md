# ADR 0002: agenda, perfiles familiares y recordatorios

- Estado: diseño aprobado para implementación en la rama `feat/agenda-familiares-notificaciones`.
- Fecha: 2026-12-19.
- Base: autenticación de `feat/calendia-auth-mobile-first`.
- Alcance: modelo de datos, aislamiento, agenda y arquitectura de notificaciones.
- Restricciones: no aplicar migraciones al proyecto Supabase remoto, no desplegar funciones remotas ni modificar configuración de proveedores sin autorización específica.

## Objetivos de producto

Calendia es una agenda personal de salud para usuarios regulares. No incluye cuentas de profesionales, consultorios ni destinatarios profesionales de avisos.

La primera etapa funcional contempla:
- calendario y listado de próximos turnos;
- historial;
- alta, edición y cancelación de turnos;
- perfiles familiares/dependientes administrados desde la cuenta titular;
- recordatorios push para el titular y, cuando exista autorización y un dispositivo habilitado, para el familiar correspondiente.

## Modelo de propiedad y familiares

- Cada cuenta autenticada es propietaria de sus datos mediante `auth.users.id`.
- Un perfil familiar es un dependiente dentro de la cuenta titular, no una cuenta profesional ni una identidad autenticada por defecto.
- Cada turno pertenece a la cuenta titular y puede asociarse opcionalmente a un perfil familiar.
- La cuenta titular puede administrar los perfiles familiares y sus turnos.
- Un familiar no recibe avisos en un dispositivo ajeno por el mero hecho de ser agregado.
- Para que un familiar reciba push en su propio dispositivo se requiere un mecanismo explícito de vinculación/autorización y un endpoint push registrado por una identidad autenticada autorizada. No se compartirán credenciales ni se expondrán endpoints de otros dispositivos.
- Si todavía no existe un mecanismo de vinculación aprobado y un dispositivo registrado, la interfaz debe informar que ese familiar no tiene un dispositivo habilitado. No debe simular una entrega.

## Modelo de datos propuesto

1. `family_members`: `id`, `owner_user_id`, nombre visible, relación opcional, estado activo y timestamps. No guardar información médica en esta tabla.
2. `appointments`: `id`, `owner_user_id`, `family_member_id` nullable, título/categoría, fecha y hora (`timestamptz`), zona horaria IANA, ubicación opcional, notas opcionales, estado y timestamps. Los campos descriptivos y notas se consideran sensibles.
3. `notification_preferences`: preferencias por cuenta/perfil y canal. Push habilitado de forma independiente para titular y cada familiar. Los valores por defecto no autorizan dispositivos familiares automáticamente.
4. `push_subscriptions`: suscripciones Web Push asociadas a una identidad autenticada, con estado, expiración/último uso y claves protegidas. No devolverlas a clientes que no sean su propietario; evitar registrar endpoint o claves en logs.
5. `appointment_reminders`: cola persistente con turno, tipo de aviso, destinatario autorizado, fecha de envío, estado, intentos, último error sanitizado y clave de idempotencia. Restricción única para impedir duplicados por turno/versión/aviso/destinatario.
6. `notification_delivery_attempts` (si la auditoría de intentos lo requiere): historial mínimo de resultado técnico, sin contenido médico ni payloads sensibles.

El esquema final debe validar claves foráneas compuestas para impedir asociar un perfil familiar de otra cuenta y debe indexar columnas de propiedad, fechas y estados usados por RLS/cola.

## Seguridad y RLS

- Habilitar RLS en todas las tablas expuestas.
- Para tablas propiedad del titular, todas las políticas `authenticated` deben comprobar `(select auth.uid()) = owner_user_id`.
- INSERT valida propiedad con `WITH CHECK`; UPDATE exige SELECT y usa `USING` + `WITH CHECK`; DELETE y SELECT se limitan al propietario.
- La relación turno-perfil familiar se valida en la base de datos con una FK compuesta que incluya `owner_user_id`.
- Las suscripciones push solo son visibles y modificables por su identidad propietaria.
- La cola de recordatorios no será accesible desde el cliente. Su procesamiento se realizará en servidor con privilegios mínimos y secretos fuera del bundle. No se creará una función `SECURITY DEFINER` para evitar diseñar políticas.
- No usar `user_metadata` editable para autorización.
- No registrar notas, diagnósticos, motivos de consulta, nombres de pacientes, tokens, claves push ni endpoints completos.
- Probar aislamiento entre dos cuentas y asociaciones cruzadas antes de habilitar el acceso desde la interfaz.

## Reglas de recordatorios

- Dos recordatorios push por turno: 4 días antes y 1 día antes.
- Si el turno se crea cuando el aviso de 4 días ya pasó, se omite ese aviso; se conserva el de 1 día si todavía corresponde.
- Si también pasó el aviso de 1 día, no se programa un aviso vencido.
- Cambiar fecha/hora o cancelar un turno invalida los recordatorios pendientes de la versión anterior y genera los que correspondan. Los avisos ya entregados no se reenvían.
- Idempotencia en base de datos y procesamiento seguro ante reintentos.
- Zona horaria por defecto: `America/Argentina/Buenos_Aires`; guardar instantes como `timestamptz` y conservar la zona IANA para interpretar cambios de horario y mostrar horas locales.
- Ejecutar el procesamiento en servidor, aunque la PWA esté cerrada.
- En la pantalla bloqueada, el texto será genérico (por ejemplo, “Tenés un próximo recordatorio en Calendia”), sin especialidad, motivo, profesional, ubicación ni notas.
- Un fallo de entrega no debe borrar el turno ni bloquear el resto de los destinatarios; mostrar estado de dispositivo y errores técnicos sanitizados.

## Canales y costos

- Prioridad: Web Push estándar, con Service Worker y suscripciones explícitas.
- Mantener el diseño dentro de cuotas gratuitas existentes. No activar servicios pagos, planes, cargos automáticos ni proveedores con facturación por uso. Debe existir degradación controlada ante límites de cuota.
- El envío desde servidor y la planificación deberán implementarse solo después de verificar límites vigentes del plan Free y los mecanismos disponibles en el proyecto.
- WhatsApp queda fuera de la primera implementación. Solo se habilitará si existe una integración oficial, segura, sostenible y realmente gratuita; no usar WhatsApp Web automatizado ni proveedores que puedan generar cargos.
- No enviar datos médicos por WhatsApp.

## Offline-first

- La interfaz podrá conservar borradores y datos mínimos localmente para mejorar la experiencia offline, pero la sincronización no se considerará confirmada hasta recibir respuesta del servidor.
- No persistir tokens de acceso, secretos push ni datos médicos innecesarios en cachés compartidas.
- Resolver conflictos de edición de turnos de forma explícita; nunca sobrescribir silenciosamente cambios del servidor.

## Despliegue y secuencia

1. Implementar y revisar la migración localmente mediante Supabase CLI, con nombre generado por `supabase migration new`.
2. Validar SQL, restricciones, políticas RLS y aislamiento en entorno local; ejecutar advisors.
3. Implementar agenda y perfiles familiares sobre la API protegida.
4. Añadir PWA/Service Worker y registro voluntario de push.
5. Implementar planificador y worker de recordatorios solo tras confirmar cuotas gratuitas y configuración segura.
6. Crear Preview y ejecutar CI. No mergear ni promover a producción sin autorización.
7. Aplicar la migración remota y desplegar funciones únicamente con autorización separada.

## Criterios de aceptación

- Dos cuentas distintas no pueden leer ni modificar datos de la otra.
- No se puede asociar un turno a un perfil familiar de otra cuenta.
- Cambios y cancelaciones invalidan los recordatorios pendientes correctos.
- Los avisos vencidos se omiten y los reintentos no duplican entregas.
- Ningún payload visible en lock screen revela información de salud.
- Un familiar solo recibe push en un dispositivo que haya sido vinculado y autorizado.
- El flujo funciona sin que la PWA permanezca abierta, dentro de las cuotas gratuitas verificadas.
- No hay WhatsApp ni servicios con cargos ocultos en esta etapa.
