begin;
create table private.project_quotations (
 id uuid primary key default gen_random_uuid(),
 project_id uuid not null references public.projects(id) on delete restrict,
 budget_version_id uuid not null references public.project_budget_versions(id) on delete restrict,
 version_no integer not null check(version_no>0),
 quotation_number text not null unique,
 customer_id uuid not null references public.customers(id) on delete restrict,
 customer_name text not null,
 project_name text not null,
 project_code text not null,
 location text,
 delivery_date date,
 currency text not null,
 estimated_cost numeric(18,2) not null check(estimated_cost>0),
 budget_price numeric(18,2) not null check(budget_price>0),
 sale_price numeric(18,2) not null check(sale_price>0),
 price_reason text,
 tax_rate numeric(7,4) not null check(tax_rate between 0 and 100),
 tax_amount numeric(18,2) generated always as (round(sale_price*tax_rate/100,2)) stored,
 total_amount numeric(18,2) generated always as (sale_price+round(sale_price*tax_rate/100,2)) stored,
 scope_text text not null check(length(btrim(scope_text))>=5),
 payment_terms text not null check(length(btrim(payment_terms))>=5),
 deposit_pct numeric(7,4) not null check(deposit_pct between 0 and 100),
 valid_until date not null,
 status text not null default 'draft' check(status in ('draft','approved','sent','accepted','declined','withdrawn','contracted')),
 created_by uuid not null references public.profiles(id),
 created_at timestamptz not null default now(),
 unique(project_id,version_no)
);
create unique index project_quotation_one_open on private.project_quotations(project_id) where status in ('draft','approved','sent','accepted','contracted');
create table private.project_quotation_events(
 id uuid primary key default gen_random_uuid(),
 quotation_id uuid not null references private.project_quotations(id) on delete restrict,
 event_type text not null,
 reason text not null,
 actor_id uuid not null references public.profiles(id),
 occurred_at timestamptz not null default now(),
 unique(quotation_id,event_type)
);
create table private.project_contracts(
 id uuid primary key default gen_random_uuid(),
 project_id uuid not null unique references public.projects(id) on delete restrict,
 quotation_id uuid not null unique references private.project_quotations(id) on delete restrict,
 contract_number text not null unique,
 signed_reference text not null check(length(btrim(signed_reference))>=3),
 signed_date date not null,
 created_by uuid not null references public.profiles(id),
 created_at timestamptz not null default now()
);
alter table private.project_quotations enable row level security;
alter table private.project_quotation_events enable row level security;
alter table private.project_contracts enable row level security;
revoke all on private.project_quotations,private.project_quotation_events,private.project_contracts from public,anon,authenticated;
create function private.project_commercial_allowed(target_project uuid, action_name text)
returns boolean language sql stable security definer set search_path to '' as $fn$
 select auth.uid() is not null and private.project_can_view(target_project) and private.project_has_permission('project_financials_view') and private.project_budget_has_permission('project_budget_view_financials') and
 case action_name when 'view' then true
 when 'create' then private.project_budget_has_permission('project_budget_create') and private.project_can_manage(target_project,'projects_edit')
 when 'approve' then public.current_identity_role() in ('owner','manager') and private.project_budget_has_permission('project_budget_approve')
 when 'contract' then public.current_identity_role() in ('owner','manager') and private.project_budget_has_permission('project_budget_approve')
 else false end
$fn$;
create function private.project_commercial_guard()
returns trigger language plpgsql security definer set search_path to '' as $fn$
begin
 if new.customer_id is distinct from old.customer_id and exists(select 1 from private.project_quotations q where q.project_id=old.id and q.status in ('draft','approved','sent','accepted','contracted')) then raise exception 'Project customer locked by active quotation or contract';end if;
 if new.lifecycle='cancelled' and old.lifecycle is distinct from new.lifecycle and exists(select 1 from private.project_contracts c where c.project_id=old.id) then raise exception 'Contracted project requires formal contract cancellation';end if;
 return new;
