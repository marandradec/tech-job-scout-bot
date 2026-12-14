-- pruebas_anti_duplicados.sql  ->  verifica que NO se guarden ofertas repetidas
-- Si algo falla, el script se detiene con "PRUEBA FALLIDA: ...".
-- Al final limpia sus propios datos (source = 'test').

do $$
declare
    r        jsonb;
    n        integer;
    v_times  integer;
    v_salary numeric;
    v_tech   text[];
begin
    delete from public.jobs where source = 'test';

    -- 1) Primera inserción => 'inserted' -------------------------------
    r := public.upsert_job('{
        "source": "test", "external_id": "T-1",
        "url": "https://example.com/jobs/backend-dev-1?utm_source=a",
        "title": "Backend Developer", "company": "Acme",
        "salary_min": 3000, "salary_max": 4500, "salary_currency": "usd", "salary_period": "monthly",
        "seniority": "Senior", "technologies": ["Python", "PostgreSQL", "python"]
    }'::jsonb);
    if r->>'action' <> 'inserted' then
        raise exception 'PRUEBA FALLIDA 1: se esperaba inserted, llegó %', r;
    end if;

    -- 2) Mismo job_uid (mismo external_id) => 'updated', sigue 1 fila ---
    r := public.upsert_job('{
        "source": "test", "external_id": "T-1",
        "url": "https://example.com/jobs/backend-dev-1",
        "title": "Backend Developer", "company": "Acme"
    }'::jsonb);
    select count(*) into n from public.jobs where source = 'test';
    if r->>'action' <> 'updated' or n <> 1 then
        raise exception 'PRUEBA FALLIDA 2: mismo external_id creó otra fila (filas=%, resp=%)', n, r;
    end if;

    -- 3) Misma URL con otros parámetros y SIN external_id => no duplica -
    r := public.upsert_job('{
        "source": "test",
        "url": "https://www.example.com/jobs/backend-dev-1/?ref=telegram#apply",
        "title": "Backend Developer", "company": "Acme"
    }'::jsonb);
    select count(*) into n from public.jobs where source = 'test';
    if r->>'action' <> 'updated' or n <> 1 then
        raise exception 'PRUEBA FALLIDA 3: la misma URL con query/fragmento creó otra fila (filas=%)', n;
    end if;

    -- 4) Un NULL del LLM no borra datos guardados + contador de vistas --
    select times_seen, salary_min, technologies
      into v_times, v_salary, v_tech
      from public.jobs where source = 'test';
    if v_times <> 3 then
        raise exception 'PRUEBA FALLIDA 4a: times_seen debía ser 3 y es %', v_times;
    end if;
    if v_salary <> 3000 then
        raise exception 'PRUEBA FALLIDA 4b: un salario NULL nuevo borró el salario guardado (%)', v_salary;
    end if;
    if v_tech <> array['postgresql', 'python'] then
        raise exception 'PRUEBA FALLIDA 4c: tecnologías mal normalizadas/deduplicadas: %', v_tech;
    end if;

    -- 5) Datos inválidos del LLM se limpian a NULL (no se inventa) ------
    r := public.upsert_job('{
        "source": "test", "external_id": "T-2",
        "url": "https://example.com/jobs/data-analyst-2",
        "title": "Data Analyst", "company": "Globex",
        "salary_min": "mucho", "salary_currency": "dolares", "salary_period": "cuando se pueda",
        "seniority": "rockstar ninja", "technologies": "no es un arreglo"
    }'::jsonb);
    select count(*) into n from public.jobs
     where external_id = 'T-2' and salary_min is null and salary_currency is null
       and salary_period is null and seniority is null and cardinality(technologies) = 0;
    if n <> 1 then
        raise exception 'PRUEBA FALLIDA 5: los valores inválidos no quedaron en NULL';
    end if;

    -- 6) min > max se corrige (se intercambian)
    perform public.upsert_job('{
        "source": "test", "external_id": "T-3",
        "url": "https://example.com/jobs/devops-3",
        "title": "DevOps", "company": "Initech",
        "salary_min": 5000, "salary_max": 3000, "salary_currency": "USD", "salary_period": "month"
    }'::jsonb);
    select count(*) into n from public.jobs
     where external_id = 'T-3' and salary_min = 3000 and salary_max = 5000;
    if n <> 1 then
        raise exception 'PRUEBA FALLIDA 6: min/max invertidos no se corrigieron';
    end if;

    -- 7) Lote con un registro malo: los demás igual se guardan 
    r := public.upsert_jobs('[
        {"source":"test","external_id":"T-4","url":"https://example.com/jobs/qa-4","title":"QA"},
        {"source":"test","external_id":"T-5","url":"no-es-una-url","title":"Roto"},
        {"source":"test","external_id":"T-1","url":"https://example.com/jobs/backend-dev-1","title":"Backend Developer"}
    ]'::jsonb);
    if (r->>'inserted')::int <> 1 or (r->>'updated')::int <> 1 or jsonb_array_length(r->'errors') <> 1 then
        raise exception 'PRUEBA FALLIDA 7: resumen de lote inesperado: %', r;
    end if;

    -- 8) Misma oferta en otra fuente => se guarda pero se marca como posible duplicado
    r := public.upsert_job('{
        "source": "test", "external_id": "OTRA-1",
        "url": "https://otra-fuente.test/jobs/12345",
        "title": "Backend Developer", "company": "Acme"
    }'::jsonb);
    if (r->>'possible_duplicates')::int < 1 then
        raise exception 'PRUEBA FALLIDA 8: no se detectó la oferta repetida entre fuentes: %', r;
    end if;

    -- 9) Garantía final de la BD: no existe NINGUNA url_canonical repetida
    select count(*) into n from (
        select url_canonical from public.jobs group by url_canonical having count(*) > 1
    ) d;
    if n <> 0 then
        raise exception 'PRUEBA FALLIDA 9: hay % url_canonical repetidas', n;
    end if;

    raise notice 'OK: las 9 pruebas anti-duplicados pasaron.';
end;
$$;

-- Limpieza de los datos de prueba
delete from public.jobs where source = 'test';

-- Chequeo manual extra (debe devolver 0 filas):
--   select job_uid, count(*) from public.jobs group by job_uid having count(*) > 1;
--   select url_canonical, count(*) from public.jobs group by url_canonical having count(*) > 1;
