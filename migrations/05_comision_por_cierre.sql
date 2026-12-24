-- =============================================================================
-- 05 · Comisión fija por cierre + 0% real + Wallet correcto + validar movimientos
-- (2026-12-24)
-- =============================================================================
-- QUÉ HACE
--   A) Tabla banca.cierre_recolector: una "foto" por cierre y recolector
--      (vendido, % aplicado, comisión, premios). El Wallet lee de aquí, así un
--      cambio de % aplica SOLO hacia adelante y el pasado queda como se cobró.
--   B) Trigger: si se borra un resultado (Revertir cierre), se borra su foto.
--   C) cerrar_sesion: 0% ahora es 0% (antes 0 → 15%). NULL sigue siendo 15%.
--      Además guarda la foto por recolector y la comisión total sale de ella.
--   D) cerrar_sesion_preview: misma regla; si hay foto, compara contra la foto.
--   E) historial_recolector (lo usa la pantalla del recolector): el JOIN con
--      resultados ahora filtra por BANCA y los premios por SESIÓN. Misma firma
--      y mismas columnas → la app no cambia.
--   F) registrar_movimiento_recolector: solo recolectores de TU banca, tipo
--      'entrega'/'recarga' y monto > 0.
--   G) Backfill: crea las fotos de los cierres pasados con el % vigente en ese
--      momento (según comision_historial) y la regla vieja (0 → 15%), que es lo
--      que realmente se cobró. Si un cierre tuvo un solo recolector se usa la
--      comisión exacta guardada en resultados.
--
-- NO TOCA: jugadas, resultados, fondo, clientes, ganancias_recolector.
--
-- CÓMO CORRER
--   1) Antes: correr consultas/diagnostico_comisiones.sql y guardar la salida.
--   2) Pegar ESTE archivo completo en Supabase → SQL Editor → Run.
--      Todo va dentro de BEGIN/COMMIT: si algo falla no queda nada a medias.
--   3) Correr las VERIFICACIONES del final (solo lectura).
--   4) Recién después publicar el frontend que lee banca.cierre_recolector.
-- =============================================================================

BEGIN;

-- -----------------------------------------------------------------------------
-- A) Tabla de fotos por cierre y recolector
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS banca.cierre_recolector (
  banquero_id   uuid        NOT NULL,
  fecha         text        NOT NULL,
  sesion        text        NOT NULL,
  recolector_id uuid        NOT NULL,
  n_jugadas     integer     NOT NULL DEFAULT 0,
  vendido       numeric     NOT NULL DEFAULT 0,
  comision_pct  numeric     NOT NULL,
  comision      numeric     NOT NULL DEFAULT 0,
  premios       numeric     NOT NULL DEFAULT 0,
  origen        text        NOT NULL DEFAULT 'cierre',   -- 'cierre' | 'backfill'
  created_at    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (banquero_id, fecha, sesion, recolector_id)
);
CREATE INDEX IF NOT EXISTS cierre_recolector_rec_idx ON banca.cierre_recolector (recolector_id);

ALTER TABLE banca.cierre_recolector ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS banquero_ve_sus_cierres_rec ON banca.cierre_recolector;
-- Solo lectura para el banquero dueño. Escribe únicamente cerrar_sesion (SECURITY DEFINER).
CREATE POLICY banquero_ve_sus_cierres_rec ON banca.cierre_recolector
  FOR SELECT TO authenticated USING (banquero_id = auth.uid());
REVOKE ALL ON banca.cierre_recolector FROM anon;
REVOKE ALL ON banca.cierre_recolector FROM authenticated;
GRANT SELECT ON banca.cierre_recolector TO authenticated;

-- -----------------------------------------------------------------------------
-- B) Revertir cierre (borra resultados) → borrar sus fotos
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION banca._borrar_cierre_recolector()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'banca', 'public'
AS $function$
BEGIN
  DELETE FROM banca.cierre_recolector c
   WHERE c.banquero_id = OLD.banquero_id
     AND c.fecha  = OLD.fecha::text
     AND c.sesion = COALESCE(OLD.sesion, 'dia');
  RETURN OLD;
