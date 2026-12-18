-- UAT fixed assets foundation only. No GL or operational backfill.
-- Existing accounts, journals, asset movements and registry remain unchanged.
insert into public.accounting_accounts(account_code,name_ar,name_en,parent_id,account_type,normal_balance,is_posting,is_active,is_contra)
select v.code,v.ar,v.en,p.id,v.typ,v.side,v.posting,true,v.contra
from (values
('1.2.02','الآلات وخطوط الإنتاج','Machinery and Production Lines','1.2','asset','debit',true,false),
('1.2.03','الأثاث والتجهيزات','Furniture and Fixtures','1.2','asset','debit',true,false),
('1.2.04','أجهزة الكمبيوتر','Computer Equipment','1.2','asset','debit',true,false),
('1.2.05','السيارات والمركبات','Vehicles','1.2','asset','debit',true,false),
('1.2.06','المباني والتحسينات','Buildings and Improvements','1.2','asset','debit',true,false),
('1.2.07','أصول تحت التجهيز','Assets Under Construction','1.2','asset','debit',true,false),
('1.2.08','الأراضي','Land','1.2','asset','debit',true,false),
('1.2.90','مجمع الإهلاك','Accumulated Depreciation','1.2','asset','credit',false,true),
('1.2.91','مجمع انخفاض قيمة الأصول','Accumulated Impairment','1.2','asset','credit',true,true),
('6.11','مصروف الإهلاك','Depreciation Expense','6','expense','debit',true,false),
('6.12','خسائر استبعاد الأصول','Asset Disposal Loss','6','expense','debit',true,false),
('6.13','خسائر انخفاض القيمة','Impairment Loss','6','expense','debit',true,false),
('4.5','أرباح استبعاد الأصول','Asset Disposal Gain','4','revenue','credit',true,false)
) v(code,ar,en,parent,typ,side,posting,contra) join public.accounting_accounts p on p.account_code=v.parent;
insert into public.accounting_accounts(account_code,name_ar,name_en,parent_id,account_type,normal_balance,is_posting,is_active,is_contra)
select '1.2.90.0'||v.n,'مجمع إهلاك '||v.ar,'Accumulated Depreciation - '||v.en,p.id,'asset','credit',true,true,true
from (values (1,'الأدوات والمعدات','Tools'),(2,'الآلات وخطوط الإنتاج','Machinery'),(3,'الأثاث والتجهيزات','Furniture'),(4,'أجهزة الكمبيوتر','Computers'),(5,'السيارات والمركبات','Vehicles'),(6,'المباني والتحسينات','Buildings')) v(n,ar,en)
cross join public.accounting_accounts p where p.account_code='1.2.90';
create table private.depreciation_profiles(
 id uuid primary key default gen_random_uuid(), name text not null check(length(btrim(name)) between 1 and 100),
 method text not null check(method in ('straight_line','declining_balance','none')),
 useful_life_months integer, annual_rate numeric(7,4), residual_percent numeric(7,4) not null default 0 check(residual_percent between 0 and 100),
 partial_month_policy text not null default 'actual_days' check(partial_month_policy='actual_days'),
 created_by uuid references public.profiles(id) on delete restrict, created_at timestamptz not null default now(), archived_at timestamptz,
 check((method='none' and useful_life_months is null and annual_rate is null and residual_percent=0) or (method='straight_line' and useful_life_months is not null and useful_life_months between 1 and 1200 and annual_rate is null) or (method='declining_balance' and useful_life_months is not null and useful_life_months between 1 and 1200 and annual_rate is not null and annual_rate>0 and annual_rate<=100))
);
create unique index depreciation_profiles_active_name_uq on private.depreciation_profiles(lower(btrim(name))) where archived_at is null;
create table private.fixed_asset_categories(
 id uuid primary key default gen_random_uuid(), code text not null unique check(length(btrim(code)) between 1 and 40),
 name text not null check(length(btrim(name)) between 1 and 100),
 cost_account_id uuid not null references public.accounting_accounts(id) on delete restrict,
 accumulated_depreciation_account_id uuid references public.accounting_accounts(id) on delete restrict,
 depreciation_expense_account_id uuid references public.accounting_accounts(id) on delete restrict,
 default_profile_id uuid not null references private.depreciation_profiles(id) on delete restrict,
 depreciable boolean not null, is_active boolean not null default true,
 created_by uuid references public.profiles(id) on delete restrict, created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
 check((depreciable and accumulated_depreciation_account_id is not null and depreciation_expense_account_id is not null) or (not depreciable and accumulated_depreciation_account_id is null and depreciation_expense_account_id is null)),
 check(cost_account_id is distinct from accumulated_depreciation_account_id)
);
create table private.fixed_assets(
 id uuid primary key default gen_random_uuid(),
 operational_asset_id uuid not null references public.assets(id) on delete restrict,
 category_id uuid not null references private.fixed_asset_categories(id) on delete restrict,
 depreciation_profile_id uuid not null references private.depreciation_profiles(id) on delete restrict,
 quantity numeric(18,4) not null check(quantity>0 and quantity<'Infinity'::numeric),
 category_snapshot jsonb not null, profile_snapshot jsonb not null,
 status text not null default 'draft' check(status in ('draft','archived')),
 notes text, command_id uuid not null unique, created_by uuid not null references public.profiles(id) on delete restrict,
 created_at timestamptz not null default now(), archived_at timestamptz, archived_by uuid references public.profiles(id) on delete restrict,
 check((status='draft' and archived_at is null and archived_by is null) or (status='archived' and archived_at is not null and archived_by is not null))
);
create index fixed_assets_operational_idx on private.fixed_assets(operational_asset_id);
create index fixed_assets_category_idx on private.fixed_assets(category_id);
create index fixed_assets_profile_idx on private.fixed_assets(depreciation_profile_id);
create index fixed_asset_categories_profile_idx on private.fixed_asset_categories(default_profile_id);
create index fixed_asset_categories_cost_idx on private.fixed_asset_categories(cost_account_id);
create index fixed_asset_categories_accum_idx on private.fixed_asset_categories(accumulated_depreciation_account_id);
create index fixed_asset_categories_expense_idx on private.fixed_asset_categories(depreciation_expense_account_id);
alter table private.depreciation_profiles enable row level security;
alter table private.fixed_asset_categories enable row level security;
alter table private.fixed_assets enable row level security;
revoke all on private.depreciation_profiles,private.fixed_asset_categories,private.fixed_assets from public,anon,authenticated;
insert into private.depreciation_profiles(name,method,useful_life_months) values
('الأدوات والمعدات – 5 سنوات','straight_line',60),
('الآلات – 10 سنوات','straight_line',120),
('الأثاث – 5 سنوات','straight_line',60),
('الكمبيوتر – 3 سنوات','straight_line',36),
('السيارات – 5 سنوات','straight_line',60),
('المباني – 20 سنة','straight_line',240),
('الأراضي – دون إهلاك','none',null);
insert into private.fixed_asset_categories(code,name,cost_account_id,accumulated_depreciation_account_id,depreciation_expense_account_id,default_profile_id,depreciable)
select v.code,v.name,c.id,a.id,case when v.dep then e.id end,p.id,v.dep
from (values
('TOOLS','الأدوات والمعدات','1.2.01','1.2.90.01','الأدوات والمعدات – 5 سنوات',true),
('MACHINERY','الآلات وخطوط الإنتاج','1.2.02','1.2.90.02','الآلات – 10 سنوات',true),
('FURNITURE','الأثاث والتجهيزات','1.2.03','1.2.90.03','الأثاث – 5 سنوات',true),
('COMPUTERS','أجهزة الكمبيوتر','1.2.04','1.2.90.04','الكمبيوتر – 3 سنوات',true),
('VEHICLES','السيارات والمركبات','1.2.05','1.2.90.05','السيارات – 5 سنوات',true),
('BUILDINGS','المباني والتحسينات','1.2.06','1.2.90.06','المباني – 20 سنة',true),
('LAND','الأراضي','1.2.08',null,'الأراضي – دون إهلاك',false)
) v(code,name,cost,accum,profile,dep)
join public.accounting_accounts c on c.account_code=v.cost
left join public.accounting_accounts a on a.account_code=v.accum
join public.accounting_accounts e on e.account_code='6.11'
join private.depreciation_profiles p on p.name=v.profile;
create function private.fixed_asset_access(write_access boolean default false) returns boolean language sql stable security definer set search_path='' as $$
 select auth.uid() is not null and public.is_current_profile_active()
 and public.current_identity_role() in ('owner','manager','accountant')
 and public.has_permission('assets_view') and private.accounting_permission_allowed('accounting_view')
 and (not write_access or (public.has_permission('assets_manage') and private.accounting_permission_allowed('accounting_accounts_manage')))
