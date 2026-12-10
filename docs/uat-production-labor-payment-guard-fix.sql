begin;
create or replace function private.guard_allocated_daily_labor()
returns trigger language plpgsql security definer set search_path to '' as $$
begin
 if exists(select 1 from private.production_daily_labor_allocations where shift_id=old.id and released_at is null) then
  if tg_op='DELETE' then raise exception 'Daily labor allocated to production is protected'; end if;
  -- net_amount is a stored generated column, unavailable in BEFORE UPDATE.
  -- Compare the source columns instead, preserving financial and operational immutability.
  if new.review_status is distinct from old.review_status
     or new.project_id is distinct from old.project_id
     or new.actual_cost_entry_id is distinct from old.actual_cost_entry_id
     or new.cost_posting_status is distinct from old.cost_posting_status
     or new.work_date is distinct from old.work_date
     or new.total_amount is distinct from old.total_amount
     or new.addition_amount is distinct from old.addition_amount
     or new.deduction_amount is distinct from old.deduction_amount then
    raise exception 'Daily labor allocated to production is protected';
  end if;
 end if;
 if tg_op='DELETE' then return old;end if;return new;
end $$;
revoke all on function private.guard_allocated_daily_labor() from public,anon,authenticated;
commit;