-- schema.sql  ->  modelo relacional principal (Supabase / PostgreSQL)

create extension if not exists pgcrypto;  -- gen_random_uuid()

-- Tabla principal: vacantes
create table if not exists public.jobs (
    id               uuid primary key default gen_random_uuid(),

    -- Identificadores únicos (anti-duplicados) 
    -- job_uid = '<fuente>:<id_externo>'  o  '<fuente>:<md5(url_canonica)>'
    job_uid          text not null,
    source           text not null,                 -- remotive | remoteok | weworkremotely
    external_id      text,                          -- id de la oferta en la fuente (puede faltar en RSS)
    url              text not null,                 -- enlace oficial (botón inline de Telegram)
    url_canonical    text not null,                 -- url sin query/fragmento/slash final

    -- Datos de la vacante (Persona 1: ingesta) 
    title            text not null,
    company          text,
    category         text,
    location         text,                          -- ubicación requerida (ej. "Worldwide")
    job_type         text,                          -- full_time, contract, etc.
    description      text,
    published_at     timestamptz,

    -- Datos estructurados por el LLM (Persona 2) 
    -- Campos desconocidos = NULL
    salary_min       numeric(12,2),
    salary_max       numeric(12,2),
    salary_currency  char(3),                       -- ISO 4217: USD, EUR...
    salary_period    text,                          -- hour | day | week | month | year | contract
    salary_raw       text,
    seniority        text,                          -- internship | junior | mid | senior | lead | executive
    work_modality    text,                          -- remote | hybrid | onsite
    technologies     text[] not null default '{}',
    skills           text[] not null default '{}',
    tags             text[] not null default '{}',
    application_url  text,
    llm_model        text,
    llm_raw          jsonb,                         -- salida cruda del LLM (auditoría)

    -- Control interno 
    fingerprint      text generated always as
                       (md5(lower(coalesce(company, '')) || '|' || lower(title))) stored,
    is_active        boolean not null default true,
    times_seen       integer not null default 1,
    first_seen_at    timestamptz not null default now(),
    last_seen_at     timestamptz not null default now(),
    updated_at       timestamptz not null default now(),

    -- Restricciones 
    constraint jobs_job_uid_key        unique (job_uid),
    constraint jobs_url_canonical_key  unique (url_canonical),
    constraint jobs_source_chk         check (source <> '' and source = lower(source)),
    constraint jobs_url_chk            check (url ~* '^https?://'),
    constraint jobs_salary_range_chk   check (salary_min is null or salary_max is null or salary_min <= salary_max),
    constraint jobs_salary_pos_chk     check ((salary_min is null or salary_min >= 0) and (salary_max is null or salary_max >= 0)),
    constraint jobs_currency_chk       check (salary_currency is null or salary_currency = upper(salary_currency)),
    constraint jobs_period_chk         check (salary_period is null or salary_period in ('hour','day','week','month','year','contract')),
    constraint jobs_seniority_chk      check (seniority is null or seniority in ('internship','junior','mid','senior','lead','executive'))
);

comment on table  public.jobs is 'Vacantes remotas de tecnología, sin duplicados (job_uid y url_canonical únicos).';
comment on column public.jobs.job_uid is 'Identificador único: fuente + id externo (o hash de la URL si la fuente no da id).';
comment on column public.jobs.fingerprint is 'md5(empresa|título): ayuda a detectar la misma oferta publicada en varias fuentes.';

-- Migración idempotente si la tabla ya existía sin las columnas extendidas
alter table public.jobs
  add column if not exists salary_raw      text,
  add column if not exists work_modality   text,
  add column if not exists tags            text[] not null default '{}',
  add column if not exists application_url text;

-- Índices (consultas típicas del bot: por tecnología, seniority, recientes)
create index if not exists jobs_fingerprint_idx   on public.jobs (fingerprint);
create index if not exists jobs_published_at_idx  on public.jobs (published_at desc);
create index if not exists jobs_active_seen_idx   on public.jobs (is_active, last_seen_at desc);
create index if not exists jobs_seniority_idx     on public.jobs (seniority);
create index if not exists jobs_technologies_gin  on public.jobs using gin (technologies);
create index if not exists jobs_skills_gin        on public.jobs using gin (skills);

-- updated_at automático
create or replace function public.set_updated_at()
returns trigger
language plpgsql
as $$
begin
    new.updated_at := now();
    return new;
end;
$$;

drop trigger if exists trg_jobs_updated_at on public.jobs;
create trigger trg_jobs_updated_at
    before update on public.jobs
    for each row execute function public.set_updated_at();

-- Seguridad: RLS activo y SIN políticas => solo la clave service_role / secret
-- (la que usa n8n en el servidor) puede leer/escribir. anon queda bloqueado.

alter table public.jobs enable row level security;