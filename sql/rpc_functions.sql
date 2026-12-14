-- rpc_functions.sql -> las 9 funciones RPC que usan los workflows de n8n
-- Orden de ejecución: schema.sql -> telegram_opcional.sql -> bot_state.sql -> rpc_functions.sql
-- Es idempotente (CREATE OR REPLACE): se puede volver a correr sin problema.
--
--   Ingesta ... upsert_job_enriched
--   Consulta .. buscar_vacantes, alertas_pendientes
--   Bot ....... get_telegram_offset, set_telegram_offset, registrar_usuario,
--               obtener_preferencias, guardar_preferencias, marcar_enviadas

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
  v_id        uuid;
  v_uid       text;
  v_source    text;
  v_url       text;
  v_canon     text;
  v_title     text;
  v_company   text;
  v_fp        text;
  v_tech      text[];
  v_skills    text[];
  v_tags      text[];
  v_min       numeric;
  v_max       numeric;
  v_tmp       numeric;
  v_currency  text;
  v_period    text;
  v_sen       text;
  v_modality  text;
  v_published timestamptz;
BEGIN
  IF p_job IS NULL OR jsonb_typeof(p_job) <> 'object' THEN
    RAISE EXCEPTION 'upsert_job_enriched: se esperaba un objeto JSON con la vacante';
  END IF;

  -- Campos obligatorios (con mensaje claro si faltan)
  v_uid     := nullif(p_job->>'vacancy_key', '');
  v_source  := lower(nullif(p_job->>'source', ''));
  v_url     := nullif(p_job->>'url', '');
  v_canon   := nullif(p_job->>'url_canonical', '');
  v_title   := nullif(btrim(p_job->>'title'), '');
  v_company := nullif(btrim(p_job->>'company'), '');

  IF v_uid    IS NULL THEN RAISE EXCEPTION 'upsert_job_enriched: falta vacancy_key';           END IF;
  IF v_source IS NULL THEN RAISE EXCEPTION 'upsert_job_enriched: falta source (%)', v_uid;        END IF;
  IF v_url    IS NULL THEN RAISE EXCEPTION 'upsert_job_enriched: falta url (%)', v_uid;           END IF;
  IF v_canon  IS NULL THEN RAISE EXCEPTION 'upsert_job_enriched: falta url_canonical (%)', v_uid; END IF;
  IF v_title  IS NULL THEN RAISE EXCEPTION 'upsert_job_enriched: falta title (%)', v_uid;         END IF;

  -- Misma fórmula que la columna fingerprint de la tabla
  v_fp := md5(lower(coalesce(v_company, '')) || '|' || lower(v_title));

  -- Normalización: lo inválido queda en NULL (no se inventa nada)
  v_min := CASE WHEN (p_job->>'salary_min') ~ '^\s*[0-9]+(\.[0-9]+)?\s*$'
                THEN btrim(p_job->>'salary_min')::numeric END;
  v_max := CASE WHEN (p_job->>'salary_max') ~ '^\s*[0-9]+(\.[0-9]+)?\s*$'
                THEN btrim(p_job->>'salary_max')::numeric END;
  IF v_min IS NOT NULL AND v_max IS NOT NULL AND v_min > v_max THEN
    v_tmp := v_min; v_min := v_max; v_max := v_tmp;
  END IF;

  v_currency := upper(btrim(coalesce(p_job->>'salary_currency', '')));
  IF v_currency !~ '^[A-Z]{3}$' THEN v_currency := NULL; END IF;

  v_period := lower(btrim(coalesce(p_job->>'salary_period', '')));
  IF v_period NOT IN ('hour','day','week','month','year','contract') THEN v_period := NULL; END IF;

  v_sen := lower(btrim(coalesce(p_job->>'seniority', '')));
  IF v_sen NOT IN ('internship','junior','mid','senior','lead','executive') THEN v_sen := NULL; END IF;

  v_modality := lower(btrim(coalesce(p_job->>'work_modality', '')));
  IF v_modality NOT IN ('remote','hybrid','onsite') THEN v_modality := NULL; END IF;

  BEGIN
    v_published := nullif(btrim(coalesce(p_job->>'published_at', '')), '')::timestamptz;
  EXCEPTION WHEN others THEN
    v_published := NULL;
  END;

  -- Listas: minúsculas, sin vacíos ni repetidos; si no son listas quedan vacías
  v_tech := ARRAY(SELECT DISTINCT lower(btrim(x))
                  FROM jsonb_array_elements_text(
                         CASE WHEN jsonb_typeof(p_job->'technologies') = 'array'
                              THEN p_job->'technologies' ELSE '[]'::jsonb END) AS t(x)
                  WHERE btrim(x) <> '');
  v_skills := ARRAY(SELECT DISTINCT lower(btrim(x))
                    FROM jsonb_array_elements_text(
                           CASE WHEN jsonb_typeof(p_job->'skills') = 'array'
                                THEN p_job->'skills' ELSE '[]'::jsonb END) AS t(x)
                    WHERE btrim(x) <> '');
  v_tags := ARRAY(SELECT DISTINCT lower(btrim(x))
                  FROM jsonb_array_elements_text(
                         CASE WHEN jsonb_typeof(p_job->'tags') = 'array'
                              THEN p_job->'tags' ELSE '[]'::jsonb END) AS t(x)
                  WHERE btrim(x) <> '');

  -- 1) ¿Ya existe esta misma vacante (mismo ID o misma URL)? -> actualizar
  SELECT id INTO v_id
  FROM public.jobs
  WHERE job_uid = v_uid OR url_canonical = v_canon
  LIMIT 1;

  IF v_id IS NOT NULL THEN
    BEGIN
      -- Un valor nuevo NULL/vacío NUNCA borra un dato que ya estaba guardado
      UPDATE public.jobs SET
        external_id     = coalesce(nullif(p_job->>'source_id', ''), external_id),
        url             = v_url,
        title           = v_title,
        company         = coalesce(v_company, company),
        category        = coalesce(nullif(p_job->>'category', ''), category),
        location        = coalesce(nullif(p_job->>'location', ''), location),
        job_type        = coalesce(nullif(p_job->>'employment_type', ''), job_type),
        description     = coalesce(nullif(p_job->>'description', ''), description),
        published_at    = coalesce(v_published, published_at),
        salary_min      = coalesce(v_min, salary_min),
        salary_max      = coalesce(v_max, salary_max),
        salary_currency = coalesce(v_currency, salary_currency),
        salary_period   = coalesce(v_period, salary_period),
        salary_raw      = coalesce(nullif(p_job->>'salary', ''), salary_raw),
        seniority       = coalesce(v_sen, seniority),
        work_modality   = coalesce(v_modality, work_modality),
        technologies    = CASE WHEN cardinality(v_tech)   > 0 THEN v_tech   ELSE technologies END,
        skills          = CASE WHEN cardinality(v_skills) > 0 THEN v_skills ELSE skills END,
        tags            = CASE WHEN cardinality(v_tags)   > 0 THEN v_tags   ELSE tags END,
        application_url = coalesce(nullif(p_job->>'application_url', ''), application_url),
        llm_model       = coalesce(nullif(p_job->>'llm_model', ''), llm_model),
        llm_raw         = coalesce(CASE WHEN jsonb_typeof(p_job->'llm_raw') = 'object'
                                        THEN p_job->'llm_raw' END, llm_raw),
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

  -- 2) Vacante nueva -> insertar; si choca con otra, se descarta sin error
  BEGIN
    INSERT INTO public.jobs (
      job_uid, source, external_id, url, url_canonical, title, company, category,
      location, job_type, description, published_at, salary_min, salary_max,
      salary_currency, salary_period, salary_raw, seniority, work_modality,
      technologies, skills, tags, application_url, llm_model, llm_raw
    ) VALUES (
      v_uid, v_source, nullif(p_job->>'source_id', ''), v_url, v_canon, v_title, v_company,
      nullif(p_job->>'category', ''), nullif(p_job->>'location', ''),
      nullif(p_job->>'employment_type', ''), nullif(p_job->>'description', ''),
      v_published, v_min, v_max,
      v_currency, v_period, nullif(p_job->>'salary', ''), v_sen, v_modality,
      v_tech, v_skills, v_tags, nullif(p_job->>'application_url', ''),
      nullif(p_job->>'llm_model', ''),
      CASE WHEN jsonb_typeof(p_job->'llm_raw') = 'object' THEN p_job->'llm_raw' END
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

-- ============================================================
-- Funciones del bot de Telegram
-- ============================================================

CREATE OR REPLACE FUNCTION public.get_telegram_offset()
 RETURNS bigint
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT telegram_offset FROM public.bot_state WHERE id = 1;
$function$;

CREATE OR REPLACE FUNCTION public.set_telegram_offset(p_offset bigint)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_offset bigint;
BEGIN
  UPDATE public.bot_state
     SET telegram_offset = GREATEST(telegram_offset, p_offset),
         updated_at = now()
   WHERE id = 1
  RETURNING telegram_offset INTO v_offset;
  RETURN v_offset;
END;
$function$;

CREATE OR REPLACE FUNCTION public.registrar_usuario(p_chat_id bigint, p_username text, p_first_name text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  insert into telegram_users (chat_id, username, first_name)
  values (p_chat_id, p_username, p_first_name)
  on conflict (chat_id) do update
    set username = excluded.username,
        first_name = excluded.first_name,
        last_seen_at = now();
  return jsonb_build_object('status', 'ok');
end $function$;

CREATE OR REPLACE FUNCTION public.obtener_preferencias(p_chat_id bigint)
 RETURNS jsonb
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select to_jsonb(up) - 'updated_at' from user_preferences up where up.chat_id = p_chat_id;
$function$;

CREATE OR REPLACE FUNCTION public.guardar_preferencias(p_chat_id bigint, p_prefs jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_kw text[]; v_tech text[]; v_sen text[];
begin
  insert into telegram_users (chat_id) values (p_chat_id) on conflict do nothing;

  if p_prefs ? 'keywords' then
    v_kw := array(select trim(x) from jsonb_array_elements_text(p_prefs->'keywords') x where trim(x) <> '');
  end if;
  if p_prefs ? 'technologies' then
    v_tech := array(select trim(x) from jsonb_array_elements_text(p_prefs->'technologies') x where trim(x) <> '');
  end if;
  if p_prefs ? 'seniority' then
    v_sen := array(select distinct lower(trim(x))
                   from jsonb_array_elements_text(p_prefs->'seniority') x
                   where lower(trim(x)) in ('internship','junior','mid','senior','lead','executive'));
  end if;

  insert into user_preferences as up
    (chat_id, keywords, technologies, seniority, min_salary,
     salary_currency, salary_period, alerts_enabled)
  values (
    p_chat_id,
    coalesce(v_kw,   '{}'::text[]),
    coalesce(v_tech, '{}'::text[]),
    coalesce(v_sen,  '{}'::text[]),
    nullif(p_prefs->>'min_salary','')::numeric,
    upper(nullif(p_prefs->>'salary_currency','')),
    lower(nullif(p_prefs->>'salary_period','')),
    coalesce((p_prefs->>'alerts_enabled')::boolean, true)
  )
  on conflict (chat_id) do update set
    keywords        = case when p_prefs ? 'keywords'        then excluded.keywords        else up.keywords end,
    technologies    = case when p_prefs ? 'technologies'    then excluded.technologies    else up.technologies end,
    seniority       = case when p_prefs ? 'seniority'       then excluded.seniority       else up.seniority end,
    min_salary      = case when p_prefs ? 'min_salary'      then excluded.min_salary      else up.min_salary end,
    salary_currency = case when p_prefs ? 'salary_currency' then excluded.salary_currency else up.salary_currency end,
    salary_period   = case when p_prefs ? 'salary_period'   then excluded.salary_period   else up.salary_period end,
    alerts_enabled  = case when p_prefs ? 'alerts_enabled'  then excluded.alerts_enabled  else up.alerts_enabled end;

  return obtener_preferencias(p_chat_id);
end $function$;

CREATE OR REPLACE FUNCTION public.marcar_enviadas(p_chat_id bigint, p_job_ids uuid[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_n int;
begin
  insert into notifications_sent (chat_id, job_id, sent_at)
  select p_chat_id, j, now() from unnest(p_job_ids) j
  on conflict do nothing;
  get diagnostics v_n = row_count;
  return jsonb_build_object('marked', v_n);
end $function$;

-- ============================================================
-- Permisos: solo service_role (la clave que usa n8n) puede ejecutarlas.
-- Importante: las funciones SECURITY DEFINER son ejecutables por PUBLIC por
-- defecto, así que sin esto cualquiera con la clave anon podría llamarlas.
-- ============================================================
REVOKE EXECUTE ON FUNCTION public.alertas_pendientes(integer)              FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.buscar_vacantes(bigint, jsonb, integer)  FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.upsert_job_enriched(jsonb)               FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.get_telegram_offset()                    FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.set_telegram_offset(bigint)              FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.registrar_usuario(bigint, text, text)    FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.obtener_preferencias(bigint)             FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.guardar_preferencias(bigint, jsonb)      FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.marcar_enviadas(bigint, uuid[])          FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.alertas_pendientes(integer)               TO service_role;
GRANT EXECUTE ON FUNCTION public.buscar_vacantes(bigint, jsonb, integer)   TO service_role;
GRANT EXECUTE ON FUNCTION public.upsert_job_enriched(jsonb)                TO service_role;
GRANT EXECUTE ON FUNCTION public.get_telegram_offset()                     TO service_role;
GRANT EXECUTE ON FUNCTION public.set_telegram_offset(bigint)               TO service_role;
GRANT EXECUTE ON FUNCTION public.registrar_usuario(bigint, text, text)     TO service_role;
GRANT EXECUTE ON FUNCTION public.obtener_preferencias(bigint)              TO service_role;
GRANT EXECUTE ON FUNCTION public.guardar_preferencias(bigint, jsonb)       TO service_role;
GRANT EXECUTE ON FUNCTION public.marcar_enviadas(bigint, uuid[])           TO service_role;