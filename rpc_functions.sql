-- rpc_functions.sql -> Funciones RPC de consulta, alertas e ingesta enriquecida
-- Ejecutar DESPUÉS de schema.sql y telegram_opcional.sql

CREATE OR REPLACE FUNCTION public.alertas_pendientes(p_limite integer DEFAULT 6)
 RETURNS jsonb
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select coalesce(jsonb_agg(jsonb_build_object('chat_id', u.chat_id, 'vacantes', v.vacantes)), '[]'::jsonb)
  from user_preferences u
  cross join lateral (
    select jsonb_agg(to_jsonb(r) order by r.puntaje desc, r.published_at desc nulls last) as vacantes
    from (
      select j.id, j.title, j.company, j.location, j.work_modality, j.seniority,
             j.technologies, j.salary_min, j.salary_max, j.salary_currency, j.salary_period,
             coalesce(j.application_url, j.url) as link, j.published_at,
             (m.m_tech::int + m.m_sen::int + m.m_kw::int + m.m_sal::int) as puntaje,
             array_remove(array[
               case when m.m_tech then 'tecnología'::text end,
               case when m.m_sen then 'nivel'::text end,
               case when m.m_kw then 'palabra clave'::text end,
               case when m.m_sal then 'salario'::text end], null) as coincidencias
      from jobs j
      cross join lateral (
        select coalesce(u.min_salary is not null and j.salary_max is not null
                 and j.salary_period is not null and j.salary_period <> 'contract'
                 and (j.salary_currency is null or u.salary_currency is null
                      or j.salary_currency = u.salary_currency), false) as comp
      ) c
      cross join lateral (
        select
          coalesce(cardinality(u.technologies) > 0 and exists (
            select 1 from unnest(j.technologies) t
            where lower(t) in (select lower(z) from unnest(u.technologies) z)), false) as m_tech,
          coalesce(cardinality(u.seniority) > 0 and j.seniority = any(u.seniority), false) as m_sen,
          coalesce(cardinality(u.keywords) > 0 and exists (
            select 1 from unnest(u.keywords) k
            where j.title ilike '%'||k||'%' or j.description ilike '%'||k||'%'), false) as m_kw,
          coalesce(c.comp
            and j.salary_max * (case j.salary_period when 'hour' then 2080 when 'day' then 260
                                 when 'week' then 52 when 'month' then 12 else 1 end)
                >= u.min_salary * (case coalesce(u.salary_period,'year') when 'hour' then 2080
                                   when 'day' then 260 when 'week' then 52 when 'month' then 12 else 1 end),
            false) as m_sal
      ) m
      where j.is_active = true
        and not exists (select 1 from notifications_sent n
                        where n.chat_id = u.chat_id and n.job_id = j.id)
        and (m.m_tech::int + m.m_sen::int + m.m_kw::int + m.m_sal::int) >= 1   -- mínimo de criterios
      order by (m.m_tech::int + m.m_sen::int + m.m_kw::int + m.m_sal::int) desc,
               j.published_at desc nulls last
      limit least(coalesce(p_limite, 6), 20)
    ) r
  ) v
  where u.alerts_enabled = true
    and v.vacantes is not null;
$function$;

CREATE OR REPLACE FUNCTION public.buscar_vacantes(p_chat_id bigint, p_filters jsonb DEFAULT NULL::jsonb, p_limit integer DEFAULT 5)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_f jsonb := coalesce(p_filters, '{}'::jsonb);
  v_desde_prefs boolean := false;
  v_kw text[]; v_tech text[]; v_sen text[];
  v_min numeric; v_cur text; v_per text; v_mod text;
  v_min_anual numeric;
  v_n_criterios int;
  v_min_coinc constant int := 1;   -- mínimo de criterios que debe cumplir una vacante
  v_result jsonb;
  v_factor constant jsonb := '{"hour":2080,"day":260,"week":52,"month":12,"year":1}';
