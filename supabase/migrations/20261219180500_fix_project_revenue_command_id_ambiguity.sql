-- Fix UAT RPC parameter/column ambiguity (Postgres 42702).
begin;

create or replace function public.post_project_wip(
  target_project uuid,target_amount numeric,event_date date,reason text,command_id uuid
)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare p public.projects%rowtype; saved private.project_wip_events%rowtype; actor uuid:=auth.uid();
  wip_account uuid; cost_account uuid; journal_id uuid;
begin
  if not private.project_revenue_allowed(target_project) then raise exception using errcode='42501',message='Project WIP posting access required'; end if;
  if command_id is null or target_amount is null or target_amount<=0 or target_amount<>round(target_amount,2)
     or event_date is null or nullif(btrim(reason),'') is null then
    raise exception 'Valid WIP amount, date, reason, and command id are required';
  end if;
  select * into saved from private.project_wip_events e where e.command_id=post_project_wip.command_id;
  if found then return to_jsonb(saved); end if;
  select * into p from public.projects where id=target_project for update;
  if not found then raise exception 'Project not found'; end if;
  if p.lifecycle in ('closed','cancelled') then raise exception 'Open project required for WIP accumulation'; end if;
  if target_amount>greatest(0,coalesce((select sum(c.amount) from public.project_actual_cost_entries c where c.project_id=p.id and c.status='approved'),0)-coalesce((select sum(w.amount) from private.project_wip_events w where w.project_id=p.id and w.event_type='accumulate' and w.status='posted'),0)) then
    raise exception 'WIP amount exceeds approved project cost not yet accumulated';
  end if;
  insert into private.project_wip_events(project_id,event_type,event_date,amount,source_reference,command_id,reason,created_by)
  values(target_project,'accumulate',event_date,target_amount,'project_wip_accumulate:'||command_id::text,command_id,btrim(reason),actor)
  returning * into saved;
  wip_account:=private.accounting_resolve_mapping('project_wip','global','');
  cost_account:=private.accounting_resolve_mapping('project_cost_of_revenue','global','');
  journal_id:=private.accounting_post_source_journal(
    'projects','project_wip_accumulated',saved.id::text,event_date,
    'تجميع تكلفة مشروع تحت التشغيل — '||p.project_code,
    saved.source_reference,target_project,
    jsonb_build_array(
      jsonb_build_object('account_id',wip_account,'debit',target_amount,'credit',0,'description','إنتاج تحت التشغيل للمشروع','project_id',target_project,'source_line_id','project_wip'),
      jsonb_build_object('account_id',cost_account,'debit',0,'credit',target_amount,'description','إعادة تصنيف تكلفة المشروع إلى WIP','project_id',target_project,'source_line_id','project_cost_clearing')
    ),actor);
  update private.project_wip_events set journal_entry_id=journal_id where id=saved.id returning * into saved;
  return to_jsonb(saved);
end $fn$;

create or replace function public.release_project_wip(
  target_project uuid,target_amount numeric,event_date date,reason text,command_id uuid,
  recognition_id uuid default null
)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare p public.projects%rowtype; saved private.project_wip_events%rowtype; actor uuid:=auth.uid();
  wip_account uuid; cost_account uuid; journal_id uuid; available numeric;
begin
  if not private.project_revenue_allowed(target_project) then raise exception using errcode='42501',message='Project WIP release access required'; end if;
  if command_id is null or target_amount is null or target_amount<=0 or target_amount<>round(target_amount,2)
     or event_date is null or nullif(btrim(reason),'') is null then
    raise exception 'Valid WIP release amount, date, reason, and command id are required';
  end if;
  select * into saved from private.project_wip_events e where e.command_id=release_project_wip.command_id;
  if found then return to_jsonb(saved); end if;
  select * into p from public.projects where id=target_project for update;
  if not found then raise exception 'Project not found'; end if;
  if p.lifecycle<>'closed' then raise exception 'Closed project required for WIP release'; end if;
  available:=private.project_wip_balance(target_project);
  if target_amount>available then raise exception 'WIP release exceeds available project WIP'; end if;
  insert into private.project_wip_events(project_id,event_type,event_date,amount,source_reference,command_id,recognition_id,reason,created_by)
  values(target_project,'release',event_date,target_amount,'project_wip_release:'||command_id::text,command_id,recognition_id,btrim(reason),actor)
  returning * into saved;
  wip_account:=private.accounting_resolve_mapping('project_wip','global','');
  cost_account:=private.accounting_resolve_mapping('project_cost_of_revenue','global','');
  journal_id:=private.accounting_post_source_journal(
    'projects','project_wip_released',saved.id::text,event_date,
    'إخراج تكلفة مشروع من WIP — '||p.project_code,
    saved.source_reference,target_project,
    jsonb_build_array(
      jsonb_build_object('account_id',cost_account,'debit',target_amount,'credit',0,'description','تكلفة إيراد المشروع عند التسليم','project_id',target_project,'source_line_id','project_cost_of_revenue'),
      jsonb_build_object('account_id',wip_account,'debit',0,'credit',target_amount,'description','إقفال WIP للمشروع','project_id',target_project,'source_line_id','project_wip')
    ),actor);
  update private.project_wip_events set journal_entry_id=journal_id where id=saved.id returning * into saved;
  return to_jsonb(saved);
