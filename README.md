[English](README-en.md) · [Español](README.md)

# Tech Job Scout

## 1. Descripción general del proyecto

Tech Job Scout es un sistema automatizado para buscar vacantes tecnológicas remotas y consultarlas desde Telegram. El proyecto recoge ofertas de Remotive y Remote OK, las valida y usa un modelo de lenguaje para extraer datos como el rango salarial, el nivel de experiencia, las tecnologías y las habilidades requeridas.

El sistema guarda las vacantes y las preferencias de los usuarios en Supabase. Desde un chat privado con el bot, el usuario puede buscar ofertas con sus propias palabras, consultar sus preferencias y recibir alertas automáticas cuando haya vacantes pendientes que coincidan con ellas.

## 2. Tecnologías y herramientas utilizadas

* **n8n** orquesta la ingesta, el procesamiento de mensajes y el envío de alertas. Los workflows se exportan en formato JSON.
* **Supabase y PostgreSQL** proporcionan la base de datos relacional. n8n llama a funciones de PostgreSQL mediante la API REST de Supabase.
* **Claude Haiku 5.5, de Anthropic**, extrae información estructurada de las ofertas e interpreta las solicitudes que el usuario escribe en Telegram.
* **Telegram Bot API** recibe mensajes del bot, envía respuestas y alertas, y permite añadir botones con enlaces a las ofertas.
* **JavaScript** implementa validaciones, transformaciones y formatos de mensajes en los nodos Code de n8n.
* **SQL** define la estructura de la base de datos y las funciones que usa el proyecto.

## 3. Fuentes de vacantes y APIs

* **Remotive** aporta ofertas a través de https://remotive.com/api/remote-jobs. El workflow obtiene las vacantes del arreglo jobs.
* **Remote OK** aporta ofertas a través de https://remoteok.com/api. El workflow separa los metadatos del feed de los registros de vacantes.

La ingesta consulta ambas APIs mediante GET. El bot busca en las vacantes guardadas en Supabase. El enlace de cada resultado permite abrir la publicación o la página de postulación.

## 4. Arquitectura del proyecto

**Ingesta de vacantes** alimenta el catálogo en Supabase. **Bot Telegram** consulta ese catálogo para responder al usuario y guarda las preferencias de cada chat. **Alertas** usa esas preferencias para consultar los envíos pendientes y notificar al usuario. Ingesta invoca Alertas después de la etapa de guardado.

### 4.1 Información acerca de la base de datos

#### Motor y modelo de acceso

La capa de persistencia se implementa sobre PostgreSQL gestionado por Supabase, en el esquema `public`. Constituye la única fuente de verdad compartida por los tres workflows. n8n accede a través de la API REST de Supabase (PostgREST) autenticándose con la clave `service_role`, e invoca la lógica de escritura y de selección como funciones RPC. De este modo, las reglas de integridad residen en la base de datos y no en los flujos.

#### Modelo relacional

El esquema se compone de seis tablas.

| Tabla | Clave primaria | Descripción |
|-------|----------------|-------------|
| `jobs` | `id` (uuid, generado con `gen_random_uuid()`) | Catálogo de vacantes, con los datos originales de la oferta y los campos estructurados por el modelo de lenguaje. |
| `telegram_users` | `chat_id` (bigint) | Usuarios registrados del bot. |
| `user_preferences` | `chat_id` (bigint) | Preferencias de búsqueda y estado de las alertas por chat. |
| `notifications_sent` | (`chat_id`, `job_id`) | Registro de vacantes notificadas a cada chat. |
| `bot_state` | `id` (smallint) | Tabla de una sola fila, forzada con `CHECK (id = 1)`, que almacena `telegram_offset` para el sondeo con `getUpdates`. |
| `ingestion_errors` | `id` (bigint, identidad) | Bitácora de errores de ingesta con `execution_id`, `vacancy_key`, `stage` y `message`. |

Las relaciones se establecen mediante claves foráneas.