$$;
create function private.fixed_asset_validate_category(c private.fixed_asset_categories,p private.depreciation_profiles) returns void language plpgsql stable set search_path='' as $$
begin
 if not c.is_active or p.archived_at is not null or (c.depreciable and p.method='none') or (not c.depreciable and p.method<>'none') then raise exception using errcode='23514',message='Incompatible or inactive depreciation profile/category';end if;
 if not exists(select 1 from public.accounting_accounts a join public.accounting_accounts parent on parent.id=a.parent_id where a.id=c.cost_account_id and a.account_type='asset' and not a.is_contra and a.is_active and a.is_posting and parent.account_code='1.2' and parent.is_active and a.account_code not in ('1.2.07','1.2.91') and (c.depreciable=(a.account_code<>'1.2.08'))) then raise exception using errcode='23514',message='Invalid fixed asset cost account';end if;
 if c.depreciable and (not exists(select 1 from public.accounting_accounts a join public.accounting_accounts parent on parent.id=a.parent_id where a.id=c.accumulated_depreciation_account_id and a.account_type='asset' and a.is_contra and a.normal_balance='credit' and a.is_active and a.is_posting and parent.account_code='1.2.90' and parent.is_active) or not exists(select 1 from public.accounting_accounts a where a.id=c.depreciation_expense_account_id and a.account_code='6.11' and a.is_active and a.is_posting and a.account_type='expense' and not a.is_contra)) then raise exception using errcode='23514',message='Invalid depreciation account mapping';end if;
