-- telegram_opcional.sql  ->  persistencia para el bot de Telegram
-- Cubre: "guardar preferencias de los usuarios" y "evitar re-notificar empleos ya vistos".

-- Usuarios del bot (chat_id de Telegram)
create table if not exists public.telegram_users (
    chat_id      bigint primary key,
    username     text,
    first_name   text,
    created_at   timestamptz not null default now(),
    last_seen_at timestamptz not null default now()
);

-- Preferencias (comando /preferencias)
create table if not exists public.user_preferences (
    chat_id       bigint primary key
                    references public.telegram_users (chat_id) on delete cascade,
    keywords      text[]  not null default '{}',   -- ej. {python, backend}
    technologies  text[]  not null default '{}',   -- ej. {react, node}  (en minúsculas)
    seniority     text[]  not null default '{}',   -- subconjunto de {internship, junior, mid, senior, lead, executive}
    min_salary    numeric(12,2),
    salary_currency char(3),
    salary_period text,
    alerts_enabled boolean not null default true,
    updated_at    timestamptz not null default now(),

    constraint prefs_seniority_chk check (seniority <@ array['internship','junior','mid','senior','lead','executive']),
    constraint prefs_period_chk    check (salary_period is null
                                          or salary_period in ('hour','day','week','month','year'))
);

drop trigger if exists trg_prefs_updated_at on public.user_preferences;
create trigger trg_prefs_updated_at
    before update on public.user_preferences
    for each row execute function public.set_updated_at();

-- Vacantes ya enviadas a cada usuario (evita re-notificar) 
-- La clave primaria compuesta garantiza que una vacante se envíe UNA sola vez por chat.
create table if not exists public.notifications_sent (
    chat_id   bigint not null references public.telegram_users (chat_id) on delete cascade,
    job_id    uuid   not null references public.jobs (id)               on delete cascade,
    sent_at   timestamptz not null default now(),
    primary key (chat_id, job_id)
);

create index if not exists notifications_sent_job_idx on public.notifications_sent (job_id);

-- Seguridad: RLS activo sin políticas (solo service_role desde n8n) 
alter table public.telegram_users    enable row level security;
alter table public.user_preferences  enable row level security;
alter table public.notifications_sent enable row level security;

-- 
-- Ejemplo de consulta para el bot (vacantes nuevas para un usuario):
--
-- select j.*
-- from public.jobs j
-- join public.user_preferences p on p.chat_id = 123456789
-- where j.is_active
--   and not exists (select 1 from public.notifications_sent n
--                   where n.chat_id = p.chat_id and n.job_id = j.id)
--   and (cardinality(p.technologies) = 0 or j.technologies && p.technologies)
--   and (cardinality(p.seniority)    = 0 or j.seniority = any (p.seniority))
-- order by j.published_at desc nulls last
-- limit 5;
--
-- Registrar un envío (idempotente):
-- insert into public.notifications_sent (chat_id, job_id)
-- values (123456789, '<uuid de la vacante>')
-- on conflict do nothing;