end $fn$;
create trigger project_commercial_guard before update of customer_id,lifecycle on public.projects for each row execute function private.project_commercial_guard();
create function public.get_project_commercial(target_project uuid)
returns jsonb language plpgsql stable security definer set search_path to '' as $fn$
begin
 if not private.project_commercial_allowed(target_project,'view') then raise exception using errcode='42501',message='Project commercial access required';end if;
 return jsonb_build_object(
 'today',current_date,
 'budget',(select jsonb_build_object('id',b.id,'version_no',b.version_number,'currency',b.currency,'estimated_cost',b.expected_total_cost,'target_price',b.target_sale_price) from public.project_budget_versions b where b.project_id=target_project and b.status='approved' and b.expected_total_cost>0 and b.target_sale_price>0 order by b.version_number desc limit 1),
 'quotations',coalesce((select jsonb_agg(to_jsonb(q) order by q.version_no desc) from private.project_quotations q where q.project_id=target_project),'[]'::jsonb),
 'events',coalesce((select jsonb_agg(to_jsonb(e) order by e.occurred_at,e.id) from private.project_quotation_events e join private.project_quotations q on q.id=e.quotation_id where q.project_id=target_project),'[]'::jsonb),
 'contract',(select to_jsonb(c) from private.project_contracts c where c.project_id=target_project),
 'capabilities',jsonb_build_object('create',private.project_commercial_allowed(target_project,'create'),'approve',private.project_commercial_allowed(target_project,'approve'),'contract',private.project_commercial_allowed(target_project,'contract'))
 );
end $fn$;
create function public.create_project_quotation(target_project uuid,target_budget uuid,quoted_price numeric,tax_pct numeric,valid_through date,customer_scope text,terms text,advance_pct numeric,price_change_reason text,command_id uuid)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare p public.projects%rowtype;b public.project_budget_versions%rowtype;q private.project_quotations%rowtype;customer_name text; v integer; actor uuid:=auth.uid(); price numeric;
begin
 if not private.project_commercial_allowed(target_project,'create') then raise exception using errcode='42501',message='Project quotation create access required';end if;
 if command_id is null or valid_through is null or length(btrim(coalesce(customer_scope,''))) not between 5 and 8000 or length(btrim(coalesce(terms,''))) not between 5 and 4000 or tax_pct is null or tax_pct::text in ('NaN','Infinity','-Infinity') or tax_pct<0 or tax_pct>100 or tax_pct<>round(tax_pct,4) or advance_pct is null or advance_pct::text in ('NaN','Infinity','-Infinity') or advance_pct<0 or advance_pct>100 or advance_pct<>round(advance_pct,4) or (quoted_price is not null and (quoted_price::text in ('NaN','Infinity','-Infinity') or quoted_price<=0 or quoted_price<>round(quoted_price,2) or quoted_price>999999999999)) then raise exception 'Valid quotation scope, price, tax, payment terms and validity required';end if;
 -- Lock budget before project, consistent with approve_project_budget.
 select * into b from public.project_budget_versions where id=target_budget and project_id=target_project for update;
 if not found then raise exception 'Approved project budget required';end if;
 select * into p from public.projects where id=target_project for update;
 if not found then raise exception 'Project not found';end if;
 price:=coalesce(quoted_price,b.target_sale_price);
 select * into q from private.project_quotations where id=command_id;
 if found then
   if q.project_id=target_project and q.budget_version_id=target_budget and q.created_by=actor and q.sale_price=price and q.tax_rate=tax_pct and q.valid_until=valid_through and q.scope_text=btrim(customer_scope) and q.payment_terms=btrim(terms) and q.deposit_pct=advance_pct and q.price_reason is not distinct from nullif(btrim(price_change_reason),'') then return to_jsonb(q);end if;
   raise exception 'Quotation command already used';
 end if;
 if p.lifecycle not in ('draft','planning','ready_for_activation','active','on_hold') then raise exception 'Open project required for commercial changes';end if;
 if b.status<>'approved' or b.expected_total_cost<=0 or b.target_sale_price<=0 or not exists(select 1 from public.project_budget_items i where i.budget_version_id=b.id and i.total_with_waste>0) then raise exception 'Approved project budget required';end if;
 select c.name into customer_name from public.customers c where c.id=p.customer_id and c.archived_at is null;
 if customer_name is null then raise exception 'Active project customer required';end if;
 if valid_through<current_date then raise exception 'Quotation validity cannot be in the past';end if;
 if price<>b.target_sale_price and length(btrim(coalesce(price_change_reason,'')))<5 then raise exception 'Quotation price override reason required';end if;
 if exists(select 1 from private.project_quotations x where x.project_id=p.id and x.status in ('draft','approved','sent','accepted','contracted')) then raise exception 'Resolve the existing quotation before creating a new version';end if;
 select coalesce(max(version_no),0)+1 into v from private.project_quotations where project_id=p.id;
 insert into private.project_quotations(id,project_id,budget_version_id,version_no,quotation_number,customer_id,customer_name,project_name,project_code,location,delivery_date,currency,estimated_cost,budget_price,sale_price,price_reason,tax_rate,scope_text,payment_terms,deposit_pct,valid_until,created_by)
 values(command_id,p.id,b.id,v,'QT-'||p.project_code||'-'||lpad(v::text,3,'0'),p.customer_id,customer_name,p.project_name,p.project_code,p.location,p.delivery_date,b.currency,b.expected_total_cost,b.target_sale_price,price,nullif(btrim(price_change_reason),''),tax_pct,btrim(customer_scope),btrim(terms),advance_pct,valid_through,actor) returning * into q;
 insert into private.project_quotation_events(quotation_id,event_type,reason,actor_id) values(q.id,'draft','إنشاء عرض سعر من ميزانية معتمدة',actor);
 perform private.project_budget_activity(p.id,'quotation_created','تم إنشاء عرض سعر',jsonb_build_object('quotation_id',q.id,'quotation_number',q.quotation_number));
 return to_jsonb(q);
