-- upsert_functions.sql  ->  inserción/actualización (UPSERT) sin duplicados
--
-- n8n llama a estas funciones por la API REST de Supabase:
--   POST /rest/v1/rpc/upsert_jobs   body: { "p": [ {vacante}, {vacante}, ... ] }
--   POST /rest/v1/rpc/upsert_job    body: { "p": {vacante} }
--
-- Reglas:
--  * Identidad de una vacante = job_uid ('<fuente>:<id_externo>' o '<fuente>:<md5(url)>')
--    y, como red de seguridad, url_canonical (sin query, fragmento ni slash final).
--  * Si ya existe: se ACTUALIZA (last_seen_at, times_seen) y NO se crea otra fila.
--  * Un valor nuevo NULL nunca borra un dato que ya estaba guardado.
--  * Campos desconocidos quedan NULL: no se inventa información.

-- Helpers de normalización
create or replace function public._safe_numeric(t text)
returns numeric
language sql
immutable
as $$
    select case
        when t ~ '^\s*[0-9]+(\.[0-9]+)?\s*$' then btrim(t)::numeric
        else null
    end
$$;

create or replace function public._jsonb_to_text_array(j jsonb)
returns text[]
language sql
immutable
as $$
    select coalesce(
        array_agg(distinct lower(btrim(x))) filter (where btrim(x) <> ''),
        '{}'::text[]
    )
    from jsonb_array_elements_text(
        case when jsonb_typeof(j) = 'array' then j else '[]'::jsonb end
    ) as t(x)
$$;

create or replace function public._norm_seniority(t text)
returns text
language sql
immutable
as $$
    select case lower(btrim(coalesce(t, '')))
        when 'junior'       then 'junior'
        when 'jr'           then 'junior'
        when 'entry'        then 'junior'
        when 'entry-level'  then 'junior'
        when 'entry level'  then 'junior'
        when 'mid'          then 'mid'
        when 'middle'       then 'mid'
        when 'mid-level'    then 'mid'
        when 'mid level'    then 'mid'
        when 'intermediate' then 'mid'
        when 'semi-senior'  then 'mid'
        when 'semi senior'  then 'mid'
        when 'senior'       then 'senior'
        when 'sr'           then 'senior'
        else null            -- desconocido => NULL
    end
$$;

create or replace function public._norm_period(t text)
returns text
language sql
immutable
as $$
    select case lower(btrim(coalesce(t, '')))
        when 'hour'     then 'hour'
        when 'hourly'   then 'hour'
        when 'day'      then 'day'
        when 'daily'    then 'day'
        when 'week'     then 'week'
        when 'weekly'   then 'week'
        when 'month'    then 'month'
        when 'monthly'  then 'month'
        when 'year'     then 'year'
        when 'yearly'   then 'year'
        when 'annual'   then 'year'
        when 'annually' then 'year'
        else null
    end
$$;

create or replace function public._canonical_url(u text)
returns text
language sql
immutable
as $$
    select regexp_replace(
               regexp_replace(
                   regexp_replace(lower(btrim(u)), '[?#].*$', ''),   -- quita query y fragmento
                   '^(https?://)www\.', '\1'),                        -- quita www.
               '/+$', '')                                             -- quita slash final
$$;

-- upsert_job: una vacante
-- Devuelve: { action: inserted|updated, id, job_uid, possible_duplicates }
create or replace function public.upsert_job(p jsonb)
returns jsonb
language plpgsql
security invoker
set search_path = public
as $$
declare
    v_source    text    := lower(btrim(coalesce(p->>'source', '')));
    v_external  text    := nullif(btrim(coalesce(p->>'external_id', '')), '');
    v_url       text    := nullif(btrim(coalesce(p->>'url', '')), '');
    v_title     text    := nullif(btrim(coalesce(p->>'title', '')), '');
    v_canon     text;
    v_uid       text;
    v_existing  text;
    v_min       numeric := public._safe_numeric(p->>'salary_min');
    v_max       numeric := public._safe_numeric(p->>'salary_max');
    v_tmp       numeric;
    v_currency  text    := nullif(upper(btrim(coalesce(p->>'salary_currency', ''))), '');
    v_published timestamptz;
    v_id        uuid;
    v_inserted  boolean;
    v_dups      integer;