END $function$;

DROP TRIGGER IF EXISTS trg_borrar_cierre_recolector ON public.resultados;
CREATE TRIGGER trg_borrar_cierre_recolector
  AFTER DELETE ON public.resultados
  FOR EACH ROW EXECUTE FUNCTION banca._borrar_cierre_recolector();

-- -----------------------------------------------------------------------------
-- C) cerrar_sesion (copia de 01_anti_postresultado.sql + cambios marcados [05])
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION banca.cerrar_sesion(p_fecha text, p_sesion text, p_numero text, p_incluir_legacy boolean DEFAULT true)
 RETURNS TABLE(n_jugadas integer, pick text, rec numeric, prem numeric, com numeric, ganb numeric)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'banca'
AS $function$
  DECLARE
    v_bid uuid; v_num text; v_pick text;
    v_rec numeric; v_prem numeric; v_com numeric; v_ganb numeric;
    v_ids bigint[]; v_n int;
    v_base numeric; v_acum numeric; v_gan numeric; v_aju numeric; v_fondo numeric;
    v_hoy text;
  BEGIN
    v_bid := auth.uid();
    IF v_bid IS NULL THEN RAISE EXCEPTION 'No autenticado'; END IF;

    -- GUARDA ANTI RE-CIERRE (server-side, 2026-05-30)
    IF EXISTS (
      SELECT 1 FROM public.resultados r
       WHERE r.banquero_id = v_bid
         AND r.fecha::text  = p_fecha
         AND r.sesion       = p_sesion
    ) THEN
      RAISE EXCEPTION
        'SESION_YA_CERRADA: ya existe resultado para % %. Reverti el cierre antes de re-cerrar.',
        p_fecha, p_sesion
        USING ERRCODE = 'unique_violation';
    END IF;

    v_num  := lpad((NULLIF(regexp_replace(p_numero,'[^0-9]','','g'),''))::int::text, 3, '0');
    v_pick := substr(v_num, 2, 2);

    SELECT array_agg(j.id) INTO v_ids
    FROM public.jugadas j
    WHERE j.dia_cierre IS NULL AND j.fecha::text = p_fecha
      AND j.sesion = p_sesion AND j.banquero_id = v_bid;

    IF (v_ids IS NULL OR array_length(v_ids,1) IS NULL) AND p_incluir_legacy THEN
      SELECT array_agg(j.id) INTO v_ids
      FROM public.jugadas j
      WHERE j.dia_cierre IS NULL AND j.fecha::text = p_fecha AND j.banquero_id = v_bid;
    END IF;

    v_n := COALESCE(array_length(v_ids,1), 0);

    SELECT round(COALESCE(sum(j.monto::numeric),0),2)
      INTO v_rec
    FROM public.jugadas j WHERE j.id = ANY(v_ids);

    SELECT round(COALESCE(sum(j.monto::numeric * 80),0),2)
      INTO v_prem
    FROM public.jugadas j WHERE j.id = ANY(v_ids) AND j.pick = v_pick;

    -- [05] Foto por recolector con el % vigente AHORA. 0% = 0%; solo NULL → 15%.
    DELETE FROM banca.cierre_recolector c
     WHERE c.banquero_id = v_bid AND c.fecha = p_fecha AND c.sesion = p_sesion;
    INSERT INTO banca.cierre_recolector
           (banquero_id, fecha, sesion, recolector_id, n_jugadas, vendido, comision_pct, comision, premios, origen)
    SELECT v_bid, p_fecha, p_sesion, j.recolector_id,
           count(*)::int,
           round(sum(j.monto::numeric),2),
           COALESCE(rc.comision,15),
           round(sum(j.monto::numeric) * COALESCE(rc.comision,15) / 100.0, 2),
           round(COALESCE(sum(CASE WHEN j.pick = v_pick THEN j.monto::numeric * 80 ELSE 0 END),0),2),
           'cierre'
      FROM public.jugadas j
      LEFT JOIN banca.recolectores rc ON rc.id = j.recolector_id
     WHERE j.id = ANY(v_ids) AND j.recolector_id IS NOT NULL
     GROUP BY j.recolector_id, rc.comision;

    -- [05] La comisión total = suma de las fotos (cuadra exacto con el detalle)
    SELECT round(COALESCE(sum(c.comision),0),2) INTO v_com
      FROM banca.cierre_recolector c
     WHERE c.banquero_id = v_bid AND c.fecha = p_fecha AND c.sesion = p_sesion;
    v_com  := COALESCE(v_com,0);
    v_ganb := round(v_rec - v_com - v_prem, 2);

    IF v_n > 0 THEN
      UPDATE public.jugadas SET dia_cierre = p_fecha WHERE id = ANY(v_ids);
    END IF;

    INSERT INTO public.resultados (fecha,sesion,numero,pick,ts,total_rec,total_premios,comision_rec,ganancia_banquero,banquero_id)
    VALUES (p_fecha,p_sesion,v_num,v_pick,now(),v_rec,v_prem,v_com,v_ganb,v_bid)
    ON CONFLICT (fecha,sesion,banquero_id)
    DO UPDATE SET numero=excluded.numero, pick=excluded.pick, ts=excluded.ts,
                  total_rec=excluded.total_rec, total_premios=excluded.total_premios,
                  comision_rec=excluded.comision_rec, ganancia_banquero=excluded.ganancia_banquero;

    v_hoy := (now() AT TIME ZONE 'America/New_York')::date::text;
    INSERT INTO public.ganancias_recolector (fecha,total_rec,comision,nota,tipo,banquero_id)
    VALUES (p_fecha, v_rec, v_com,
            'Comisión cierre '||p_sesion||' · Pick '||v_pick||' · '||v_num
              || CASE WHEN p_fecha <> v_hoy THEN ' · Día '||p_fecha ELSE '' END,
            'cierre_diario', v_bid);

    v_base := COALESCE((SELECT NULLIF(ultimo,'')::numeric FROM public.clientes WHERE nombre='__FONDO_BASE__' AND banquero_id=v_bid LIMIT 1),0);
    v_acum := COALESCE((SELECT NULLIF(ultimo,'')::numeric FROM public.clientes WHERE nombre='__FONDO_ACUM__' AND banquero_id=v_bid LIMIT 1),0);
    v_gan  := round(COALESCE((SELECT sum(ganancia_banquero) FROM public.resultados WHERE banquero_id=v_bid),0),2);
    v_aju  := round(COALESCE((SELECT sum(monto) FROM public.fondo_movimientos WHERE banquero_id=v_bid),0),2);
    v_fondo := round(v_base + v_acum + v_gan + v_aju, 2);
    INSERT INTO public.clientes (nombre,ultimo,banquero_id)
    VALUES ('__FONDO__', v_fondo::text, v_bid)
    ON CONFLICT (nombre,banquero_id) DO UPDATE SET ultimo=excluded.ultimo;

    RETURN QUERY SELECT v_n, v_pick, v_rec, v_prem, v_com, v_ganb;
  END $function$;