end $$;
create function public.get_fixed_asset_foundation() returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if not private.fixed_asset_access(false) then raise exception using errcode='42501',message='Fixed asset financial permission required';end if;
 return jsonb_build_object('can_manage',private.fixed_asset_access(true),
 'profiles',coalesce((select jsonb_agg(to_jsonb(p) order by p.name) from private.depreciation_profiles p),'[]'::jsonb),
 'categories',coalesce((select jsonb_agg(to_jsonb(c)||jsonb_build_object('cost_code',a.account_code,'accum_code',b.account_code,'expense_code',e.account_code) order by c.code) from private.fixed_asset_categories c join public.accounting_accounts a on a.id=c.cost_account_id left join public.accounting_accounts b on b.id=c.accumulated_depreciation_account_id left join public.accounting_accounts e on e.id=c.depreciation_expense_account_id),'[]'::jsonb),
 'drafts',coalesce((select jsonb_agg(to_jsonb(f)||jsonb_build_object('asset_code',a.asset_code,'asset_name',a.name) order by f.created_at desc) from private.fixed_assets f join public.assets a on a.id=f.operational_asset_id),'[]'::jsonb),
 'operational_assets',coalesce((select jsonb_agg(jsonb_build_object('id',a.id,'code',a.asset_code,'name',a.name,'quantity',a.total_quantity,'tracking_mode',a.tracking_mode,'remaining',greatest(a.total_quantity-coalesce((select sum(f.quantity) from private.fixed_assets f where f.operational_asset_id=a.id and f.status='draft'),0),0)) order by a.asset_code) from public.assets a where a.total_quantity>0 and a.operational_status not in ('retired','lost','stolen')),'[]'::jsonb),
 'accounts',coalesce((select jsonb_agg(jsonb_build_object('id',a.id,'code',a.account_code,'name',a.name_ar,'contra',a.is_contra) order by a.account_code) from public.accounting_accounts a where a.is_active and a.is_posting and (a.account_code like '1.2.%' or a.account_code='6.11')),'[]'::jsonb));
end $$;
create function public.create_depreciation_profile(profile_name text, depreciation_method text, life_months integer, declining_rate numeric, residual_pct numeric default 0) returns uuid language plpgsql security definer set search_path='' as $$
declare p private.depreciation_profiles%rowtype;
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 if coalesce(declining_rate,0)::text in ('NaN','Infinity','-Infinity') or coalesce(residual_pct,0)::text in ('NaN','Infinity','-Infinity') then raise exception using errcode='22023',message='Invalid depreciation estimate';end if;
 insert into private.depreciation_profiles(name,method,useful_life_months,annual_rate,residual_percent,created_by) values(btrim(profile_name),depreciation_method,life_months,declining_rate,residual_pct,auth.uid()) returning * into p;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('depreciation_profiles',p.id::text,'fixed_asset_profile_created',auth.uid(),to_jsonb(p));return p.id;