| Columna | Referencia | Cardinalidad |
|---------|------------|--------------|
| `user_preferences.chat_id` | `telegram_users.chat_id` | 1 a 1 |
| `notifications_sent.chat_id` | `telegram_users.chat_id` | N a 1 |
| `notifications_sent.job_id` | `jobs.id` | N a 1 |

La relación de muchos a muchos entre usuarios y vacantes se resuelve mediante `notifications_sent`. Su clave primaria compuesta impide por construcción que una misma vacante se registre más de una vez para un mismo chat.

#### Estructura de la tabla `jobs`

Los atributos se organizan en cuatro grupos.

* **Identificación.** `job_uid` (text), `source` (text), `external_id` (text), `url` (text), `url_canonical` (text) y `application_url` (text). El `job_uid` se construye como la concatenación de la fuente con el identificador original o, en su ausencia, con el hash MD5 de la URL canónica.
* **Datos de la oferta.** `title`, `company`, `category`, `location`, `job_type` y `description` (text), `published_at` (timestamptz) y `tags` (text[]).
* **Datos estructurados por el modelo.** `salary_min` y `salary_max` (numeric), `salary_currency` (char(3)), `salary_period` y `salary_raw` (text), `seniority` y `work_modality` (text), `technologies` y `skills` (text[]), `llm_model` (text) y `llm_raw` (jsonb). Los valores desconocidos se almacenan como `NULL`, de modo que el sistema no infiere información ausente en la oferta. La salida íntegra del modelo se conserva en `llm_raw` con fines de auditoría.
* **Control interno.** `fingerprint` (text), `is_active` (boolean), `times_seen` (integer), `first_seen_at`, `last_seen_at` y `updated_at` (timestamptz).

#### Integridad de dominio

Los dominios de los campos categóricos se imponen mediante restricciones `CHECK`.

| Campo | Restricción |
|-------|-------------|
| `jobs.source` | No vacío y en minúsculas. |
| `jobs.url` | Debe cumplir la expresión regular `^https?://`. |
| `jobs.salary_currency` | `NULL` o código de tres letras en mayúsculas (ISO 4217). |
| `jobs.salary_period` | `NULL` o uno de hour, day, week, month, year, contract. |
| `jobs.seniority` | `NULL` o uno de internship, junior, mid, senior, lead, executive. |
| `jobs.work_modality` | `NULL` o uno de remote, hybrid, onsite. |
| `user_preferences.seniority` | Subconjunto de los valores válidos de nivel, validado con el operador `<@`. |
| `user_preferences.salary_period` | `NULL` o uno de hour, day, week, month, year. |

Las columnas `technologies`, `skills`, `tags`, `keywords` y `seniority` (en `user_preferences`) son arreglos de texto con valor por defecto igual al arreglo vacío y restricción `NOT NULL`, lo que evita comparar contra `NULL` en las consultas de coincidencia.

#### Unicidad y semántica del upsert

La prevención de duplicados se apoya en tres mecanismos.

* **`job_uid` con restricción `UNIQUE`.** Es la identidad lógica de la vacante y el objetivo de la cláusula `ON CONFLICT`.
* **`url_canonical` con restricción `UNIQUE`.** Se obtiene normalizando la URL a minúsculas y eliminando parámetros de consulta, fragmento, prefijo `www.` y barra final. Actúa como red de seguridad cuando una misma publicación se recibe con enlaces distintos. Si la URL canónica ya existe, la función reutiliza el `job_uid` almacenado.
* **`fingerprint`.** Es el hash MD5 de la concatenación de empresa y título en minúsculas, definido como valor por defecto de la columna. No impone unicidad, pues una oferta puede repetirse de forma legítima en otra sede o país, pero permite detectar la misma vacante publicada en fuentes distintas.

