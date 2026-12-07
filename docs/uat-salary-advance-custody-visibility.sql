-- UAT: read-only custody visibility in salary advance workspace. No posting or recovery change.
CREATE OR REPLACE FUNCTION public.get_salary_advance_workspace()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 perform private.salary_advance_finance_assert();
 return jsonb_build_object('advances',coalesce((select jsonb_agg(to_jsonb(s)||jsonb_build_object('employee_name',e.full_name,'remaining',private.salary_advance_remaining(s.id)) order by s.created_at desc) from private.salary_advances s join public.employees e on e.id=s.employee_id),'[]'::jsonb),'recoveries',coalesce((select jsonb_agg(to_jsonb(r) order by r.created_at desc) from private.salary_advance_recoveries r),'[]'::jsonb),'employees',coalesce((select jsonb_agg(jsonb_build_object('id',e.id,'full_name',e.full_name) order by e.full_name) from public.employees e where status='active'),'[]'::jsonb),'open_custodies',coalesce((select jsonb_agg(jsonb_build_object('id',c.id,'employee_id',c.employee_id,'employee_name',e.full_name,'custody_number',c.custody_number,'issued_on',c.issued_on,'remaining',private.employee_cash_custody_remaining(c.id)) order by e.full_name,c.issued_on,c.id) from public.employee_cash_custodies c join public.employees e on e.id=c.employee_id where c.status<>'settled' and private.employee_cash_custody_remaining(c.id)>0),'[]'::jsonb),'accounts',coalesce((select jsonb_agg(to_jsonb(a) order by a.account_code) from public.get_cash_bank_posting_accounts() a),'[]'::jsonb));
end $function$;
notify pgrst,'reload schema';