begin
  if v_f = '{}'::jsonb then
    select to_jsonb(up) into v_f from user_preferences up where up.chat_id = p_chat_id;
    v_f := coalesce(v_f, '{}'::jsonb);
    v_desde_prefs := true;
  end if;

  v_kw   := array(select lower(x) from jsonb_array_elements_text(coalesce(v_f->'keywords','[]')) x);
  v_tech := array(select lower(x) from jsonb_array_elements_text(coalesce(v_f->'technologies','[]')) x);
  v_sen  := array(select lower(x) from jsonb_array_elements_text(coalesce(v_f->'seniority','[]')) x);
  v_min  := nullif(v_f->>'min_salary','')::numeric;
  v_cur  := upper(nullif(v_f->>'salary_currency',''));
  v_per  := lower(nullif(v_f->>'salary_period',''));
  v_mod  := lower(nullif(v_f->>'work_modality',''));
  v_min_anual := v_min * (v_factor->>coalesce(v_per,'year'))::numeric;
  v_n_criterios := (cardinality(v_tech) > 0)::int + (cardinality(v_sen) > 0)::int
                 + (cardinality(v_kw) > 0)::int + (v_min is not null)::int;

  select coalesce(jsonb_agg(to_jsonb(r)), '[]'::jsonb) into v_result
  from (
    select j.id, j.title, j.company, j.location, j.work_modality, j.seniority,
           j.technologies, j.salary_min, j.salary_max, j.salary_currency, j.salary_period,
           coalesce(j.application_url, j.url) as link, j.published_at,
           (m.m_tech::int + m.m_sen::int + m.m_kw::int + m.m_sal::int) as puntaje,
           array_remove(array[
             case when m.m_tech then 'tecnología'::text end,
             case when m.m_sen then 'nivel'::text end,
             case when m.m_kw then 'palabra clave'::text end,
             case when m.m_sal then 'salario'::text end], null) as coincidencias
    from jobs j
    cross join lateral (
      select coalesce(v_min is not null and j.salary_max is not null
               and j.salary_period is not null and j.salary_period <> 'contract'
               and (j.salary_currency is null or v_cur is null or j.salary_currency = v_cur), false) as comp
    ) c
    cross join lateral (
      select
        coalesce(cardinality(v_tech) > 0 and exists (
          select 1 from unnest(j.technologies) t where lower(t) = any(v_tech)), false) as m_tech,
        coalesce(cardinality(v_sen) > 0 and j.seniority = any(v_sen), false) as m_sen,
        coalesce(cardinality(v_kw) > 0 and exists (
          select 1 from unnest(v_kw) k
          where j.title ilike '%'||k||'%' or j.description ilike '%'||k||'%'), false) as m_kw,
        coalesce(c.comp and j.salary_max * (v_factor->>j.salary_period)::numeric >= v_min_anual, false) as m_sal
    ) m
    where j.is_active = true
      and (v_mod is null or j.work_modality = v_mod)
      and (case when v_desde_prefs
             then (v_n_criterios = 0
                   or (m.m_tech::int + m.m_sen::int + m.m_kw::int + m.m_sal::int) >= v_min_coinc)
             else ((cardinality(v_tech) = 0 or m.m_tech)
                   and (cardinality(v_sen) = 0 or m.m_sen)
                   and (cardinality(v_kw) = 0 or m.m_kw)
                   and (v_min is null or m.m_sal))
           end)
    order by (m.m_tech::int + m.m_sen::int + m.m_kw::int + m.m_sal::int) desc,
             j.published_at desc nulls last
    limit least(coalesce(p_limit, 5), 20)
  ) r;

  return v_result;
end $function$;