end $fn$;
create function public.advance_project_quotation(target_quotation uuid,target_status text,decision_reason text)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare q private.project_quotations%rowtype;p public.projects%rowtype; actor uuid:=auth.uid(); pid uuid; bstatus text;
begin
 select project_id into pid from private.project_quotations where id=target_quotation;
 if not private.project_commercial_allowed(pid,case when target_status in ('approved','accepted','declined','withdrawn') then 'approve' else 'create' end) then raise exception using errcode='42501',message='Project quotation decision access required';end if;
 if target_status is null or target_status not in ('approved','sent','accepted','declined','withdrawn') or length(btrim(coalesce(decision_reason,''))) not between 3 and 2000 then raise exception 'Documented quotation decision required';end if;
 select * into p from public.projects where id=pid for update;
 select * into q from private.project_quotations where id=target_quotation for update;
 if not found then raise exception 'Quotation not found';end if;
 if q.status=target_status then return to_jsonb(q);end if;
 if p.lifecycle not in ('draft','planning','ready_for_activation','active','on_hold') then raise exception 'Open project required for commercial changes';end if;
 if not ((q.status='draft' and target_status in ('approved','withdrawn')) or (q.status='approved' and target_status in ('sent','withdrawn')) or (q.status='sent' and target_status in ('accepted','declined','withdrawn'))) then raise exception 'Invalid quotation status transition';end if;
 if target_status in ('approved','sent','accepted') and q.valid_until<current_date then raise exception 'Quotation has expired';end if;
 if target_status in ('approved','sent','accepted') and (p.customer_id is distinct from q.customer_id or not exists(select 1 from public.customers c where c.id=q.customer_id and c.archived_at is null)) then raise exception 'Active project customer required';end if;
 if target_status in ('approved','sent') and not exists(select 1 from public.project_budget_versions b where b.id=q.budget_version_id and b.status='approved') then raise exception 'Quotation budget has been superseded';end if;
 update private.project_quotations set status=target_status where id=q.id returning * into q;
 insert into private.project_quotation_events(quotation_id,event_type,reason,actor_id) values(q.id,target_status,btrim(decision_reason),actor);
 perform private.project_budget_activity(pid,'quotation_'||target_status,'تحديث حالة عرض السعر',jsonb_build_object('quotation_id',q.id,'quotation_number',q.quotation_number,'status',target_status));
 return to_jsonb(q);
