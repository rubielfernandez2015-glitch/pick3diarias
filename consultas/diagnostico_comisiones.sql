-- =============================================================================
-- DIAGNÓSTICO comisiones + Wallet de recolectores (2026-12-24) — SOLO LECTURA
-- =============================================================================
-- Pegar en Supabase → SQL Editor y correr CADA bloque por separado.
-- Ninguna consulta modifica datos. Sirve para decidir la migración 05
-- (comisión 0% real + comisión histórica fija por cierre).
-- =============================================================================


-- 1) ¿Hay recolectores con comisión 0 o NULL? (el cierre hoy les cobra 15%)
SELECT b.codigo AS banca, r.nombre, r.username, r.comision, r.activo
  FROM banca.recolectores r
  LEFT JOIN banca.banqueros b ON b.id = r.banquero_id
 WHERE r.comision IS NULL OR r.comision = 0
 ORDER BY 1, 2;


-- 2) Cambios de comisión registrados (para reconstruir el % de días pasados)
SELECT b.codigo AS banca, rc.nombre, h.comision_anterior, h.comision_nueva, h.created_at
  FROM public.comision_historial h
  LEFT JOIN banca.recolectores rc ON rc.id = h.recolector_id
  LEFT JOIN banca.banqueros  b  ON b.id  = h.banquero_id
 ORDER BY h.created_at;


-- 3) ¿historial_recolector (base del Wallet) suma de más?
--    Su JOIN con resultados no filtra por banca ni por sesión: si ese día hay
--    resultados de otras bancas o de día+noche, cada jugada se cuenta varias veces.
--    Si esta consulta devuelve filas → el Wallet de esos recolectores está inflado.
WITH real AS (
  SELECT recolector_id, round(sum(monto)::numeric, 2) AS vendido_real
    FROM public.jugadas
   WHERE recolector_id IS NOT NULL AND dia_cierre IS NOT NULL
   GROUP BY recolector_id
)
SELECT b.codigo AS banca, rc.nombre, x.vendido_real, h.vendido_historial
  FROM real x
  JOIN banca.recolectores rc ON rc.id = x.recolector_id
  LEFT JOIN banca.banqueros b ON b.id = rc.banquero_id
  CROSS JOIN LATERAL (
    SELECT round(COALESCE(sum(total_rec), 0)::numeric, 2) AS vendido_historial
      FROM public.historial_recolector(x.recolector_id)
  ) h
 WHERE x.vendido_real IS DISTINCT FROM h.vendido_historial
 ORDER BY 1, 2;


-- 4) Jugadas cerradas de recolector cuya sesión no tiene resultado propio
--    (cierres viejos "legacy"). Indica cuánto cuesta reconstruir el pasado.
SELECT count(*) AS jugadas_sin_resultado_de_su_sesion
  FROM public.jugadas j
 WHERE j.dia_cierre IS NOT NULL AND j.recolector_id IS NOT NULL
   AND NOT EXISTS (
     SELECT 1 FROM public.resultados r
      WHERE r.banquero_id = j.banquero_id
        AND r.fecha::text = j.dia_cierre::text
        AND r.sesion      = j.sesion
   );
