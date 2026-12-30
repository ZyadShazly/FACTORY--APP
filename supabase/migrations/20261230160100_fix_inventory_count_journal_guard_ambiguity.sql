CREATE OR REPLACE FUNCTION private.guard_inventory_count_project_journal()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_journal_id uuid; v_target_journal uuid;
begin
 if tg_table_name='accounting_journal_entries' then v_journal_id:=old.id;
 elsif tg_op='INSERT' then v_journal_id:=new.journal_entry_id;else v_journal_id:=old.journal_entry_id;end if;
 if tg_table_name='accounting_journal_lines' and tg_op='UPDATE' then v_target_journal:=new.journal_entry_id;end if;
 if exists(select 1 from private.inventory_count_project_sources s where s.original_journal_id in(v_journal_id,v_target_journal))
 or exists(select 1 from private.inventory_count_project_batches b where b.journal_id in(v_journal_id,v_target_journal)) then
  raise exception 'Journal protected by inventory count reclassification';
 end if;
 if tg_op='DELETE' then return old;end if;return new;
end $function$
;