-- -----------------------------------------------------------------------------
-- D) cerrar_sesion_preview: misma regla; si existe foto del cierre, usarla
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION banca.cerrar_sesion_preview(p_fecha text, p_sesion text, p_banquero_id uuid)
 RETURNS TABLE(n_jugadas integer, pick text, rec_calc numeric, prem_calc numeric, com_calc numeric, ganb_calc numeric, rec_guardado numeric, prem_guardado numeric, com_guardado numeric, ganb_guardado numeric)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'banca'
AS $function$
  DECLARE v_pick text; v_rec numeric; v_prem numeric; v_com numeric; v_ganb numeric; r_res record;
  BEGIN
    SELECT res.pick, res.numero, res.total_rec, res.total_premios, res.comision_rec, res.ganancia_banquero
      INTO r_res
    FROM public.resultados res
    WHERE res.fecha::text = p_fecha AND res.sesion = p_sesion AND res.banquero_id = p_banquero_id
    LIMIT 1;
    IF NOT FOUND THEN RETURN; END IF;

    v_pick := COALESCE(r_res.pick, substr(lpad(r_res.numero::text,3,'0'),2,2));

    SELECT round(COALESCE(sum(j.monto::numeric),0),2)
      INTO v_rec
    FROM public.jugadas j
    WHERE j.dia_cierre::text = p_fecha AND j.sesion = p_sesion AND j.banquero_id = p_banquero_id;

    SELECT round(COALESCE(sum(j.monto::numeric * 80),0),2)
      INTO v_prem
    FROM public.jugadas j
    WHERE j.dia_cierre::text = p_fecha AND j.sesion = p_sesion AND j.banquero_id = p_banquero_id
      AND j.pick = v_pick;

    -- [05] Si el cierre tiene foto, la comisión es la de la foto (la que se cobró)
    IF EXISTS (SELECT 1 FROM banca.cierre_recolector c
                WHERE c.banquero_id = p_banquero_id AND c.fecha = p_fecha AND c.sesion = p_sesion) THEN
      SELECT round(COALESCE(sum(c.comision),0),2) INTO v_com
        FROM banca.cierre_recolector c
       WHERE c.banquero_id = p_banquero_id AND c.fecha = p_fecha AND c.sesion = p_sesion;
    ELSIF v_rec > 0 THEN
      SELECT round(COALESCE(sum( j.monto::numeric * (COALESCE(rc.comision,15) / 100.0) ),0),2)
        INTO v_com
      FROM public.jugadas j
      LEFT JOIN banca.recolectores rc ON rc.id = j.recolector_id
      WHERE j.dia_cierre::text = p_fecha AND j.sesion = p_sesion AND j.banquero_id = p_banquero_id
        AND j.recolector_id IS NOT NULL;
    ELSE
      v_com := 0;
    END IF;
    v_com := COALESCE(v_com,0);
    v_ganb := round(v_rec - v_com - v_prem, 2);

    RETURN QUERY
    SELECT
      (SELECT count(*)::int FROM public.jugadas j2 WHERE j2.dia_cierre::text=p_fecha AND j2.sesion=p_sesion AND j2.banquero_id=p_banquero_id),
      v_pick, v_rec, v_prem, v_com, v_ganb,
      round(r_res.total_rec::numeric,2), round(r_res.total_premios::numeric,2),
      round(r_res.comision_rec::numeric,2), round(r_res.ganancia_banquero::numeric,2);
  END $function$;

