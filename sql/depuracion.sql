-- depuracion.sql  ->  vistas de control y depuración de la base de datos

-- Vista 1: posibles duplicados ENTRE fuentes (misma empresa + mismo título)
-- No se borran solos: puede haber ofertas legítimas repetidas (otra sede/país).
create or replace view public.v_possible_duplicates
with (security_invoker = true) as
select
    fingerprint,
    count(*)                        as copies,
    min(company)                    as company,
    min(title)                      as title,
    array_agg(source order by source) as sources,
    array_agg(url    order by source) as urls
from public.jobs
group by fingerprint
having count(*) > 1;

-- Vista 2: calidad de los datos extraídos por el LLM
-- Sirve para el criterio "qué tan confiable es el LLM": % de campos rellenos.
create or replace view public.v_data_quality
with (security_invoker = true) as
select
    count(*)                                                        as total_jobs,
    count(*) filter (where is_active)                               as active_jobs,
    round(100.0 * count(*) filter (where salary_min is not null or salary_max is not null)
          / nullif(count(*), 0), 1)                                 as pct_with_salary,
    round(100.0 * count(*) filter (where seniority is not null)
          / nullif(count(*), 0), 1)                                 as pct_with_seniority,
    round(100.0 * count(*) filter (where cardinality(technologies) > 0)
          / nullif(count(*), 0), 1)                                 as pct_with_technologies,
    count(*) filter (where llm_raw is null)                         as jobs_without_llm_output
from public.jobs;

-- Vista 3: resumen por fuente
create or replace view public.v_jobs_by_source
with (security_invoker = true) as
select
    source,
    count(*)                              as total,
    count(*) filter (where is_active)     as active,
    max(last_seen_at)                     as last_seen,
    max(first_seen_at)                    as last_new_job
from public.jobs
group by source
order by total desc;

-- Función de depuración periódica
--   p_inactive_days : marca como inactivas las vacantes que no aparecen en las
--                     fuentes desde hace N días (probablemente ya cerradas).
--   p_delete_days   : si no es NULL, BORRA las inactivas con más de N días.
-- Devuelve cuántas filas se marcaron / borraron.
create or replace function public.depurar_jobs(
    p_inactive_days integer default 30,
    p_delete_days   integer default null
)
returns jsonb
language plpgsql
security invoker
set search_path = public
as $$
declare
    v_deactivated integer := 0;
    v_deleted     integer := 0;
begin
    update public.jobs
       set is_active = false
     where is_active
       and last_seen_at < now() - make_interval(days => p_inactive_days);
    get diagnostics v_deactivated = row_count;

    if p_delete_days is not null then
        delete from public.jobs
         where not is_active
           and last_seen_at < now() - make_interval(days => p_delete_days);
        get diagnostics v_deleted = row_count;
    end if;

    return jsonb_build_object(
        'deactivated', v_deactivated,
        'deleted',     v_deleted,
        'ran_at',      now()
    );
end;
$$;

revoke all on function public.depurar_jobs(integer, integer) from public, anon, authenticated;
grant execute on function public.depurar_jobs(integer, integer) to service_role;

-- Uso manual (SQL Editor):
--   select public.depurar_jobs(30, null);    -- solo marca inactivas
--   select public.depurar_jobs(30, 180);     -- además borra inactivas > 180 días
--   select * from public.v_possible_duplicates;
--   select * from public.v_data_quality;
--   select * from public.v_jobs_by_source;

-- OPCIONAL: programarlo cada día a las 03:00 UTC con pg_cron.
-- Primero activar la extensión: Dashboard > Database > Extensions > pg_cron.
-- Luego descomentar:
--
-- select cron.schedule(
--     'depurar-jobs-diario',
--     '0 3 * * *',
--     $$ select public.depurar_jobs(30, null); $$
-- );
--
-- Para quitarlo:  select cron.unschedule('depurar-jobs-diario');
