-- UAT only: project revenue recognition and project WIP lifecycle.
-- Historical projects are not backfilled. New postings are explicit and idempotent.

begin;

insert into public.accounting_mapping_definitions(
  mapping_key,label_ar,label_en,module,expected_account_types,suggested_account_code,
  description,required_for_auto_posting,is_active,sort_order
) values
(
  'project_revenue','إيرادات المشروعات','Project Revenue','projects',
  array['revenue']::text[],'4.1',
  'الإيراد الصافي عند اعتماد تسليم المشروع أو مرحلة قابلة للفوترة.',true,true,86
),(
  'project_wip','إنتاج تحت التشغيل للمشروعات','Project WIP','projects',
  array['asset']::text[],'1.1.08',
  'رصيد التكلفة المتراكمة للمشروع قبل التسليم.',true,true,87
),(
  'project_cost_of_revenue','تكلفة إيراد المشروعات','Project Cost of Revenue','projects',
  array['cost_of_sales','expense']::text[],'5.3',
  'الحساب المقابل لتجميع وإخراج تكلفة المشروع من WIP.',true,true,88
)
on conflict (mapping_key) do update set
  label_ar=excluded.label_ar,label_en=excluded.label_en,module=excluded.module,
  expected_account_types=excluded.expected_account_types,
  suggested_account_code=excluded.suggested_account_code,
  description=excluded.description,required_for_auto_posting=excluded.required_for_auto_posting,
  is_active=true,sort_order=excluded.sort_order;

insert into public.accounting_account_mappings(
  id,mapping_key,scope_type,scope_value,account_id,is_active,created_at,updated_at
)
select gen_random_uuid(),'project_revenue','global','',a.id,true,now(),now()
from public.accounting_accounts a
where a.account_code='4.1' and not exists(
  select 1 from public.accounting_account_mappings m
  where lower(btrim(m.mapping_key))='project_revenue'
    and lower(btrim(m.scope_type))='global'
    and lower(btrim(m.scope_value))=''
    and m.is_active
);

insert into public.accounting_account_mappings(
  id,mapping_key,scope_type,scope_value,account_id,is_active,created_at,updated_at
)
select gen_random_uuid(),'project_wip','global','',a.id,true,now(),now()
from public.accounting_accounts a
where a.account_code='1.1.08' and not exists(
  select 1 from public.accounting_account_mappings m
  where lower(btrim(m.mapping_key))='project_wip'
    and lower(btrim(m.scope_type))='global'
    and lower(btrim(m.scope_value))=''
    and m.is_active
);

insert into public.accounting_account_mappings(
  id,mapping_key,scope_type,scope_value,account_id,is_active,created_at,updated_at
)
select gen_random_uuid(),'project_cost_of_revenue','global','',a.id,true,now(),now()
from public.accounting_accounts a
where a.account_code='5.3' and not exists(
  select 1 from public.accounting_account_mappings m
  where lower(btrim(m.mapping_key))='project_cost_of_revenue'
    and lower(btrim(m.scope_type))='global'
    and lower(btrim(m.scope_value))=''
    and m.is_active
);

create table if not exists private.project_revenue_recognitions(
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references public.projects(id) on delete restrict,
  customer_id uuid not null references public.customers(id) on delete restrict,
  recognition_date date not null,
  recognition_type text not null default 'delivery'
    check (recognition_type in ('delivery','milestone','adjustment')),
  net_amount numeric(18,2) not null check(net_amount>0),
  tax_rate numeric(7,4) not null default 0 check(tax_rate between 0 and 100),
  tax_amount numeric(18,2) generated always as(round(net_amount*tax_rate/100,2)) stored,
  gross_amount numeric(18,2) generated always as(net_amount+round(net_amount*tax_rate/100,2)) stored,
  source_reference text not null unique,
  command_id uuid not null unique,
  journal_entry_id uuid references public.accounting_journal_entries(id) on delete restrict,
  status text not null default 'posted' check(status in ('posted','reversed')),
  reversed_by uuid references public.profiles(id) on delete restrict,
  reversed_at timestamptz,
  reversal_reason text,
  created_by uuid not null references public.profiles(id) on delete restrict,
  created_at timestamptz not null default now()
);

create index if not exists project_revenue_recognitions_project_idx
  on private.project_revenue_recognitions(project_id,recognition_date);

create table if not exists private.project_wip_events(
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references public.projects(id) on delete restrict,
  event_type text not null check(event_type in ('accumulate','release')),
  event_date date not null,
  amount numeric(18,2) not null check(amount>0),
  source_reference text not null unique,
  command_id uuid not null unique,
  journal_entry_id uuid references public.accounting_journal_entries(id) on delete restrict,
  recognition_id uuid references private.project_revenue_recognitions(id) on delete restrict,
  reason text not null check(length(btrim(reason))>=3),
  status text not null default 'posted' check(status in ('posted','reversed')),
  reversed_by uuid references public.profiles(id) on delete restrict,
  reversed_at timestamptz,
  reversal_reason text,
  created_by uuid not null references public.profiles(id) on delete restrict,
  created_at timestamptz not null default now()
);