-- -----------------------------------------------------------------------------
-- E) historial_recolector: JOIN por banca y premios por sesión (misma firma)
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.historial_recolector(p_recolector_id uuid)
 RETURNS TABLE(dia_cierre text, total_jugadas bigint, total_rec numeric, total_prem numeric, pick_ganador text, numero_ganador text)
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
BEGIN
  RETURN QUERY
  SELECT
    j.dia_cierre,
    COUNT(*)::BIGINT as total_jugadas,
    SUM(j.monto) as total_rec,
    -- [05] solo jugadas de la MISMA sesión que ese resultado
    COALESCE(SUM(CASE WHEN j.pick = r.pick AND COALESCE(j.sesion,'dia') = COALESCE(r.sesion,'dia')
                      THEN j.monto * 80 ELSE 0 END), 0) as total_prem,
    r.pick as pick_ganador,
    r.numero as numero_ganador
  FROM public.jugadas j
  -- [05] antes: ON r.fecha = j.dia_cierre (mezclaba resultados de OTRAS bancas)
  LEFT JOIN public.resultados r
         ON r.fecha::text = j.dia_cierre::text
        AND r.banquero_id = j.banquero_id
  WHERE j.recolector_id = p_recolector_id
    AND j.dia_cierre IS NOT NULL
  GROUP BY j.dia_cierre, r.pick, r.numero
  ORDER BY j.dia_cierre DESC;