end $fn$;
create function public.confirm_project_contract(target_quotation uuid,signed_reference text,signed_date date)
returns jsonb language plpgsql security definer set search_path to '' as $fn$
declare q private.project_quotations%rowtype;p public.projects%rowtype;c private.project_contracts%rowtype;pid uuid;actor uuid:=auth.uid();accepted_on date;
begin
 select project_id into pid from private.project_quotations where id=target_quotation;
 if not private.project_commercial_allowed(pid,'contract') then raise exception using errcode='42501',message='Project contract approval access required';end if;
 if length(btrim(coalesce(signed_reference,''))) not between 3 and 2000 or signed_date is null or signed_date>current_date then raise exception 'Signed contract reference and valid date required';end if;
 select * into p from public.projects where id=pid for update;
 select * into q from private.project_quotations where id=target_quotation for update;
 select * into c from private.project_contracts where project_id=pid;
 if found then
   if c.quotation_id=q.id and c.signed_reference=btrim($2) and c.signed_date=$3 then return to_jsonb(c);end if;
   raise exception 'Project already has a contract';
 end if;
 if p.lifecycle not in ('draft','planning','ready_for_activation','active','on_hold') then raise exception 'Open project required for commercial changes';end if;
 if q.status is distinct from 'accepted' then raise exception 'Customer accepted quotation required';end if;
 select e.occurred_at::date into accepted_on from private.project_quotation_events e where e.quotation_id=q.id and e.event_type='accepted';
 if accepted_on is null or signed_date<accepted_on then raise exception 'Contract date cannot precede recorded customer acceptance';end if;
 if p.customer_id is distinct from q.customer_id or not exists(select 1 from public.customers c2 where c2.id=q.customer_id and c2.archived_at is null) then raise exception 'Active project customer required';end if;
 insert into private.project_contracts(project_id,quotation_id,contract_number,signed_reference,signed_date,created_by) values(pid,q.id,'CT-'||q.quotation_number,btrim($2),$3,actor) returning * into c;
 update private.project_quotations set status='contracted' where id=q.id;
 insert into private.project_quotation_events(quotation_id,event_type,reason,actor_id) values(q.id,'contracted',btrim($2),actor);
 perform private.project_budget_activity(pid,'contract_confirmed','تم توثيق التعاقد',jsonb_build_object('contract_id',c.id,'contract_number',c.contract_number,'quotation_id',q.id));
 return to_jsonb(c);
end $fn$;
revoke all on function private.project_commercial_allowed(uuid,text),private.project_commercial_guard() from public,anon,authenticated;
revoke all on function public.get_project_commercial(uuid) from public,anon;
grant execute on function public.get_project_commercial(uuid) to authenticated;
revoke all on function public.create_project_quotation(uuid,uuid,numeric,numeric,date,text,text,numeric,text,uuid) from public,anon;
grant execute on function public.create_project_quotation(uuid,uuid,numeric,numeric,date,text,text,numeric,text,uuid) to authenticated;
revoke all on function public.advance_project_quotation(uuid,text,text) from public,anon;
grant execute on function public.advance_project_quotation(uuid,text,text) to authenticated;
revoke all on function public.confirm_project_contract(uuid,text,date) from public,anon;
grant execute on function public.confirm_project_contract(uuid,text,date) to authenticated;
commit;