end $fn$;

create or replace function public.recognize_project_revenue(
  target_project uuid,recognition_date date,target_net_amount numeric default null,
  target_tax_rate numeric default null,recognition_type text default 'delivery',
  reason text default 'اعتماد تسليم المشروع',command_id uuid default gen_random_uuid(),
  release_wip_amount numeric default null
)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare p public.projects%rowtype;q private.project_quotations%rowtype;saved private.project_revenue_recognitions%rowtype;
  actor uuid:=auth.uid(); net_amount numeric; tax_pct numeric; recognized numeric; contract_net numeric;
  ar_account uuid; revenue_account uuid; vat_account uuid; journal_id uuid; wip jsonb; result jsonb;
begin
  if not private.project_revenue_allowed(target_project) then raise exception using errcode='42501',message='Project revenue posting access required'; end if;
  if command_id is null or target_project is null or target_tax_rate is not null and (target_tax_rate<0 or target_tax_rate>100)
     or recognition_date is null or recognition_type not in ('delivery','milestone','adjustment')
     or nullif(btrim(reason),'') is null then
    raise exception 'Valid revenue recognition inputs are required';
  end if;
  select * into saved from private.project_revenue_recognitions r where r.command_id=recognize_project_revenue.command_id;
  if found then return to_jsonb(saved); end if;
  select * into p from public.projects where id=target_project for update;
  if not found then raise exception 'Project not found'; end if;
  if p.lifecycle<>'closed' then raise exception 'Closed project required for project revenue recognition'; end if;
  select * into q from private.project_quotations where project_id=p.id and status='contracted' order by version_no desc limit 1;
  contract_net:=coalesce(q.sale_price,p.revenue,0);
  recognized:=coalesce((select sum(r.net_amount) from private.project_revenue_recognitions r where r.project_id=p.id and r.status='posted'),0);
  net_amount:=coalesce(target_net_amount,greatest(0,contract_net-recognized));
  tax_pct:=coalesce(target_tax_rate,q.tax_rate,0);
  if net_amount<=0 or net_amount<>round(net_amount,2) then raise exception 'Positive remaining project revenue is required'; end if;
  if recognized+net_amount>contract_net then raise exception 'Project revenue exceeds contracted value'; end if;
  insert into private.project_revenue_recognitions(project_id,customer_id,recognition_date,recognition_type,net_amount,tax_rate,source_reference,command_id,created_by)
  values(p.id,p.customer_id,recognition_date,recognition_type,net_amount,tax_pct,'project_revenue:'||command_id::text,command_id,actor)
  returning * into saved;
  ar_account:=private.accounting_resolve_mapping('accounts_receivable','global','');
  revenue_account:=private.accounting_resolve_mapping('project_revenue','global','');
  if saved.tax_amount>0 then vat_account:=private.accounting_resolve_mapping('vat_output','global',''); end if;
  journal_id:=private.accounting_post_source_journal(
    'projects','project_revenue_recognized',saved.id::text,recognition_date,
    'إثبات إيراد مشروع — '||p.project_code,btrim(reason),p.id,
    jsonb_build_array(
      jsonb_build_object('account_id',ar_account,'debit',saved.gross_amount,'credit',0,'description','ذمة عميل عن إيراد مشروع','partner_type','customer','partner_id',p.customer_id,'project_id',p.id,'source_line_id','project_receivable'),
      jsonb_build_object('account_id',revenue_account,'debit',0,'credit',saved.net_amount,'description','إيراد مشروع عند التسليم','partner_type','customer','partner_id',p.customer_id,'project_id',p.id,'source_line_id','project_revenue')
    ) || case when saved.tax_amount>0 then jsonb_build_array(jsonb_build_object('account_id',vat_account,'debit',0,'credit',saved.tax_amount,'description','ضريبة مخرجات على إيراد المشروع','partner_type','customer','partner_id',p.customer_id,'project_id',p.id,'source_line_id','vat_output')) else '[]'::jsonb end,
    actor);
  update private.project_revenue_recognitions set journal_entry_id=journal_id where id=saved.id returning * into saved;
  if release_wip_amount is null then release_wip_amount:=private.project_wip_balance(p.id); end if;
  if release_wip_amount>0 then
    wip:=public.release_project_wip(p.id,release_wip_amount,recognition_date,'إخراج WIP مع إثبات إيراد المشروع',gen_random_uuid(),saved.id);
  end if;
  result:=to_jsonb(saved)||jsonb_build_object('wip_release',coalesce(wip,'null'::jsonb));
  return result;
end $fn$;

notify pgrst,'reload schema';
commit;

