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

FALTA ESCRIBIR ACERCA DE LA BASE DE DATOS

### 4.2 Workflow de n8n para ingesta de vacantes

* **Programación y consulta.** Ingesta tiene un disparador configurado cada 12 horas y una entrada manual para pruebas. Consulta Remotive y Remote OK por separado. Cada rama valida la respuesta y contempla un reintento ante errores temporales. Si una fuente falla, el flujo puede procesar la otra.
* **Validación.** Reúne las respuestas de las dos fuentes. Conserva vacantes con datos mínimos utilizables y un enlace HTTP o HTTPS de publicación o postulación. Prioriza perfiles tecnológicos por título, categoría o etiquetas y descarta ofertas con señales explícitas de cierre.
* **Deduplicación.** Dentro de la misma ejecución, compara la fuente y el ID original o la URL de publicación. Una URL de postulación compartida puede pertenecer a varias vacantes. Si faltan el ID y la URL de publicación, la URL de postulación sirve como clave de respaldo.
* **Registro de ingesta.** El nodo **Registrar ejecución** muestra cuántas vacantes se recibieron, descartaron y entregaron al siguiente paso por fuente y en total. Este conteo se calcula antes de Claude y del guardado.
* **Enriquecimiento y guardado.** Claude devuelve campos estructurados de salario, nivel, tecnologías, habilidades y modalidad laboral. n8n valida y normaliza el resultado, conserva los datos originales de la oferta y envía cada ítem a la función **upsert_job_enriched** de Supabase. Después invoca **Tech Job Scout - Alertas** una vez por ejecución que llega a ese paso.

### 4.3 Workflow de n8n para alertas

* **Inicio.** El flujo se activa desde Ingesta y también admite una ejecución manual.
* **Selección.** El nodo **Buscar alertas** consulta la función **alertas_pendientes** con el parámetro **p_limite** configurado en 6. La función determina cuáles ofertas están pendientes para cada chat y cómo aplica ese límite.
* **Envío.** El nodo **Expandir vacantes** prepara un mensaje por cada pareja de chat y vacante. Telegram envía el mensaje con un botón **Ver vacante**. El texto muestra título, empresa y, si están disponibles, ubicación, modalidad, nivel, salario y tecnologías.
* **Registro.** Tras un envío exitoso, **Marcar enviada** llama a **marcar_enviadas** con el identificador del chat y de la vacante. El sistema usa ese registro para excluir la pareja de futuras alertas.

### 4.4 Workflow de n8n para el bot de Telegram

* **Recepción de mensajes.** El bot consulta Telegram mediante **getUpdates** cada 15 segundos en el export revisado. Guarda en Supabase el identificador de la última actualización leída. Procesa mensajes de texto de chats privados.
* **Contexto y comandos.** El flujo recupera las preferencias asociadas al chat y dirige los comandos reconocidos a su ruta. Para las búsquedas escritas con palabras propias y otras solicitudes de texto libre, Claude identifica la intención y extrae filtros. n8n valida la respuesta antes de consultar o modificar datos.
* **Respuesta.** Según la intención, el bot busca vacantes, muestra o guarda preferencias, o envía ayuda. Las búsquedas solicitan hasta seis vacantes a Supabase. Cuando un resultado tiene enlace, el bot añade **Ver vacante**.

### 4.5 Despliegue y alojamiento 

FALTA ESCRIBIR ACERCA DE ESTO

## 5. Uso y comandos del bot

* **/start** inicia la interacción, llama al registro del usuario en Supabase y muestra la bienvenida.
* **/ayuda** o **/help** muestra los comandos y ejemplos de uso.
* **/preferencias** muestra las tecnologías, el nivel, las palabras clave, el salario mínimo y el estado de las alertas guardadas como preferidas por el usuario.
* **/ultimas** consulta hasta seis resultados con el identificador del chat y sin filtros explícitos. Supabase decide qué vacantes devuelve y en qué orden (FALTA ACLARAR).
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