begin
    -- Validación mínima 
    if v_source = '' then
        raise exception 'upsert_job: "source" es obligatorio';
    end if;
    if v_url is null or v_url !~* '^https?://' then
        raise exception 'upsert_job: "url" es obligatoria y debe empezar con http(s)://';
    end if;
    if v_title is null then
        raise exception 'upsert_job: "title" es obligatorio';
    end if;

    -- Normalización 
    v_canon := public._canonical_url(v_url);

    if v_currency is not null and v_currency !~ '^[A-Z]{3}$' then
        v_currency := null;                       -- moneda inválida => desconocida
    end if;

    if v_min is not null and v_max is not null and v_min > v_max then
        v_tmp := v_min; v_min := v_max; v_max := v_tmp;   -- corrige min/max invertidos
    end if;

    begin
        v_published := nullif(btrim(coalesce(p->>'published_at', '')), '')::timestamptz;
    exception when others then
        v_published := null;                      -- fecha ilegible => NULL
    end;

    -- Identidad: si la URL ya existe, reutilizamos su job_uid
    v_uid := v_source || ':' || coalesce(v_external, md5(v_canon));
    select job_uid into v_existing from public.jobs where url_canonical = v_canon;
    if v_existing is not null then
        v_uid := v_existing;
    end if;

    -- UPSERT
    insert into public.jobs as j (
        job_uid, source, external_id, url, url_canonical,
        title, company, category, location, job_type, description, published_at,
        salary_min, salary_max, salary_currency, salary_period,
        seniority, technologies, skills, llm_model, llm_raw
    )
    values (
        v_uid, v_source, v_external, v_url, v_canon,
        v_title,
        nullif(btrim(coalesce(p->>'company', '')), ''),
        nullif(btrim(coalesce(p->>'category', '')), ''),
        nullif(btrim(coalesce(p->>'location', '')), ''),
        nullif(btrim(coalesce(p->>'job_type', '')), ''),
        nullif(btrim(coalesce(p->>'description', '')), ''),
        v_published,
        v_min, v_max, v_currency,
        public._norm_period(p->>'salary_period'),
        public._norm_seniority(p->>'seniority'),
        public._jsonb_to_text_array(p->'technologies'),
        public._jsonb_to_text_array(p->'skills'),
        nullif(btrim(coalesce(p->>'llm_model', '')), ''),
        case when jsonb_typeof(p->'llm_raw') = 'object' then p->'llm_raw' else null end
    )
    on conflict (job_uid) do update set
        external_id     = coalesce(j.external_id, excluded.external_id),
        url             = excluded.url,
        url_canonical   = excluded.url_canonical,
        title           = excluded.title,
        company         = coalesce(excluded.company,         j.company),
        category        = coalesce(excluded.category,        j.category),
        location        = coalesce(excluded.location,        j.location),
        job_type        = coalesce(excluded.job_type,        j.job_type),
        description     = coalesce(excluded.description,     j.description),
        published_at    = coalesce(excluded.published_at,    j.published_at),
        salary_min      = coalesce(excluded.salary_min,      j.salary_min),
        salary_max      = coalesce(excluded.salary_max,      j.salary_max),
        salary_currency = coalesce(excluded.salary_currency, j.salary_currency),
        salary_period   = coalesce(excluded.salary_period,   j.salary_period),
        seniority       = coalesce(excluded.seniority,       j.seniority),
        technologies    = case when cardinality(excluded.technologies) > 0
                               then excluded.technologies else j.technologies end,
        skills          = case when cardinality(excluded.skills) > 0
                               then excluded.skills else j.skills end,
        llm_model       = coalesce(excluded.llm_model,       j.llm_model),
        llm_raw         = coalesce(excluded.llm_raw,         j.llm_raw),
        is_active       = true,
        times_seen      = j.times_seen + 1,
        last_seen_at    = now()
    returning j.id, (xmax = 0) into v_id, v_inserted;

    -- ¿La misma oferta (empresa + título) existe en otra fuente?
    select count(*) into v_dups
    from public.jobs o
    where o.fingerprint = (select fingerprint from public.jobs where id = v_id)
      and o.id <> v_id;

    return jsonb_build_object(
        'action',              case when v_inserted then 'inserted' else 'updated' end,
        'id',                  v_id,
        'job_uid',             v_uid,
        'possible_duplicates', v_dups
    );
end;
$$;

-- upsert_jobs: lote (arreglo JSON). Un registro malo NO tumba al resto.
-- Devuelve: { received, inserted, updated, possible_cross_source_duplicates, errors:[{url,error}] }
create or replace function public.upsert_jobs(p jsonb)
returns jsonb
language plpgsql
security invoker
set search_path = public
as $$
declare
    v_item jsonb;
    v_res  jsonb;
    v_ins  integer := 0;
    v_upd  integer := 0;
    v_dup  integer := 0;
    v_err  jsonb   := '[]'::jsonb;
begin
    if jsonb_typeof(p) is distinct from 'array' then
        raise exception 'upsert_jobs: se esperaba un arreglo JSON de vacantes';
    end if;

    for v_item in select value from jsonb_array_elements(p) loop
        begin
            v_res := public.upsert_job(v_item);
            if v_res->>'action' = 'inserted' then
                v_ins := v_ins + 1;
            else
                v_upd := v_upd + 1;
            end if;
            if (v_res->>'possible_duplicates')::integer > 0 then
                v_dup := v_dup + 1;
            end if;
        exception when others then
            v_err := v_err || jsonb_build_array(
                jsonb_build_object('url', v_item->>'url', 'error', sqlerrm)
            );
        end;
    end loop;

    return jsonb_build_object(
        'received',                         jsonb_array_length(p),
        'inserted',                         v_ins,
        'updated',                          v_upd,
        'possible_cross_source_duplicates', v_dup,
        'errors',                           v_err
    );
end;
$$;

-- Permisos: solo service_role (clave secreta usada por n8n en el servidor)
revoke all on function public.upsert_job(jsonb)  from public, anon, authenticated;
revoke all on function public.upsert_jobs(jsonb) from public, anon, authenticated;
grant execute on function public.upsert_job(jsonb)  to service_role;
grant execute on function public.upsert_jobs(jsonb) to service_role;