END;
$function$;

-- -----------------------------------------------------------------------------
-- F) registrar_movimiento_recolector: validar dueño, tipo y monto
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION banca.registrar_movimiento_recolector(p_recolector_id uuid, p_tipo text, p_monto numeric, p_nota text, p_fecha text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'banca'
AS $function$
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'No autenticado'; END IF;
  IF NOT EXISTS (SELECT 1 FROM banca.recolectores WHERE id = p_recolector_id AND banquero_id = auth.uid()) THEN
    RAISE EXCEPTION 'RECOLECTOR_AJENO: ese recolector no es de tu banca';
  END IF;
  IF p_tipo NOT IN ('entrega','recarga') THEN RAISE EXCEPTION 'TIPO_INVALIDO: %', p_tipo; END IF;
  IF p_monto IS NULL OR p_monto <= 0 THEN RAISE EXCEPTION 'MONTO_INVALIDO'; END IF;
  INSERT INTO banca.recolector_movimientos(recolector_id,banquero_id,tipo,monto,nota,fecha)
  VALUES(p_recolector_id,auth.uid(),p_tipo,p_monto,p_nota,p_fecha);
END;$function$;

-- -----------------------------------------------------------------------------
-- G) Backfill de cierres pasados (lo que realmente se cobró en su momento)
-- -----------------------------------------------------------------------------
-- Cada jugada cerrada de recolector va al resultado de SU sesión; si su sesión
-- no tiene resultado (cierres viejos "legacy"), al primer resultado de ese día.
WITH jug AS (
  SELECT j.banquero_id, j.dia_cierre::text AS fecha, j.recolector_id, j.monto::numeric AS monto, j.pick,
         COALESCE(
           (SELECT r.sesion FROM public.resultados r
             WHERE r.banquero_id = j.banquero_id AND r.fecha::text = j.dia_cierre::text
               AND r.sesion = COALESCE(j.sesion,'dia') LIMIT 1),
           (SELECT r.sesion FROM public.resultados r
             WHERE r.banquero_id = j.banquero_id AND r.fecha::text = j.dia_cierre::text
             ORDER BY r.ts NULLS LAST LIMIT 1)
         ) AS sesion
    FROM public.jugadas j
   WHERE j.dia_cierre IS NOT NULL AND j.recolector_id IS NOT NULL AND j.banquero_id IS NOT NULL
),
agg AS (
  SELECT g.banquero_id, g.fecha, g.sesion, g.recolector_id,
         count(*)::int AS n, round(sum(g.monto),2) AS vendido,
         round(COALESCE(sum(CASE WHEN g.pick = r.pick THEN g.monto * 80 ELSE 0 END),0),2) AS premios,
         COALESCE(r.ts, (g.fecha::date + 1)::timestamptz) AS ts_cierre
    FROM jug g
    JOIN public.resultados r
      ON r.banquero_id = g.banquero_id AND r.fecha::text = g.fecha AND r.sesion = g.sesion
   GROUP BY g.banquero_id, g.fecha, g.sesion, g.recolector_id, r.pick, r.ts
),
tasa AS (
  SELECT a.*,
         COALESCE(
           (SELECT h.comision_nueva FROM public.comision_historial h
             WHERE h.recolector_id = a.recolector_id AND h.created_at <= a.ts_cierre
             ORDER BY h.created_at DESC LIMIT 1),
           (SELECT h.comision_anterior FROM public.comision_historial h
             WHERE h.recolector_id = a.recolector_id AND h.created_at > a.ts_cierre
             ORDER BY h.created_at ASC LIMIT 1),
           (SELECT rc.comision FROM banca.recolectores rc WHERE rc.id = a.recolector_id)
         ) AS pct_vigente
    FROM agg a
)
INSERT INTO banca.cierre_recolector
       (banquero_id, fecha, sesion, recolector_id, n_jugadas, vendido, comision_pct, comision, premios, origen)