end $$;
create function public.archive_depreciation_profile(profile_id uuid) returns void language plpgsql security definer set search_path='' as $$
declare p private.depreciation_profiles%rowtype; q private.depreciation_profiles%rowtype;
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 select * into p from private.depreciation_profiles where id=profile_id for update;if not found then raise exception 'Profile not found';end if;
 if p.archived_at is not null then return;end if;
 if exists(select 1 from private.fixed_asset_categories c where c.default_profile_id=p.id and c.is_active) then raise exception using errcode='23514',message='Profile is used by an active category';end if;
 update private.depreciation_profiles set archived_at=now() where id=p.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('depreciation_profiles',p.id::text,'fixed_asset_profile_archived',auth.uid(),to_jsonb(p),to_jsonb(q));
end $$;
create function public.save_fixed_asset_category(target_id uuid, category_code text, category_name text, cost_account uuid, accumulated_account uuid, expense_account uuid, default_profile uuid, depreciable_value boolean) returns uuid language plpgsql security definer set search_path='' as $$
declare c private.fixed_asset_categories%rowtype; oldc private.fixed_asset_categories%rowtype; p private.depreciation_profiles%rowtype;
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 select * into p from private.depreciation_profiles where id=default_profile for share;if not found then raise exception 'Profile not found';end if;
 if target_id is null then
 insert into private.fixed_asset_categories(code,name,cost_account_id,accumulated_depreciation_account_id,depreciation_expense_account_id,default_profile_id,depreciable,created_by) values(upper(btrim(category_code)),btrim(category_name),cost_account,accumulated_account,expense_account,default_profile,depreciable_value,auth.uid()) returning * into c;
 else
 select * into oldc from private.fixed_asset_categories where id=target_id for update;if not found then raise exception 'Category not found';end if;
 -- Keep accounting identity and mapping immutable once used; default profile can change prospectively.
 if exists(select 1 from private.fixed_assets f where f.category_id=target_id) and (oldc.cost_account_id is distinct from cost_account or oldc.accumulated_depreciation_account_id is distinct from accumulated_account or oldc.depreciation_expense_account_id is distinct from expense_account or oldc.depreciable is distinct from depreciable_value or oldc.code is distinct from upper(btrim(category_code))) then raise exception using errcode='23514',message='Used category accounting mapping is immutable';end if;
 update private.fixed_asset_categories set code=upper(btrim(category_code)),name=btrim(category_name),cost_account_id=cost_account,accumulated_depreciation_account_id=accumulated_account,depreciation_expense_account_id=expense_account,default_profile_id=default_profile,depreciable=depreciable_value,updated_at=now() where id=target_id returning * into c;
 end if;
 perform private.fixed_asset_validate_category(c,p);
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_asset_categories',c.id::text,'fixed_asset_category_saved',auth.uid(),case when target_id is not null then to_jsonb(oldc) end,to_jsonb(c));return c.id;
end $$;
create function public.prepare_fixed_asset_draft(target_asset uuid,target_category uuid,target_profile uuid,asset_quantity numeric,draft_notes text,command_id uuid) returns uuid language plpgsql security definer set search_path='' as $$
declare a public.assets%rowtype; c private.fixed_asset_categories%rowtype; p private.depreciation_profiles%rowtype; f private.fixed_assets%rowtype; used numeric;
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 if command_id is null or asset_quantity is null or asset_quantity::text in ('NaN','Infinity','-Infinity') or asset_quantity<=0 or asset_quantity<>round(asset_quantity,4) then raise exception using errcode='22023',message='Invalid fixed asset quantity or command';end if;
 perform pg_advisory_xact_lock(hashtextextended(command_id::text,0));
 select * into f from private.fixed_assets z where z.command_id=prepare_fixed_asset_draft.command_id;
 if found then if f.operational_asset_id is distinct from target_asset or f.category_id is distinct from target_category or f.depreciation_profile_id is distinct from target_profile or f.quantity is distinct from asset_quantity or f.notes is distinct from nullif(btrim(draft_notes),'') then raise exception using errcode='23514',message='Command already used with different draft';end if;return f.id;end if;
 select * into a from public.assets where id=target_asset for update;if not found or a.operational_status in ('retired','lost','stolen') then raise exception using errcode='23514',message='Eligible operational asset required';end if;
 select * into c from private.fixed_asset_categories where id=target_category for share;if not found then raise exception 'Category not found';end if;
 select * into p from private.depreciation_profiles where id=target_profile for share;if not found then raise exception 'Profile not found';end if;perform private.fixed_asset_validate_category(c,p);
 select coalesce(sum(z.quantity),0) into used from private.fixed_assets z where z.operational_asset_id=a.id and z.status='draft';
 if used+asset_quantity>a.total_quantity or (a.tracking_mode='serialized' and asset_quantity<>1) then raise exception using errcode='23514',message='Fixed asset quantity exceeds operational balance';end if;
 insert into private.fixed_assets(operational_asset_id,category_id,depreciation_profile_id,quantity,category_snapshot,profile_snapshot,notes,command_id,created_by)
 values(a.id,c.id,p.id,asset_quantity,to_jsonb(c),to_jsonb(p),nullif(btrim(draft_notes),''),command_id,auth.uid()) returning * into f;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('fixed_assets',f.id::text,'fixed_asset_draft_prepared',auth.uid(),to_jsonb(f));return f.id;
