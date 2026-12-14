-- bot_state.sql -> estado del bot de Telegram + ajuste de seniority
-- Ejecutar DESPUÉS de schema.sql y telegram_opcional.sql, y ANTES de rpc_functions.sql.
-- Es idempotente: se puede correr varias veces, también sobre la base ya desplegada.

-- 1) Tabla de una sola fila con el offset de getUpdates
create table if not exists public.bot_state (
    id              smallint    primary key default 1
                        constraint bot_state_single_row check (id = 1),
    telegram_offset bigint      not null default 0,
    updated_at      timestamptz not null default now()
);

insert into public.bot_state (id) values (1) on conflict do nothing;

-- RLS activo sin políticas: solo service_role (n8n) puede leer/escribir
alter table public.bot_state enable row level security;

-- 2) Seniority: el bot y la ingesta usan 6 niveles, no 3.
--    (internship, junior, mid, senior, lead, executive)
--    Se amplían las restricciones; si ya estaban así en Supabase, no cambia nada.
alter table public.jobs drop constraint if exists jobs_seniority_chk;
alter table public.jobs add constraint jobs_seniority_chk
    check (seniority is null
           or seniority in ('internship','junior','mid','senior','lead','executive'));

alter table public.user_preferences drop constraint if exists prefs_seniority_chk;
alter table public.user_preferences add constraint prefs_seniority_chk
    check (seniority <@ array['internship','junior','mid','senior','lead','executive']);