SELECT t.banquero_id, t.fecha, t.sesion, t.recolector_id, t.n, t.vendido,
       COALESCE(NULLIF(t.pct_vigente,0),15),                                  -- regla vieja: lo cobrado
       round(t.vendido * COALESCE(NULLIF(t.pct_vigente,0),15) / 100.0, 2),
       t.premios, 'backfill'
  FROM tasa t
ON CONFLICT (banquero_id, fecha, sesion, recolector_id) DO NOTHING;

-- Cierres con UN solo recolector: usar la comisión exacta que guardó el cierre
UPDATE banca.cierre_recolector c
   SET comision     = round(r.comision_rec::numeric, 2),
       comision_pct = CASE WHEN c.vendido > 0 THEN round(r.comision_rec::numeric * 100 / c.vendido, 2) ELSE c.comision_pct END
  FROM public.resultados r
 WHERE c.origen = 'backfill'
   AND r.banquero_id = c.banquero_id AND r.fecha::text = c.fecha AND r.sesion = c.sesion
   AND (SELECT count(*) FROM banca.cierre_recolector c2
         WHERE c2.banquero_id = c.banquero_id AND c2.fecha = c.fecha AND c2.sesion = c.sesion) = 1
   AND abs(c.comision - r.comision_rec::numeric) >= 0.01;

COMMIT;


-- =============================================================================
-- VERIFICACIONES (solo lectura) — correr después, una por una
-- =============================================================================
-- V1) Cada cierre: comisión de las fotos vs comisión guardada en resultados.
--     Lo ideal: 0 filas. Si salen filas, son cierres con varios recolectores
--     donde el % reconstruido no coincide (avisar antes de publicar el frontend).
/*
SELECT b.codigo, r.fecha, r.sesion, round(r.comision_rec::numeric,2) AS com_cierre,
       round(COALESCE(sum(c.comision),0),2) AS com_fotos
  FROM public.resultados r
  LEFT JOIN banca.cierre_recolector c
    ON c.banquero_id = r.banquero_id AND c.fecha = r.fecha::text AND c.sesion = r.sesion
  LEFT JOIN banca.banqueros b ON b.id = r.banquero_id
 GROUP BY b.codigo, r.fecha, r.sesion, r.comision_rec
HAVING abs(round(r.comision_rec::numeric,2) - round(COALESCE(sum(c.comision),0),2)) >= 0.05
 ORDER BY r.fecha DESC;
*/
-- V2) Premios de las fotos vs premios de recolectores en el cierre (debe cuadrar
--     con total_premios menos premios de jugadas directas).
/*
SELECT b.codigo, r.fecha, r.sesion, round(r.total_premios::numeric,2) AS prem_cierre,
       round(COALESCE((SELECT sum(c.premios) FROM banca.cierre_recolector c
          WHERE c.banquero_id=r.banquero_id AND c.fecha=r.fecha::text AND c.sesion=r.sesion),0),2) AS prem_fotos_rec
  FROM public.resultados r LEFT JOIN banca.banqueros b ON b.id = r.banquero_id
 ORDER BY r.fecha DESC LIMIT 30;
*/
-- V3) Repetir la consulta 3 de consultas/diagnostico_comisiones.sql: ahora el
--     historial ya no debe multiplicar por otras bancas.
-- V4) El trigger existe:
/*
SELECT tgname, tgenabled FROM pg_trigger
 WHERE tgrelid = 'public.resultados'::regclass AND NOT tgisinternal;
*/
