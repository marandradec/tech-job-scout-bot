create table if not exists public.ingestion_errors (
  id bigint generated always as identity primary key,
  created_at timestamptz not null default now(),
  execution_id text,
  vacancy_key text,
  stage text,
  message text
);