create index if not exists project_wip_events_project_idx
  on private.project_wip_events(project_id,event_date);

alter table private.project_revenue_recognitions enable row level security;
alter table private.project_wip_events enable row level security;
revoke all on private.project_revenue_recognitions,private.project_wip_events from public,anon,authenticated;

create or replace function private.project_revenue_allowed(target_project uuid)
returns boolean language sql stable security definer set search_path to '' as $fn$
  select auth.uid() is not null
    and public.is_current_profile_active()
    and public.current_identity_role() in ('owner','manager','accountant')
    and private.project_can_view(target_project)
    and private.project_has_permission('project_financials_view')
$fn$;

create or replace function private.project_wip_balance(target_project uuid)
returns numeric language sql stable set search_path to '' as $fn$
  select greatest(0,
    coalesce(sum(case when event_type='accumulate' and status='posted' then amount else 0 end),0)
    - coalesce(sum(case when event_type='release' and status='posted' then amount else 0 end),0)
  )::numeric(18,2)
  from private.project_wip_events
  where project_id=target_project
$fn$;

create or replace function public.get_project_revenue_workspace(target_project uuid)
returns jsonb language plpgsql stable security definer set search_path to '' as $fn$
declare p public.projects%rowtype; result jsonb;
begin
  if not private.project_revenue_allowed(target_project) then
    raise exception using errcode='42501',message='Project revenue access required';
  end if;
  select * into p from public.projects where id=target_project;
  if not found then raise exception 'Project not found'; end if;
  select jsonb_build_object(
    'project_id',p.id,
    'project_code',p.project_code,
    'lifecycle',p.lifecycle,
    'legacy_revenue',coalesce(p.revenue,0),
    'contract_net',coalesce((select q.sale_price from private.project_quotations q where q.project_id=p.id and q.status='contracted' order by q.version_no desc limit 1),p.revenue,0),
    'recognized_net',coalesce((select sum(r.net_amount) from private.project_revenue_recognitions r where r.project_id=p.id and r.status='posted'),0),
    'recognized_tax',coalesce((select sum(r.tax_amount) from private.project_revenue_recognitions r where r.project_id=p.id and r.status='posted'),0),
    'recognized_gross',coalesce((select sum(r.gross_amount) from private.project_revenue_recognitions r where r.project_id=p.id and r.status='posted'),0),
    'wip_approved_cost',coalesce((select sum(c.amount) from public.project_actual_cost_entries c where c.project_id=p.id and c.status='approved'),0),
    'wip_accumulated',coalesce((select sum(w.amount) from private.project_wip_events w where w.project_id=p.id and w.event_type='accumulate' and w.status='posted'),0),
    'wip_released',coalesce((select sum(w.amount) from private.project_wip_events w where w.project_id=p.id and w.event_type='release' and w.status='posted'),0),
    'wip_available',private.project_wip_balance(p.id),
    'recognitions',coalesce((select jsonb_agg(to_jsonb(r) order by r.recognition_date,r.created_at) from private.project_revenue_recognitions r where r.project_id=p.id),'[]'::jsonb),
    'wip_events',coalesce((select jsonb_agg(to_jsonb(w) order by w.event_date,w.created_at) from private.project_wip_events w where w.project_id=p.id),'[]'::jsonb),
    'capabilities',jsonb_build_object(
      'recognize',p.lifecycle='closed',
      'accumulate_wip',p.lifecycle not in ('closed','cancelled'),
      'release_wip',p.lifecycle='closed',
      'reverse',public.current_identity_role() in ('owner','manager')
    )
  ) into result;
  return result;
end $fn$;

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
  select * into saved from private.project_wip_events where command_id=post_project_wip.command_id;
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
  select * into saved from private.project_wip_events where command_id=release_project_wip.command_id;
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
  select * into saved from private.project_revenue_recognitions where command_id=recognize_project_revenue.command_id;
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
  if release_wip_amount is null then
    release_wip_amount:=private.project_wip_balance(p.id);
  end if;
  if release_wip_amount>0 then
    wip:=public.release_project_wip(p.id,release_wip_amount,recognition_date,'إخراج WIP مع إثبات إيراد المشروع',gen_random_uuid(),saved.id);
  end if;
  result:=to_jsonb(saved)||jsonb_build_object('wip_release',coalesce(wip,'null'::jsonb));
  return result;
end $fn$;