La escritura la realiza `upsert_job_enriched`, que primero busca la vacante por `job_uid` o por `url_canonical`. Si existe, la actualiza: incrementa `times_seen`, renueva `last_seen_at` y restablece `is_active` a verdadero. Si no existe, la inserta. Los campos opcionales se actualizan con `COALESCE(nuevo, existente)`, por lo que un valor nulo entrante nunca sobrescribe un dato almacenado. En los arreglos, el valor nuevo reemplaza al anterior solo si contiene al menos un elemento. La función normaliza antes de guardar: moneda de tres letras mayúsculas, periodo y nivel dentro de los valores permitidos, y rango salarial corregido si llega invertido. Cualquier valor inválido queda en `NULL`. Si la vacante choca con otra por una restricción de unicidad, devuelve `duplicate_skipped` en lugar de un error.

#### Funciones SQL

La lógica de negocio se expone como funciones PostgreSQL invocadas por RPC.

| Función | Uso |
|---------|-----|
| `upsert_job_enriched` | Inserta o actualiza una vacante ya enriquecida. La invoca el workflow de Ingesta. |
| `buscar_vacantes` | Devuelve vacantes activas ordenadas por coincidencias con los filtros recibidos. Si no recibe filtros, usa las preferencias guardadas del chat. La invoca el workflow del Bot. |
| `alertas_pendientes` | Devuelve las parejas de chat y vacante pendientes de notificar según las preferencias, con un máximo definido por `p_limite`. La invoca el workflow de Alertas. |
| `marcar_enviadas` | Registra en `notifications_sent` cada envío exitoso, con semántica idempotente. |
| `registrar_usuario` | Crea el usuario de Telegram o actualiza su nombre y su última actividad. |
| `obtener_preferencias` | Devuelve las preferencias guardadas de un chat. |
| `guardar_preferencias` | Guarda solo los campos que llegan en la petición y conserva el resto. Descarta niveles de seniority no válidos. |
| `get_telegram_offset` | Lee el offset de `getUpdates` desde `bot_state`. |
| `set_telegram_offset` | Actualiza el offset y nunca lo hace retroceder (`GREATEST`). |

Un disparador `BEFORE UPDATE`, basado en la función `set_updated_at`, mantiene el campo `updated_at` en `jobs` y en `user_preferences`.

#### Índices

Para las consultas habituales del sistema, el diseño contempla índices B-tree sobre `fingerprint`, `published_at` (descendente), (`is_active`, `last_seen_at`) y `seniority`, además de índices GIN sobre `technologies` y `skills`. Estos últimos aceleran los operadores de contención y solapamiento de arreglos, como `&&`, empleados para cruzar las vacantes con las preferencias. Las claves primarias y las restricciones `UNIQUE` generan sus propios índices de forma implícita.

#### Orden de ejecución de los scripts SQL

Para reconstruir la base desde cero, ejecutar en el SQL Editor de Supabase, en este orden:

1. `schema.sql`: tabla `jobs`, restricciones, índices y RLS.
2. `telegram_opcional.sql`: usuarios, preferencias y notificaciones enviadas.
3. `bot_state.sql`: estado del bot y ampliación de los niveles de seniority.
4. `rpc_functions.sql`: las 9 funciones RPC y sus permisos.

`depuracion.sql` y `executions.sql` son opcionales.

#### Seguridad

Todas las tablas tienen habilitado **Row Level Security** y no definen políticas, por lo que los roles `anon` y `authenticated` no tienen acceso a los datos. Únicamente `service_role`, que omite RLS y es la credencial usada por n8n desde el servidor, puede leer y escribir. Los permisos de ejecución de las funciones se revocan a `public`, `anon` y `authenticated`, y se otorgan de forma explícita a `service_role`. Esta clave no debe incluirse en los workflows exportados ni en el repositorio.

#### Observabilidad y mantenimiento

La tabla `ingestion_errors` permite trazar los fallos de la ingesta por ejecución, vacante y etapa del flujo. Como apoyo adicional, el proyecto incluye vistas de control para detectar posibles duplicados entre fuentes, medir el porcentaje de campos completados por el modelo y resumir las vacantes por fuente, además de una función de depuración que marca como inactivas las vacantes no vistas durante un número configurable de días y, de forma opcional, elimina las inactivas más antiguas. Esta función puede programarse de forma periódica con la extensión `pg_cron`.