CREATE OR REPLACE FUNCTION public.upsert_job_enriched(p_job jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_id          uuid;
  v_uid         text;
  v_source      text;
  v_url         text;
  v_canon       text;
  v_title       text;
  v_company     text;
  v_fp          text;
  v_tech        text[];
  v_skills      text[];
  v_tags        text[];
BEGIN
  IF p_job IS NULL OR jsonb_typeof(p_job) <> 'object' THEN
    RAISE EXCEPTION 'upsert_job_enriched: se esperaba un objeto JSON con la vacante';
  END IF;

  -- Campos obligatorios (con mensaje claro si faltan)
  v_uid     := nullif(p_job->>'vacancy_key', '');
  v_source  := lower(nullif(p_job->>'source', ''));
  v_url     := nullif(p_job->>'url', '');
  v_canon   := nullif(p_job->>'url_canonical', '');
  v_title   := nullif(p_job->>'title', '');
  v_company := nullif(p_job->>'company', '');

  IF v_uid    IS NULL THEN RAISE EXCEPTION 'upsert_job_enriched: falta vacancy_key';    END IF;
  IF v_source IS NULL THEN RAISE EXCEPTION 'upsert_job_enriched: falta source (%)', v_uid;        END IF;
  IF v_url    IS NULL THEN RAISE EXCEPTION 'upsert_job_enriched: falta url (%)', v_uid;           END IF;
  IF v_canon  IS NULL THEN RAISE EXCEPTION 'upsert_job_enriched: falta url_canonical (%)', v_uid; END IF;
  IF v_title  IS NULL THEN RAISE EXCEPTION 'upsert_job_enriched: falta title (%)', v_uid;         END IF;

  -- Misma fórmula que la columna fingerprint de la tabla
  v_fp := md5(lower(coalesce(v_company, '')) || '|' || lower(v_title));

  -- Listas: si vienen null o no son listas, quedan vacías
  v_tech   := CASE WHEN jsonb_typeof(p_job->'technologies') = 'array'
                   THEN ARRAY(SELECT jsonb_array_elements_text(p_job->'technologies')) ELSE '{}'::text[] END;
  v_skills := CASE WHEN jsonb_typeof(p_job->'skills') = 'array'
                   THEN ARRAY(SELECT jsonb_array_elements_text(p_job->'skills')) ELSE '{}'::text[] END;
  v_tags   := CASE WHEN jsonb_typeof(p_job->'tags') = 'array'
                   THEN ARRAY(SELECT jsonb_array_elements_text(p_job->'tags')) ELSE '{}'::text[] END;

  -- 1) ¿Ya existe esta misma vacante (mismo ID o misma URL)? -> actualizar
  SELECT id INTO v_id
  FROM public.jobs
  WHERE job_uid = v_uid OR url_canonical = v_canon
  LIMIT 1;

  IF v_id IS NOT NULL THEN
    BEGIN
      UPDATE public.jobs SET
        external_id     = nullif(p_job->>'source_id', ''),
        url             = v_url,
        title           = v_title,
        company         = v_company,
        category        = nullif(p_job->>'category', ''),
        location        = nullif(p_job->>'location', ''),
        job_type        = nullif(p_job->>'employment_type', ''),
        description     = p_job->>'description',
        published_at    = nullif(p_job->>'published_at', '')::timestamptz,
        salary_min      = nullif(p_job->>'salary_min', '')::numeric,
        salary_max      = nullif(p_job->>'salary_max', '')::numeric,
        salary_currency = nullif(p_job->>'salary_currency', ''),
        salary_period   = nullif(p_job->>'salary_period', ''),
        salary_raw      = nullif(p_job->>'salary', ''),
        seniority       = nullif(p_job->>'seniority', ''),
        work_modality   = nullif(p_job->>'work_modality', ''),
        technologies    = v_tech,
        skills          = v_skills,
        tags            = v_tags,
        application_url = nullif(p_job->>'application_url', ''),
        llm_model       = nullif(p_job->>'llm_model', ''),
        llm_raw         = p_job->'llm_raw',
        is_active       = true,
        times_seen      = times_seen + 1,
        last_seen_at    = now(),
        updated_at      = now()
      WHERE id = v_id;

      RETURN jsonb_build_object('status', 'updated', 'id', v_id);
    EXCEPTION WHEN unique_violation THEN
      -- El título/empresa actualizado coincide con otra vacante: se deja la existente como está.
      RETURN jsonb_build_object('status', 'duplicate_skipped', 'id', v_id);
    END;
  END IF;

  -- 2) Vacante nueva -> insertar; si choca con otra por fingerprint, se descarta sin error
  BEGIN
    INSERT INTO public.jobs (
      job_uid, source, external_id, url, url_canonical, title, company, category,
      location, job_type, description, published_at, salary_min, salary_max,
      salary_currency, salary_period, salary_raw, seniority, work_modality,
      technologies, skills, tags, application_url, llm_model, llm_raw
    ) VALUES (
      v_uid, v_source, nullif(p_job->>'source_id', ''), v_url, v_canon, v_title, v_company,
      nullif(p_job->>'category', ''), nullif(p_job->>'location', ''),
      nullif(p_job->>'employment_type', ''), p_job->>'description',
      nullif(p_job->>'published_at', '')::timestamptz,
      nullif(p_job->>'salary_min', '')::numeric, nullif(p_job->>'salary_max', '')::numeric,
      nullif(p_job->>'salary_currency', ''), nullif(p_job->>'salary_period', ''),
      nullif(p_job->>'salary', ''), nullif(p_job->>'seniority', ''),
      nullif(p_job->>'work_modality', ''),
      v_tech, v_skills, v_tags, nullif(p_job->>'application_url', ''),
      nullif(p_job->>'llm_model', ''), p_job->'llm_raw'
    )
    RETURNING id INTO v_id;

    RETURN jsonb_build_object('status', 'inserted', 'id', v_id);
  EXCEPTION WHEN unique_violation THEN
    SELECT id INTO v_id
    FROM public.jobs
    WHERE fingerprint = v_fp OR job_uid = v_uid OR url_canonical = v_canon
    LIMIT 1;

    RETURN jsonb_build_object('status', 'duplicate_skipped', 'id', v_id);
  END;
END;
$function$;

-- Permisos: solo service_role (n8n) puede ejecutar estas RPC
REVOKE EXECUTE ON FUNCTION public.alertas_pendientes(integer) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.buscar_vacantes(bigint, jsonb, integer) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.upsert_job_enriched(jsonb) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.alertas_pendientes(integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.buscar_vacantes(bigint, jsonb, integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.upsert_job_enriched(jsonb) TO service_role;