# ADR 0003: persistencia local y sincronización offline-first

- Estado: propuesta técnica para implementación.
- Fecha: 2026-12-19.
- Base de implementación: `feat/calendia-agenda-ui`.
- Alcance: turnos de la cuenta titular y su futura asociación a perfiles familiares.
- Restricciones: sin dependencias nuevas, sin servicios pagos, sin cambios en Supabase remoto y sin despliegue a producción.

## Contexto

La primera interfaz de agenda consulta y modifica `appointments` directamente en Supabase. Por lo tanto, hoy requiere conexión para cargar y guardar turnos y no cumple todavía el objetivo offline-first de Calendia.

La base ya incluye `version` y un trigger que incrementa esa versión en cada modificación. Ese mecanismo permite detectar ediciones concurrentes sin sobrescribir cambios silenciosamente.

Los títulos, categorías, lugares y notas de los turnos pueden revelar información de salud. La persistencia local debe minimizar datos, aislar cuentas y explicar sus límites de seguridad.

## Decisiones

### 1. IndexedDB como almacenamiento local

- Usar IndexedDB nativo del navegador, sin incorporar una biblioteca.
- Crear un almacén versionado para turnos, una cola de operaciones pendientes y metadatos de sincronización.
- Particionar cada registro por `owner_user_id`; nunca mezclar datos de dos cuentas.
- La interfaz lee primero el estado local y puede mostrarlo sin conexión.
- Una operación offline se guarda localmente como pendiente; no se comunica como sincronizada hasta confirmación del servidor.
- No guardar tokens de sesión, claves push, endpoints push ni secretos en la base local.
- No utilizar Cache Storage ni el Service Worker para almacenar respuestas autenticadas o contenido de turnos.

### 2. Protección de datos locales

- Cifrar los registros de turnos en IndexedDB mediante Web Crypto AES-GCM y una clave no exportable generada por cuenta/dispositivo.
- Guardar la clave CryptoKey en IndexedDB, separada de los registros cifrados, y usar IV aleatorio por escritura.
- No registrar contenido, notas, identificadores de pacientes, claves ni errores con datos sensibles.
- Al cerrar sesión explícitamente, eliminar la clave y los datos locales de esa cuenta, incluida la cola pendiente; advertir antes si existen operaciones todavía no sincronizadas y permitir cancelar el cierre.
- Al detectar una cuenta distinta, no mostrar datos de la cuenta anterior y limpiar su espacio local según la política de cierre de sesión.
- La cifrado local reduce exposición de datos en reposo, pero no protege frente a XSS, código malicioso ejecutado en el mismo origen, malware o acceso a una sesión desbloqueada. No prometer protección absoluta.

### 3. Cola de sincronización

- Cada operación pendiente tiene UUID propio, cuenta propietaria, tipo (`create`, `update`, `cancel`), fecha local de creación y estado.
- Crear IDs UUID en el cliente y enviarlos como ID del turno. Si se pierde la respuesta de red, reintentar con el mismo ID para evitar duplicar turnos.
- Sincronizar al iniciar la app, al recuperar conexión, al volver a primer plano y mediante una acción manual.
- La sincronización debe ser serial por cuenta y preservar el orden de operaciones de un mismo turno.
- No depender de Background Sync ni de que la PWA permanezca abierta.
- Si el servidor rechaza una operación, conservar el borrador local y mostrar un estado entendible; nunca descartarlo silenciosamente.
- No incluir datos médicos en mensajes de error, telemetría o logs.

### 4. Conflictos y control de versiones

- Toda edición/cancelación parte de la versión remota conocida.
- Enviar actualizaciones condicionadas por `id`, `owner_user_id` y `version`; solicitar la fila actualizada y su nueva versión.
- Si la versión ya cambió, no aplicar sobrescritura automática. Marcar conflicto y conservar tanto el borrador local como la versión remota.
- La interfaz ofrece revisar ambos cambios y decidir qué conservar. Nunca usar last-write-wins para notas o datos de salud.
- Si el turno fue eliminado o la cuenta perdió acceso, marcar la operación como no aplicable y no reintentar indefinidamente.
- La cancelación se sincroniza como cambio de estado, respetando la versión; no borrar físicamente el turno.

### 5. Estados visibles

La interfaz distingue claramente:
- Guardado en este dispositivo.
- Pendiente de sincronización.
- Sincronizado.
- Requiere conexión.
- Conflicto para revisar.
- No se pudo sincronizar.

Un indicador de conexión no debe confundirse con confirmación de guardado remoto.

## Límites y comportamiento esperado

- IndexedDB puede ser borrado por el usuario, el navegador o políticas de almacenamiento; no es un respaldo.
- La cuota disponible depende del navegador/dispositivo. Ante cuota insuficiente, informar y no afirmar que el turno quedó guardado.
- El usuario debe mantener una sesión válida para sincronizar con Supabase. Offline no permite recuperar una sesión vencida ni eludir Auth/RLS.
- Al cerrar sesión explícitamente, se purgan los datos locales por privacidad; no se promete acceso offline después de cerrar sesión.
- En un dispositivo compartido, la app debe explicar que los datos locales están vinculados a la sesión del dispositivo.
- Los datos del titular y los turnos asociados a familiares comparten el mismo espacio cifrado de la cuenta titular, con autorización basada en RLS y FK de la base.

## Pruebas de aceptación

1. Abrir agenda online y verificar que la primera carga se persiste localmente.
2. Desconectar la red y comprobar que los turnos ya cargados siguen visibles.
3. Crear, editar y cancelar offline; confirmar estado pendiente y ausencia de mensajes falsos de sincronización.
4. Recuperar conexión y comprobar que cada operación se aplica una sola vez.
5. Simular una edición remota concurrente y comprobar que aparece conflicto sin sobrescritura.
6. Simular pérdida de respuesta después de un alta y verificar que el reintento no duplica el turno.
7. Cambiar de cuenta y verificar aislamiento completo.
8. Cerrar sesión con operaciones pendientes y comprobar que se solicita confirmación antes de purgar datos.
9. Verificar que los datos almacenados en IndexedDB están cifrados y que no hay contenido sensible en logs.
10. Probar cuota/almacenamiento no disponible y que la app no confirme falsamente el guardado.

## Secuencia

1. Implementar el módulo IndexedDB/Web Crypto y pruebas unitarias del repositorio/sincronizador.
2. Integrarlo con agenda sin alterar Auth ni el esquema remoto.
3. Añadir interfaz de estados y resolución de conflictos.
4. Validar escenarios online/offline y aislamiento por cuenta.
5. Después completar la gestión de familiares y preferencias de avisos sobre la misma capa local.
6. No aplicar cambios en Supabase remoto ni activar servicios externos como parte de esta etapa.
