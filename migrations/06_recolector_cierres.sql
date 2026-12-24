-- =============================================================================
-- 06 · El recolector ve SU comisión real de cada cierre (2026-12-24)
-- =============================================================================
-- Requiere 05_comision_por_cierre.sql (tabla banca.cierre_recolector).
--
-- QUÉ HACE: función nueva banca.recolector_cierres(p_token) para la app del
-- recolector (rol anon, entra por token). Devuelve SOLO las fotos de cierre de
-- ese recolector y de su banca: % y comisión que se cobraron en cada cierre.
-- Así su Historial y sus Ganancias dejan de recalcular el pasado con el % actual.
--
-- ADITIVO: no modifica ninguna función ni tabla existente.
-- Si la app pide esta función y no existe, sigue funcionando como antes.
-- =============================================================================

CREATE OR REPLACE FUNCTION banca.recolector_cierres(p_token uuid)
 RETURNS TABLE(fecha text, sesion text, vendido numeric, comision_pct numeric, comision numeric, premios numeric)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'banca', 'public'
AS $function$
  DECLARE
    s banca.recolector_sesiones;
    v_banq_id uuid;
  BEGIN
    s := banca._rec_por_token(p_token);
    IF s.token IS NULL THEN RAISE EXCEPTION 'TOKEN_INVALIDO'; END IF;
    SELECT r.banquero_id INTO v_banq_id FROM banca.recolectores r WHERE r.id = s.recolector_id;
    RETURN QUERY
      SELECT c.fecha, c.sesion, c.vendido, c.comision_pct, c.comision, c.premios
        FROM banca.cierre_recolector c
       WHERE c.recolector_id = s.recolector_id
         AND c.banquero_id   = v_banq_id
       ORDER BY c.fecha, c.sesion;
  END $function$;

REVOKE ALL ON FUNCTION banca.recolector_cierres(uuid) FROM public;
GRANT EXECUTE ON FUNCTION banca.recolector_cierres(uuid) TO anon, authenticated;

-- VERIFICACIÓN (solo lectura): con un token inválido debe dar error TOKEN_INVALIDO
-- SELECT * FROM banca.recolector_cierres('00000000-0000-0000-0000-000000000000');