end $$;
create function public.archive_fixed_asset_draft(draft_id uuid,reason text) returns void language plpgsql security definer set search_path='' as $$
declare f private.fixed_assets%rowtype; q private.fixed_assets%rowtype;
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 if nullif(btrim(reason),'') is null then raise exception using errcode='22023',message='Archive reason required';end if;
 select * into f from private.fixed_assets where id=draft_id for update;if not found then raise exception 'Draft not found';end if;if f.status='archived' then return;end if;
 update private.fixed_assets set status='archived',archived_at=now(),archived_by=auth.uid() where id=f.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_assets',f.id::text,'fixed_asset_draft_archived',auth.uid(),to_jsonb(f),to_jsonb(q)||jsonb_build_object('archive_reason',btrim(reason)));
end $$;
revoke all on function private.fixed_asset_access(boolean),private.fixed_asset_validate_category(private.fixed_asset_categories,private.depreciation_profiles) from public,anon,authenticated;
revoke all on function public.get_fixed_asset_foundation(),public.create_depreciation_profile(text,text,integer,numeric,numeric),public.archive_depreciation_profile(uuid),public.save_fixed_asset_category(uuid,text,text,uuid,uuid,uuid,uuid,boolean),public.prepare_fixed_asset_draft(uuid,uuid,uuid,numeric,text,uuid),public.archive_fixed_asset_draft(uuid,text) from public,anon,authenticated;
grant execute on function public.get_fixed_asset_foundation(),public.create_depreciation_profile(text,text,integer,numeric,numeric),public.archive_depreciation_profile(uuid),public.save_fixed_asset_category(uuid,text,text,uuid,uuid,uuid,uuid,boolean),public.prepare_fixed_asset_draft(uuid,uuid,uuid,numeric,text,uuid),public.archive_fixed_asset_draft(uuid,text) to authenticated;
-- System-generated asset expenses must not become ordinary cash expense choices.
create or replace function private.manual_expense_posting_accounts() returns table(id uuid,account_code text,name_ar text,name_en text) language sql stable security definer set search_path='' as $$
with recursive tree as (
 select a.id,a.account_code,a.name_ar,a.name_en,a.account_type,a.is_posting,a.is_contra,array[a.id] path from public.accounting_accounts a where a.account_code='6' and a.is_active
 union all select a.id,a.account_code,a.name_ar,a.name_en,a.account_type,a.is_posting,a.is_contra,t.path||a.id from public.accounting_accounts a join tree t on a.parent_id=t.id where a.is_active and not a.id=any(t.path)
)
select t.id,t.account_code,t.name_ar,t.name_en from tree t
where t.account_type='expense' and t.is_posting and not t.is_contra
and t.account_code not in ('6.11','6.12','6.13')
and not exists(select 1 from public.accounting_accounts c where c.parent_id=t.id)
and not exists(select 1 from public.accounting_account_mappings m where m.account_id=t.id and m.is_active and m.mapping_key in ('payroll_expense','daily_labor_expense','production_labor_clearing','production_overhead_clearing','production_cost_variance'))
order by t.account_code
$$;
notify pgrst,'reload schema';