create or replace function public.reverse_project_revenue(target_id uuid,reason text)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare saved private.project_revenue_recognitions%rowtype; actor uuid:=auth.uid();
begin
  if actor is null or public.current_identity_role() not in ('owner','manager') then raise exception using errcode='42501',message='Owner or manager role required'; end if;
  if nullif(btrim(reason),'') is null then raise exception 'Revenue reversal reason required'; end if;
  select * into saved from private.project_revenue_recognitions where id=target_id for update;
  if not found or saved.status<>'posted' then raise exception 'Posted project revenue not found'; end if;
  perform private.accounting_reverse_source_journal('projects','project_revenue_recognized',saved.id::text,current_date,btrim(reason),actor);
  update private.project_revenue_recognitions set status='reversed',reversed_by=actor,reversed_at=now(),reversal_reason=btrim(reason) where id=saved.id returning * into saved;
  return to_jsonb(saved);
end $fn$;

create or replace function private.customer_due(target_customer uuid)
returns numeric language sql stable set search_path to '' as $fn$
  select greatest(0,
    coalesce((select sum(s.total) from public.sales s where s.customer_id=target_customer and coalesce(s.status,'posted')<>'cancelled'),0)
    + coalesce((select sum(r.rental_fee) from public.rentals r where r.customer_id=target_customer and coalesce(r.status,'active')<>'cancelled'),0)
    + coalesce((select sum(x.project_amount) from (
        select p.id,case when exists(select 1 from private.project_revenue_recognitions pr where pr.project_id=p.id and pr.status='posted')
          then (select sum(pr.gross_amount) from private.project_revenue_recognitions pr where pr.project_id=p.id and pr.status='posted')
          else p.revenue end project_amount
        from public.projects p where p.customer_id=target_customer and p.lifecycle='closed' and coalesce(p.revenue,0)>0
      ) x),0)
    + coalesce((select sum(e.amount+e.vat) from private.fixed_asset_lifecycle_events e where e.customer_id=target_customer and e.status='posted'),0)
    - coalesce((select sum(case when cr.transaction_classification is null then cr.amount else cr.settlement_amount+cr.allocated_advance_amount end) from public.customer_receipts cr where cr.customer_id=target_customer and cr.status='posted'),0)
    - coalesce((select sum(ca.amount) from public.customer_adjustments ca where ca.customer_id=target_customer and ca.status='posted'),0)
  )
$fn$;

create or replace function private.customer_advance_target_remaining(target_type text,target_id uuid,target_customer uuid)
returns numeric language sql stable set search_path to '' as $fn$
  select greatest(0,coalesce(case
    when target_type='sale' then (select s.total from public.sales s where s.id=target_id and s.customer_id=target_customer and s.status='posted')
    when target_type='rental' then (select r.rental_fee from public.rentals r where r.id=target_id and r.customer_id=target_customer and r.status<>'cancelled')
    when target_type='project' then (select case when exists(select 1 from private.project_revenue_recognitions pr where pr.project_id=p.id and pr.status='posted') then (select sum(pr.gross_amount) from private.project_revenue_recognitions pr where pr.project_id=p.id and pr.status='posted') else p.revenue end from public.projects p where p.id=target_id and p.customer_id=target_customer and p.lifecycle='closed')
  end,0)-coalesce((select sum(a.amount) from public.customer_advance_allocations a where a.target_type=customer_advance_target_remaining.target_type and a.target_id=customer_advance_target_remaining.target_id and a.status='allocated'),0))
$fn$;

revoke all on function private.project_revenue_allowed(uuid),private.project_wip_balance(uuid) from public,anon,authenticated;
revoke all on function public.get_project_revenue_workspace(uuid),public.post_project_wip(uuid,numeric,date,text,uuid),public.release_project_wip(uuid,numeric,date,text,uuid,uuid),public.recognize_project_revenue(uuid,date,numeric,numeric,text,text,uuid,numeric),public.reverse_project_revenue(uuid,text) from public,anon;
grant execute on function public.get_project_revenue_workspace(uuid),public.post_project_wip(uuid,numeric,date,text,uuid),public.release_project_wip(uuid,numeric,date,text,uuid,uuid),public.recognize_project_revenue(uuid,date,numeric,numeric,text,text,uuid,numeric),public.reverse_project_revenue(uuid,text) to authenticated;

create or replace function public.close_project_secure(target_project uuid,close_reason text)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare closed jsonb; p public.projects%rowtype; revenue jsonb;
begin
  closed:=public.transition_project_lifecycle(target_project,'closed',close_reason);
  select * into p from public.projects where id=target_project;
  if coalesce(p.revenue,0)>0 or exists(select 1 from private.project_quotations q where q.project_id=p.id and q.status='contracted') then
    revenue:=public.recognize_project_revenue(target_project,current_date,null,null,'delivery','إثبات إيراد عند إغلاق المشروع',gen_random_uuid(),null);
  end if;
  return closed||jsonb_build_object('revenue_recognition',coalesce(revenue,'null'::jsonb));
end $fn$;

revoke all on function public.close_project_secure(uuid,text) from public,anon;
grant execute on function public.close_project_secure(uuid,text) to authenticated;

notify pgrst,'reload schema';
commit;