### 4.2 Workflow de n8n para ingesta de vacantes

* **Programación y consulta.** Ingesta tiene un disparador configurado cada 12 horas y una entrada manual para pruebas. Consulta Remotive y Remote OK por separado. Cada rama valida la respuesta y contempla un reintento ante errores temporales. Si una fuente falla, el flujo puede procesar la otra.
* **Validación.** Reúne las respuestas de las dos fuentes. Conserva vacantes con datos mínimos utilizables y un enlace HTTP o HTTPS de publicación o postulación. Prioriza perfiles tecnológicos por título, categoría o etiquetas y descarta ofertas con señales explícitas de cierre.
* **Deduplicación.** Dentro de la misma ejecución, compara la fuente y el ID original o la URL de publicación. Una URL de postulación compartida puede pertenecer a varias vacantes. Si faltan el ID y la URL de publicación, la URL de postulación sirve como clave de respaldo.
* **Registro de ingesta.** El nodo **Registrar ejecución** muestra cuántas vacantes se recibieron, descartaron y entregaron al siguiente paso por fuente y en total. Este conteo se calcula antes de Claude y del guardado.
* **Enriquecimiento y guardado.** Claude devuelve campos estructurados de salario, nivel, tecnologías, habilidades y modalidad laboral. n8n valida y normaliza el resultado, conserva los datos originales de la oferta y envía cada ítem a la función **upsert_job_enriched** de Supabase. Después invoca **Tech Job Scout - Alertas** una vez por ejecución que llega a ese paso.

<p align="center"> <img src="imagenes/Ingesta1.png" alt="Ingesta de vacantes 1 n8n" width="700"></p>

<p align="center"> <img src="imagenes/Ingesta2.png" alt="Ingesta de vacantes 1 n8n" width="800"></p>

### 4.3 Workflow de n8n para alertas

* **Inicio.** El flujo se activa desde Ingesta y también admite una ejecución manual.
* **Selección.** El nodo **Buscar alertas** consulta la función **alertas_pendientes** con el parámetro **p_limite** configurado en 6. La función determina cuáles ofertas están pendientes para cada chat y cómo aplica ese límite.
* **Envío.** El nodo **Expandir vacantes** prepara un mensaje por cada pareja de chat y vacante. Telegram envía el mensaje con un botón **Ver vacante**. El texto muestra título, empresa y, si están disponibles, ubicación, modalidad, nivel, salario y tecnologías.
* **Registro.** Tras un envío exitoso, **Marcar enviada** llama a **marcar_enviadas** con el identificador del chat y de la vacante. El sistema usa ese registro para excluir la pareja de futuras alertas.

<p align="center"> <img src="imagenes/Alertas.png" alt="Alertas n8n" width="700"></p>

### 4.4 Workflow de n8n para el bot de Telegram

* **Recepción de mensajes.** El bot consulta Telegram mediante **getUpdates** cada 15 segundos en el export revisado. Guarda en Supabase el identificador de la última actualización leída. Procesa mensajes de texto de chats privados.
* **Contexto y comandos.** El flujo recupera las preferencias asociadas al chat y dirige los comandos reconocidos a su ruta. Para las búsquedas escritas con palabras propias y otras solicitudes de texto libre, Claude identifica la intención y extrae filtros. n8n valida la respuesta antes de consultar o modificar datos.
* **Respuesta.** Según la intención, el bot busca vacantes, muestra o guarda preferencias, o envía ayuda. Las búsquedas solicitan hasta seis vacantes a Supabase. Cuando un resultado tiene enlace, el bot añade **Ver vacante**.

<p align="center"> <img src="imagenes/BotTelegram1.png" alt="Bot Telegram 1 n8n" width="700"></p>

<p align="center"> <img src="imagenes/BotTelegram2.png" alt="Bot Telegram 2 n8n" width="600"></p>

