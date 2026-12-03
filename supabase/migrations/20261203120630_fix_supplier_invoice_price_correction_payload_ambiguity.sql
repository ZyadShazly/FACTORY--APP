-- Fix PL/pgSQL variable/column ambiguity in supplier invoice price correction.
-- The prior migration declared a local variable named result_payload, which collided
-- with private.supplier_invoice_price_corrections.result_payload during SELECT/UPDATE.
-- Rename only the local variable; keep the persisted audit/result column unchanged.

DO $migration$
DECLARE
  function_source text;
BEGIN
  SELECT pg_get_functiondef(
    'public.correct_supplier_invoice_unit_price(uuid,numeric,text,uuid)'::regprocedure
  )
  INTO function_source;

  IF function_source IS NULL
     OR position('  result_payload jsonb;' IN function_source) = 0
     OR position('  result_payload := jsonb_build_object(' IN function_source) = 0
     OR position('  set result_payload=result_payload' IN function_source) = 0
     OR position('  return result_payload;' IN function_source) = 0 THEN
    RAISE EXCEPTION 'Expected supplier invoice correction function source was not found; refusing to apply a partial patch';
  END IF;

  function_source := replace(
    function_source,
    '  result_payload jsonb;',
    '  v_result_payload jsonb;'
  );

  function_source := replace(
    function_source,
    '  result_payload := jsonb_build_object(',
    '  v_result_payload := jsonb_build_object('
  );

  function_source := replace(
    function_source,
    '  set result_payload=result_payload',
    '  set result_payload=v_result_payload'
  );

  function_source := replace(
    function_source,
    '  return result_payload;',
    '  return v_result_payload;'
  );

  EXECUTE function_source;
END;
$migration$;
