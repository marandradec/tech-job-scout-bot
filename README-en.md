[English](README-en.md) · [Español](README.md)

# Tech Job Scout

## 1. Project overview

Tech Job Scout is an automated system for finding remote technology jobs and browsing them in Telegram. It collects listings from Remotive and Remote OK, validates them, and uses a language model to extract information such as salary ranges, experience levels, technologies, and required skills.

The system stores job listings and user preferences in Supabase. In a private chat with the bot, users can search for jobs in their own words, view their preferences, and receive automatic alerts when there are pending listings that match those preferences.

## 2. Technologies and tools

* **n8n** orchestrates job ingestion, message processing, and alert delivery. The workflows are exported in JSON format.
* **Supabase and PostgreSQL** provide the relational database. n8n calls PostgreSQL functions through the Supabase REST API.
* **Claude Haiku 5.5 by Anthropic** extracts structured information from listings and interprets requests users write in Telegram.
* **Telegram Bot API** retrieves messages sent to the bot, delivers replies and alerts, and supports buttons that link to job listings.
* **JavaScript** handles validation, transformations, and message formatting in n8n Code nodes.
* **SQL** defines the database schema and the functions the project uses.

## 3. Job sources and APIs

* **Remotive** provides job listings through [https://remotive.com/api/remote-jobs](https://remotive.com/api/remote-jobs). The workflow reads the listings from the jobs array.
* **Remote OK** provides job listings through [https://remoteok.com/api](https://remoteok.com/api). The workflow separates the feed metadata from the job records.

The ingestion workflow queries both APIs using GET. The bot searches the listings stored in Supabase. Each result links to the job posting or the application page.

## 4. Project architecture

The **Ingesta de vacantes** workflow populates the job catalog in Supabase. The **Bot Telegram** workflow queries that catalog to answer users and stores preferences for each chat. The **Alertas** workflow uses those preferences to identify pending alerts and notify users. The ingestion workflow calls the alerts workflow after the database write step.

### 4.1 Database

#### Database engine and access model

The persistence layer uses PostgreSQL managed by Supabase, in the `public` schema. It serves as the shared source of truth for all three workflows. n8n accesses the database through the Supabase REST API (PostgREST), authenticates with the `service_role` key, and calls RPC functions to read and write data. The database enforces the integrity rules.

#### Relational model

The schema contains six tables.

| Table | Primary key | Description |
|-------|-------------|-------------|
| `jobs` | `id` (uuid, generated with `gen_random_uuid()`) | Job catalog containing the original listing data and the fields structured by the language model. |
| `telegram_users` | `chat_id` (bigint) | Registered bot users. |
| `user_preferences` | `chat_id` (bigint) | Search preferences and alert status for each chat. |
| `notifications_sent` | (`chat_id`, `job_id`) | Record of the job listings sent to each chat. |
| `bot_state` | `id` (smallint) | Single-row table enforced by `CHECK (id = 1)`. It stores `telegram_offset` for polling with `getUpdates`. |
| `ingestion_errors` | `id` (bigint, identity) | Ingestion error log containing `execution_id`, `vacancy_key`, `stage`, and `message`. |

Foreign keys define the relationships between tables.

| Column | References | Cardinality |
|--------|------------|-------------|
| `user_preferences.chat_id` | `telegram_users.chat_id` | 1 to 1 |
| `notifications_sent.chat_id` | `telegram_users.chat_id` | N to 1 |
| `notifications_sent.job_id` | `jobs.id` | N to 1 |

The `notifications_sent` table represents the many-to-many relationship between users and job listings. Its composite primary key prevents the same listing from being recorded more than once for the same chat.

#### Structure of the `jobs` table

The columns fall into four groups.

* **Identification.** `job_uid` (text), `source` (text), `external_id` (text), `url` (text), `url_canonical` (text), and `application_url` (text). The system builds `job_uid` by combining the source with the original ID, or with the MD5 hash of the canonical URL if the original ID is unavailable.
* **Listing data.** `title`, `company`, `category`, `location`, `job_type`, and `description` (text), `published_at` (timestamptz), and `tags` (text[]).
* **Data structured by the model.** `salary_min` and `salary_max` (numeric), `salary_currency` (char(3)), `salary_period` and `salary_raw` (text), `seniority` and `work_modality` (text), `technologies` and `skills` (text[]), `llm_model` (text), and `llm_raw` (jsonb). The system stores missing information as `NULL` and keeps the full model output in `llm_raw` for auditing.
* **Internal tracking.** `fingerprint` (text), `is_active` (boolean), `times_seen` (integer), `first_seen_at`, `last_seen_at`, and `updated_at` (timestamptz).

#### Domain integrity

`CHECK` constraints enforce the allowed values for categorical fields.

| Field | Constraint |
|-------|------------|
| `jobs.source` | Nonempty and lowercase. |
| `jobs.url` | Must match the regular expression `^https?://`. |
| `jobs.salary_currency` | `NULL` or an uppercase three-letter code (ISO 4217). |
| `jobs.salary_period` | `NULL` or one of hour, day, week, month, year, or contract. |
| `jobs.seniority` | `NULL` or one of internship, junior, mid, senior, lead, or executive. |
| `jobs.work_modality` | `NULL` or one of remote, hybrid, or onsite. |
| `user_preferences.seniority` | A subset of the valid seniority values, checked with the `<@` operator. |
| `user_preferences.salary_period` | `NULL` or one of hour, day, week, month, or year. |

The `technologies`, `skills`, `tags`, `keywords`, and `seniority` columns (the last one in `user_preferences`) are text arrays with an empty array as the default and a `NOT NULL` constraint. Matching queries can therefore compare arrays directly.

#### Uniqueness and upsert behavior

The database relies on three fields to detect duplicates.

* **`job_uid` with a `UNIQUE` constraint.** It identifies the job listing and serves as the target of the `ON CONFLICT` clause.
* **`url_canonical` with a `UNIQUE` constraint.** The database lowercases the URL and removes query parameters, the fragment, the `www.` prefix, and the trailing slash. This catches cases where the same posting arrives with different links. If the canonical URL already exists, the function reuses the stored `job_uid`.
* **`fingerprint`.** The column defaults to the MD5 hash of the company and title joined together in lowercase. The same role can be legitimately listed at different offices or in different countries, so identical fingerprints are allowed. The fingerprint helps identify listings that may appear in multiple sources.

The `upsert_job_enriched` function first looks up the listing by `job_uid` or `url_canonical`. For an existing listing, it increments `times_seen`, updates `last_seen_at`, and sets `is_active` back to true. Otherwise, it inserts the listing. Optional fields use `COALESCE(new, existing)` to keep the stored value when the incoming value is null. An incoming array replaces the existing array only if it contains at least one element. Before saving, the function normalizes the currency to a three-letter uppercase code, checks the salary period and seniority against their allowed values, and corrects reversed salary ranges. Invalid values are stored as `NULL`. If a listing conflicts with another listing on a uniqueness constraint, the function returns `duplicate_skipped`.

#### SQL functions

The workflows invoke PostgreSQL functions through RPC.

| Function | Purpose |
|----------|---------|
| `upsert_job_enriched` | Inserts or updates an enriched listing. The ingestion workflow calls it. |
| `buscar_vacantes` | Returns active listings ranked by how well they match the supplied filters. If no filters are provided, it uses the chat's saved preferences. The bot workflow calls it. |
| `alertas_pendientes` | Returns chat and job pairs that match the saved preferences and are pending notification, up to the limit set by `p_limite`. The alerts workflow calls it. |
| `marcar_enviadas` | Records each successful delivery in `notifications_sent`. Repeating the call has the same effect as calling it once. |
| `registrar_usuario` | Creates the Telegram user or updates their name and last activity. |
| `obtener_preferencias` | Returns the saved preferences for a chat. |
| `guardar_preferencias` | Updates the fields supplied in the request and keeps the other saved values. It discards invalid seniority levels. |
| `get_telegram_offset` | Reads the `getUpdates` offset from `bot_state`. |
| `set_telegram_offset` | Updates the offset, using `GREATEST` to keep it from moving backward. |

A `BEFORE UPDATE` trigger uses the `set_updated_at` function to maintain `updated_at` in `jobs` and `user_preferences`.

#### Indexes

For common queries, the schema includes B-tree indexes on `fingerprint`, `published_at` (descending), (`is_active`, `last_seen_at`), and `seniority`, along with GIN indexes on `technologies` and `skills`. The GIN indexes speed up array containment and overlap operations, such as `&&`, that the system uses to match listings against preferences. Primary keys and `UNIQUE` constraints create their own indexes automatically.

#### SQL script execution order

To rebuild the database from scratch, run these scripts in order in the Supabase SQL Editor.

1. `schema.sql` creates the `jobs` table and sets up constraints, indexes, and RLS.
2. `telegram_opcional.sql` sets up users, preferences, and sent notifications.
3. `bot_state.sql` sets up the bot state and adds seniority levels.
4. `rpc_functions.sql` defines the nine RPC functions and their permissions.

`depuracion.sql` and `executions.sql` are optional.

#### Security

All tables have **Row Level Security** enabled without policies, so the `anon` and `authenticated` roles lack access to the data. Read and write access is available to `service_role`, which bypasses RLS and is the credential n8n uses on the server. Function execution privileges are revoked from `public`, `anon`, and `authenticated`, and granted explicitly to `service_role`. Keep this key out of workflow exports and the repository.

#### Observability and maintenance

The `ingestion_errors` table tracks ingestion failures by execution, job listing, and workflow stage. The project also includes monitoring views that flag potential duplicates across sources, measure the percentage of fields filled in by the model, and summarize listings by source. A cleanup function marks listings as inactive when they have not been seen for a configurable number of days and can optionally delete older inactive listings. The `pg_cron` extension can schedule this function to run periodically.

### 4.2 n8n workflow for job ingestion

* **Scheduling and fetching.** The ingestion workflow has a trigger that runs every 12 hours and a manual trigger for testing. It queries Remotive and Remote OK separately. Each branch validates its response and can retry after a temporary failure. If one source fails, the workflow can process the other.
* **Validation.** The workflow combines responses from both sources. It keeps listings with enough usable information and an HTTP or HTTPS link to the posting or application page. It prioritizes technology roles based on the title, category, or tags, and discards listings explicitly marked as closed.
* **Deduplication.** Within a single run, the workflow compares listings by source and original ID or by posting URL. Several jobs can share an application URL. The workflow uses the application URL as a fallback key when both the original ID and the posting URL are missing.
* **Ingestion logging.** The **Registrar ejecución** node reports how many listings were received, discarded, and passed to the next step, both per source and in total. It calculates these counts before the Claude call and the database write.
* **Enrichment and storage.** Claude returns structured fields for salary, seniority, technologies, skills, and work arrangement. n8n validates and normalizes the result, keeps the original listing data, and sends each item to the **upsert_job_enriched** Supabase function. It then calls **Tech Job Scout - Alertas** once per run that reaches that step.

<p align="center"> <img src="imagenes/Ingesta1.png" alt="Job ingestion in n8n, part 1" width="700"></p>

<p align="center"> <img src="imagenes/Ingesta2.png" alt="Job ingestion in n8n, part 2" width="800"></p>

### 4.3 n8n workflow for alerts

* **Trigger.** The ingestion workflow starts the alerts workflow, which also supports manual execution.
* **Selection.** The **Buscar alertas** node calls **alertas_pendientes** with **p_limite** set to 6. The function determines which listings are pending for each chat and how to apply that limit.
* **Delivery.** The **Expandir vacantes** node prepares a message for each chat and job pair. Telegram sends the message with the **Ver vacante** button to open the listing. The message shows the title, company, and, when available, location, work arrangement, seniority, salary, and technologies.
* **Delivery tracking.** After a successful delivery, **Marcar enviada** calls **marcar_enviadas** with the chat ID and job ID. The system uses that record to exclude the pair from future alerts.

<p align="center"> <img src="imagenes/Alertas.png" alt="Alerts in n8n" width="700"></p>

### 4.4 n8n workflow for the Telegram bot

* **Message retrieval.** In the reviewed export, the bot polls Telegram every 15 seconds using **getUpdates**. It stores the ID of the last update read in Supabase and processes text messages from private chats.
* **Context and commands.** The workflow retrieves preferences for the chat and routes recognized commands. For searches and other requests written in natural language, Claude identifies the intent and extracts filters. n8n validates the response before reading or modifying data.
* **Reply.** Depending on the intent, the bot searches for jobs, shows or saves preferences, or sends help. It requests up to six job listings from Supabase. When a result has a link, the bot adds the **Ver vacante** button.

<p align="center"> <img src="imagenes/BotTelegram1.png" alt="Telegram bot in n8n, part 1" width="700"></p>

<p align="center"> <img src="imagenes/BotTelegram2.png" alt="Telegram bot in n8n, part 2" width="600"></p>

<p align="center"> <img src="imagenes/BotTelegram3.png" alt="Telegram bot in n8n, part 3" width="800"></p>

### 4.5 Deployment and hosting

The project runs on a Raspberry Pi 5 (8 GB RAM) with Debian GNU/Linux 13 (Trixie), ARM64 architecture, and approximately 30 GB of microSD storage. The Raspberry Pi serves as the main server and can run continuously on its own.

n8n is deployed with Docker and Docker Compose using the official image docker.n8n.io/n8nio/n8n:latest. The service runs on port 5678. The Docker volume n8n_n8n_data persists data at /home/node/.n8n.

Tailscale and Tailscale Serve provide private remote access over HTTPS. Cloudflare Tunnel is also configured for remote SSH access. This setup lets the workflows run continuously and connect to external services such as Supabase, Telegram, and AI APIs.

## 5. Using the bot and its commands

* **/start** starts the interaction, calls the user registration function in Supabase, and displays the welcome message.
* **/ayuda** or **/help** displays the available commands and usage examples.
* **/preferencias** shows the user's saved technologies, seniority, keywords, minimum salary, and alert status.
* **/ultimas** requests up to six results using the chat ID and no explicit filters. The `buscar_vacantes` function uses the chat's saved preferences and returns active listings with at least one match, sorted by the number of matches and publication date. If the user has no saved preferences, it returns the most recent listings.
* **/buscar Python junior** runs a one-time search. Users can also write **Find junior Python jobs** or a similar message. The bot interprets the filters from either form.
* **I want to receive senior React job listings** or a similar message asks the bot to save preferences for future alerts.
* **Pause alerts** or **Enable alerts**, or a similar message, asks the bot to change the notification status for the chat.

Once preferences are set, users can receive alerts automatically. An alert is sent when the alerts workflow runs and finds pending listings for that chat.

## 6. Setup and getting started

* **Set up Supabase.** Load the schema and SQL functions for the project version. Verify that the functions called by the three workflows are available.
* **Import the workflows.** Import the JSON exports for **Ingesta de vacantes**, **Alertas**, and **Bot Telegram** into n8n. In the final node of the ingestion workflow, select **Tech Job Scout - Alertas** as the target sub-workflow, especially if the import changes its ID.
* **Configure credentials.** Assign the Supabase, Anthropic, and Telegram credentials to their nodes. Configure message retrieval with the same Telegram bot token stored as an instance secret. Verify that shared JSON exports are free of tokens and keys.
* **Check the schedule.** Verify the n8n time zone, the 12-hour ingestion interval, and the bot's 15-second polling interval. Publish the workflows to enable automatic runs.
* **Check a full run.** Review the ingestion summary and confirm that the listings were saved in Supabase. From a test chat, send **/ayuda**, run a search, and save a preference. Check that an alert arrives with a link, then run the alerts workflow again to verify that the same listing is only sent once to that chat. A manual run of the alerts workflow can send real messages.