<p align="center"> <img src="imagenes/BotTelegram3.png" alt="Bot Telegram 3 n8n" width="800"></p>

### 4.5 Despliegue y alojamiento

El proyecto está alojado en una Raspberry Pi 5 (8 GB RAM) con Debian GNU/Linux 13 (Trixie), arquitectura ARM64 y almacenamiento mediante microSD de aproximadamente 30 GB. La Raspberry funciona como servidor central y está preparada para operar continuamente sin depender de una computadora externa.

El despliegue de n8n se realiza mediante Docker y Docker Compose, utilizando la imagen oficial docker.n8n.io/n8nio/n8n:latest. El servicio se ejecuta en el puerto 5678, con persistencia de datos mediante el volumen Docker n8n_n8n_data, almacenado en /home/node/.n8n.

El acceso remoto se gestiona mediante Tailscale y Tailscale Serve, proporcionando una conexión HTTPS privada. Cloudflare Tunnel también está configurado para acceso SSH remoto. La infraestructura permite ejecutar automatizaciones continuamente, conectándose a servicios externos como Supabase, Telegram y APIs de inteligencia artificial.

## 5. Uso y comandos del bot

* **/start** inicia la interacción, llama al registro del usuario en Supabase y muestra la bienvenida.
* **/ayuda** o **/help** muestra los comandos y ejemplos de uso.
* **/preferencias** muestra las tecnologías, el nivel, las palabras clave, el salario mínimo y el estado de las alertas guardadas como preferidas por el usuario.
* **/ultimas** consulta hasta seis resultados con el identificador del chat y sin filtros explícitos. Como no recibe filtros, la función `buscar_vacantes` usa las preferencias guardadas del chat y devuelve las vacantes activas con al menos una coincidencia, ordenadas por cantidad de coincidencias y por fecha de publicación. Si el usuario no tiene preferencias guardadas, devuelve las más recientes.
* **/buscar Python junior** hace una búsqueda puntual. También se puede escribir **Busca vacantes de Python junior** o mensajes parecidos. Ambos mensajes pasan por la interpretación de filtros del bot.
* **Quiero recibir ofertas de React senior** o mensajes parecidos sirve para solicitar guardar preferencias para futuras alertas.
* **Pausa las alertas** o **Activa las alertas** o mensajes parecidos sirve para solicitar cambiar el estado de las notificaciones del chat.

Después de configurar las preferencias, el usuario puede recibir alertas sin escribir un comando en cada ronda. El envío depende de que el flujo de Alertas se ejecute y encuentre ofertas pendientes para ese chat.

## 6. Configuración y puesta en marcha

* **Preparar Supabase.** Cargar el esquema y las funciones SQL correspondientes a la versión del proyecto. Verificar que estén disponibles las funciones que invocan los tres workflows.
* **Importar los workflows.** Cargar en n8n los JSON de **Ingesta de vacantes**, **Alertas** y **Bot Telegram**. En el nodo final de Ingesta, seleccionar **Tech Job Scout - Alertas** como subworkflow de destino, especialmente si la importación cambia su identificador.
* **Configurar las credenciales.** Asignar las credenciales de Supabase, Anthropic y Telegram a sus nodos. Configurar la recepción de Telegram con el token del mismo bot mediante un secreto de la instancia. Verificar que el JSON que se comparte esté libre de tokens y claves.
* **Revisar la programación.** Comprobar la zona horaria en n8n, el intervalo de 12 horas de Ingesta y la consulta de mensajes cada 15 segundos del bot. Publicar los workflows para habilitar las ejecuciones automáticas.
* **Comprobar una ejecución completa.** Revisar el resumen de Ingesta y el guardado en Supabase. Desde un chat de prueba, enviar **/ayuda**, hacer una búsqueda y guardar una preferencia. Comprobar la recepción de una alerta con enlace y repetir la ronda para verificar que la misma vacante no vuelva a notificarse a ese chat. Una ejecución manual de Alertas puede enviar mensajes reales.
