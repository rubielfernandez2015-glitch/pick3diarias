-- =============================================================================
-- REINICIAR LA CUENTA DEMO (dejarla como recién creada) — 2026-12-24
-- =============================================================================
-- Para mostrar la app "desde 0": borra TODO lo de UNA banca de demostración
-- (jugadas, resultados, fondo, recolectores, ajustes, límites, marcas de la guía)
-- y la guía de primeros pasos vuelve a salir al entrar.
--
-- 🔒 CANDADO: solo funciona si el correo de esa banca contiene '+demo'
--    (ej. rubielfernandez2015+demo@gmail.com). Con cualquier otra banca
--    se detiene con error y NO borra nada. Imposible tocar D3MYX ni a Alejandro.
--
-- NO borra: la cuenta en sí (correo, contraseña, código de banca) ni la auditoría.
-- NO afecta a ninguna otra banca: todo se filtra por el id de la banca demo.
--
-- CÓMO USAR: cambia 'CODIGO' por el código de tu banca demo (Ajustes → Código)
-- y corre el archivo completo en Supabase → SQL Editor.
-- =============================================================================

DO $$
DECLARE
  v_codigo text := 'CODIGO';          -- ← código de la banca DEMO
  v_bid    uuid;
  v_email  text;
BEGIN
  SELECT b.id, u.email INTO v_bid, v_email
    FROM banca.banqueros b LEFT JOIN auth.users u ON u.id = b.id
   WHERE upper(b.codigo) = upper(v_codigo);

  IF v_bid IS NULL THEN
    RAISE EXCEPTION 'No existe una banca con código %', v_codigo;
  END IF;
  IF v_email IS NULL OR position('+demo' in lower(v_email)) = 0 THEN
    RAISE EXCEPTION 'CANDADO: la banca % (%) NO es de demostración. No se borró nada.', v_codigo, v_email;
  END IF;

  -- Resultados primero (su trigger borra también las fotos por recolector)
  DELETE FROM public.resultados           WHERE banquero_id = v_bid;
  DELETE FROM banca.cierre_recolector     WHERE banquero_id = v_bid;
  DELETE FROM public.jugadas              WHERE banquero_id = v_bid;
  DELETE FROM public.ganancias_recolector WHERE banquero_id = v_bid;
  DELETE FROM public.fondo_movimientos    WHERE banquero_id = v_bid;
  DELETE FROM public.comision_historial   WHERE banquero_id = v_bid;
  DELETE FROM public.limites_numeros      WHERE banquero_id = v_bid;
  DELETE FROM public.banquero_ajustes     WHERE banquero_id = v_bid;
  -- clientes incluye las claves internas: __FONDO__, __FONDO_BASE__, __GUIA_VISTA__, __GUIA__…
  DELETE FROM public.clientes             WHERE banquero_id = v_bid;
  -- Recolectores y lo suyo
  DELETE FROM banca.recolector_movimientos WHERE banquero_id = v_bid;
  DELETE FROM banca.recolector_sesiones    WHERE banquero_id = v_bid;
  DELETE FROM banca.recolectores           WHERE banquero_id = v_bid;

  RAISE NOTICE 'Banca demo % (%) reiniciada. Al entrar saldrá la guía desde el paso 1.', v_codigo, v_email;
END $$;
