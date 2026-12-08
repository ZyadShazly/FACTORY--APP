-- UAT only: one fully matched base-currency asset acquisition per prepared financial unit.
-- Native procurement documents, no inventory posting. Existing rows unchanged.
alter table private.fixed_assets drop constraint fixed_assets_status_check, drop constraint fixed_assets_check;
alter table private.fixed_assets add constraint fixed_assets_status_check check(status in ('draft','archived','cip','active')),
 add constraint fixed_assets_check check((status in ('draft','cip','active') and archived_at is null and archived_by is null) or (status='archived' and archived_at is not null and archived_by is not null));
create table private.asset_capitalizations(
 id uuid primary key default gen_random_uuid(), fixed_asset_id uuid not null unique references private.fixed_assets(id) on delete restrict,
 source_kind text not null check(source_kind in ('purchase','opening')),
 request_payload jsonb not null, source_reference text not null check(length(btrim(source_reference)) between 1 and 200),
 gross_cost numeric(18,2) not null check(gross_cost>0 and gross_cost<'Infinity'::numeric),
 recoverable_vat numeric(18,2) not null default 0 check(recoverable_vat>=0 and recoverable_vat<'Infinity'::numeric),
 opening_accumulated numeric(18,2) not null default 0 check(opening_accumulated>=0 and opening_accumulated<=gross_cost),
 residual_amount numeric(18,2) not null check(residual_amount>=0 and residual_amount<=gross_cost),
 recognition_date date not null, in_service_date date, purchase_order_id uuid unique references public.purchase_orders(id) on delete restrict,
 purchase_order_item_id uuid unique references public.purchase_order_items(id) on delete restrict,
 goods_receipt_id uuid unique references public.goods_receipts(id) on delete restrict,
 goods_receipt_item_id uuid unique references public.goods_receipt_items(id) on delete restrict,
 supplier_invoice_id uuid unique references public.supplier_invoices(id) on delete restrict,
 supplier_payment_id uuid unique references public.supplier_payments(id) on delete restrict,
 supplier_id uuid references public.suppliers(id) on delete restrict,
 payment_account_id uuid references public.accounting_accounts(id) on delete restrict,
 recognition_journal_id uuid unique references public.accounting_journal_entries(id) on delete restrict,
 invoice_journal_id uuid unique references public.accounting_journal_entries(id) on delete restrict,
 readiness_journal_id uuid unique references public.accounting_journal_entries(id) on delete restrict,
 created_by uuid not null references public.profiles(id) on delete restrict, created_at timestamptz not null default now(),
 ready_by uuid references public.profiles(id) on delete restrict, ready_at timestamptz,
 check((source_kind='opening' and purchase_order_id is null and supplier_id is null and recoverable_vat=0 and in_service_date is not null) or (source_kind='purchase' and opening_accumulated=0 and supplier_id is not null)),
 check(opening_accumulated<=gross_cost-residual_amount)
);
create unique index asset_opening_reference_uq on private.asset_capitalizations(lower(btrim(source_reference))) where source_kind='opening';
create index asset_capitalizations_supplier_idx on private.asset_capitalizations(supplier_id);
alter table private.asset_capitalizations enable row level security;
revoke all on private.asset_capitalizations from public,anon,authenticated;
CREATE OR REPLACE FUNCTION public.archive_fixed_asset_draft(draft_id uuid, reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare f private.fixed_assets%rowtype; q private.fixed_assets%rowtype;
begin
 if not private.fixed_asset_access(true) then raise exception using errcode='42501',message='Fixed asset management permission required';end if;
 if nullif(btrim(reason),'') is null then raise exception using errcode='22023',message='Archive reason required';end if;
 select * into f from private.fixed_assets where id=draft_id for update;if not found then raise exception 'Draft not found';end if;if f.status='archived' then return;end if;if f.status<>'draft' then raise exception using errcode='23514',message='Recognized fixed asset cannot be archived';end if;
 update private.fixed_assets set status='archived',archived_at=now(),archived_by=auth.uid() where id=f.id returning * into q;
 insert into public.audit_log(table_name,record_id,action,actor_id,old_data,new_data) values('fixed_assets',f.id::text,'fixed_asset_draft_archived',auth.uid(),to_jsonb(f),to_jsonb(q)||jsonb_build_object('archive_reason',btrim(reason)));
end $function$
;

CREATE OR REPLACE FUNCTION public.get_fixed_asset_foundation()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
 if not private.fixed_asset_access(false) then raise exception using errcode='42501',message='Fixed asset financial permission required';end if;
 return jsonb_build_object('can_manage',private.fixed_asset_access(true),
 'profiles',coalesce((select jsonb_agg(to_jsonb(p) order by p.name) from private.depreciation_profiles p),'[]'::jsonb),
 'categories',coalesce((select jsonb_agg(to_jsonb(c)||jsonb_build_object('cost_code',a.account_code,'accum_code',b.account_code,'expense_code',e.account_code) order by c.code) from private.fixed_asset_categories c join public.accounting_accounts a on a.id=c.cost_account_id left join public.accounting_accounts b on b.id=c.accumulated_depreciation_account_id left join public.accounting_accounts e on e.id=c.depreciation_expense_account_id),'[]'::jsonb),
 'drafts',coalesce((select jsonb_agg(to_jsonb(f)||jsonb_build_object('asset_code',a.asset_code,'asset_name',a.name) order by f.created_at desc) from private.fixed_assets f join public.assets a on a.id=f.operational_asset_id),'[]'::jsonb),
 'operational_assets',coalesce((select jsonb_agg(jsonb_build_object('id',a.id,'code',a.asset_code,'name',a.name,'quantity',a.total_quantity,'tracking_mode',a.tracking_mode,'remaining',greatest(a.total_quantity-coalesce((select sum(f.quantity) from private.fixed_assets f where f.operational_asset_id=a.id and f.status<>'archived'),0),0)) order by a.asset_code) from public.assets a where a.total_quantity>0 and a.operational_status not in ('retired','lost','stolen')),'[]'::jsonb),
 'accounts',coalesce((select jsonb_agg(jsonb_build_object('id',a.id,'code',a.account_code,'name',a.name_ar,'contra',a.is_contra) order by a.account_code) from public.accounting_accounts a where a.is_active and a.is_posting and (a.account_code like '1.2.%' or a.account_code='6.11')),'[]'::jsonb));
end $function$
;

CREATE OR REPLACE FUNCTION public.prepare_fixed_asset_draft(target_asset uuid, target_category uuid, target_profile uuid, asset_quantity numeric, draft_notes text, command_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
 select coalesce(sum(z.quantity),0) into used from private.fixed_assets z where z.operational_asset_id=a.id and z.status<>'archived';
 if used+asset_quantity>a.total_quantity or (a.tracking_mode='serialized' and asset_quantity<>1) then raise exception using errcode='23514',message='Fixed asset quantity exceeds operational balance';end if;
 insert into private.fixed_assets(operational_asset_id,category_id,depreciation_profile_id,quantity,category_snapshot,profile_snapshot,notes,command_id,created_by)
 values(a.id,c.id,p.id,asset_quantity,to_jsonb(c),to_jsonb(p),nullif(btrim(draft_notes),''),command_id,auth.uid()) returning * into f;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('fixed_assets',f.id::text,'fixed_asset_draft_prepared',auth.uid(),to_jsonb(f));return f.id;
end $function$
;

create function private.fixed_asset_post_allowed() returns boolean language sql stable security definer set search_path='' as $$
select private.fixed_asset_access(true) and public.current_identity_role() in ('owner','manager') and private.accounting_permission_allowed('accounting_journal_post')
$$;
create function private.fixed_asset_posting_account(code_value text,expected_type text,contra_value boolean) returns uuid language plpgsql stable set search_path='' as $$
declare a public.accounting_accounts%rowtype;
begin select * into a from public.accounting_accounts where account_code=code_value;
if not found or a.account_type<>expected_type or a.is_contra<>contra_value or not a.is_active or not a.is_posting then raise exception using errcode='23514',message='Required fixed asset posting account missing or inactive: '||code_value;end if;return a.id;end $$;
create function private.fixed_asset_snapshot_account(f private.fixed_assets,accumulated boolean default false) returns uuid language plpgsql stable set search_path='' as $$
declare a public.accounting_accounts%rowtype; x uuid;
begin
 x:=(f.category_snapshot->>case when accumulated then 'accumulated_depreciation_account_id' else 'cost_account_id' end)::uuid;
 select * into a from public.accounting_accounts where id=x;
 if not found or not a.is_active or not a.is_posting or a.account_type<>'asset' or a.is_contra<>accumulated or (accumulated and a.account_code not like '1.2.90.%') or (not accumulated and (a.account_code not like '1.2.%' or a.account_code in ('1.2.07','1.2.91'))) then raise exception using errcode='23514',message='Saved fixed asset account is no longer valid';end if;
 return a.id;
end $$;
create function private.fixed_asset_recognition_lock(target uuid) returns private.fixed_assets language plpgsql set search_path='' as $$
declare f private.fixed_assets%rowtype; a public.assets%rowtype; used numeric;
begin
 select * into f from private.fixed_assets where id=target for update;
 if not found then raise exception using errcode='P0002',message='Prepared fixed asset not found';end if;
 select * into a from public.assets where id=f.operational_asset_id for update;
 if not found or a.operational_status in ('retired','lost','stolen') then raise exception using errcode='23514',message='Operational asset is not eligible';end if;
 select coalesce(sum(quantity),0) into used from private.fixed_assets where operational_asset_id=a.id and status<>'archived';
 if used>a.total_quantity then raise exception using errcode='23514',message='Prepared quantity exceeds current operational balance';end if;
 perform private.fixed_asset_snapshot_account(f,false);
 return f;
end $$;
create function public.get_fixed_asset_capitalization_workspace() returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if not private.fixed_asset_access(false) then raise exception using errcode='42501',message='Fixed asset financial permission required';end if;
 return jsonb_build_object('can_post',private.fixed_asset_post_allowed(),'can_open',private.fixed_asset_post_allowed() and public.current_identity_role()='owner',
 'activation_date',(select activation_date from public.accounting_settings where id=true),'business_date',current_date,'currency',(select base_currency from public.accounting_settings where id=true),
 'records',coalesce((select jsonb_agg(to_jsonb(f)||jsonb_build_object('asset_code',a.asset_code,'asset_name',a.name,'capitalization',to_jsonb(c),'order_number',o.order_number,'receipt_number',g.receipt_number,'invoice_number',i.invoice_number,'supplier_name',s.name,'purchase_journal',j.entry_number,'invoice_journal',ij.entry_number,'readiness_journal',r.entry_number) order by f.created_at desc) from private.fixed_assets f join public.assets a on a.id=f.operational_asset_id left join private.asset_capitalizations c on c.fixed_asset_id=f.id left join public.purchase_orders o on o.id=c.purchase_order_id left join public.goods_receipts g on g.id=c.goods_receipt_id left join public.supplier_invoices i on i.id=c.supplier_invoice_id left join public.suppliers s on s.id=c.supplier_id left join public.accounting_journal_entries j on j.id=c.recognition_journal_id left join public.accounting_journal_entries ij on ij.id=c.invoice_journal_id left join public.accounting_journal_entries r on r.id=c.readiness_journal_id where f.status<>'archived'),'[]'::jsonb),
 'suppliers',coalesce((select jsonb_agg(jsonb_build_object('id',id,'name',name) order by name) from public.suppliers where archived_at is null),'[]'::jsonb),
 'cash_accounts',coalesce((with recursive tree as(select a.id,a.account_code,a.name_ar,a.is_active,a.is_posting,a.account_type,a.is_contra,array[a.id] path from public.accounting_accounts a where a.account_code in ('1.1.01','1.1.02') and a.is_active union all select a.id,a.account_code,a.name_ar,a.is_active,a.is_posting,a.account_type,a.is_contra,t.path||a.id from public.accounting_accounts a join tree t on a.parent_id=t.id where a.is_active and not a.id=any(t.path)) select jsonb_agg(jsonb_build_object('id',id,'code',account_code,'name',name_ar) order by account_code) from tree where is_posting and account_type='asset' and not is_contra),'[]'::jsonb));
end $$;
-- All purchase documents are created atomically by a single explicitly approved financial action.
create function public.purchase_fixed_asset(target_fixed_asset uuid,target_supplier uuid,invoice_reference text,unit_cost numeric,input_vat numeric,cash_bank_account uuid,document_notes text) returns uuid language plpgsql security definer set search_path='' as $$
declare f private.fixed_assets%rowtype; c private.asset_capitalizations%rowtype; a public.assets%rowtype; po public.purchase_orders%rowtype; item_id uuid; gr jsonb; gr_id uuid; gri_id uuid; inv jsonb; inv_id uuid; payment jsonb; j uuid; ij uuid; cost_value numeric; base text; req jsonb; cip uuid; grni uuid; ref text:=btrim(invoice_reference); desc_value text; payment_id uuid;
begin
 if not private.fixed_asset_post_allowed() then raise exception using errcode='42501',message='Fixed asset posting permission required';end if;
 if ref is null or length(ref) not between 1 and 200 or unit_cost is null or input_vat is null or unit_cost::text in ('NaN','Infinity','-Infinity') or input_vat::text in ('NaN','Infinity','-Infinity') or unit_cost<=0 or unit_cost<>round(unit_cost,4) or input_vat<0 or input_vat<>round(input_vat,2) then raise exception using errcode='22023',message='Valid invoice reference and cost required';end if;
 f:=private.fixed_asset_recognition_lock(target_fixed_asset);
 req:=jsonb_build_object('supplier',target_supplier,'reference',ref,'unit_cost',unit_cost,'vat',input_vat,'cash_account',cash_bank_account,'notes',nullif(btrim(document_notes),''));
 select * into c from private.asset_capitalizations where fixed_asset_id=f.id;
 if found then if c.source_kind='purchase' and c.request_payload=req then return c.id;end if;raise exception using errcode='23514',message='Fixed asset already recognized with different source';end if;
 if f.status<>'draft' then raise exception 'Prepared draft required';end if;
 cost_value:=f.quantity*unit_cost;
 if cost_value<>round(cost_value,2) or cost_value<=0 or cost_value+input_vat>=1000000000000000 then raise exception using errcode='22023',message='Extended purchase cost must be exact to cents';end if;
 perform private.accounting_assert_date_open(current_date);
 select base_currency into base from public.accounting_settings where id=true;
 cip:=private.fixed_asset_posting_account('1.2.07','asset',false);
 grni:=private.accounting_resolve_mapping('grni','global','');
 if cash_bank_account is not null then perform private.accounting_assert_cash_bank_posting_account(cash_bank_account);end if;
 perform 1 from public.suppliers where id=target_supplier and archived_at is null for update;if not found then raise exception 'Active supplier required';end if;
 if exists(select 1 from public.supplier_invoices i where i.supplier_id=target_supplier and lower(btrim(i.invoice_number))=lower(ref)) then raise exception using errcode='23505',message='Supplier invoice reference already exists; do not enter again';end if;
 select * into a from public.assets where id=f.operational_asset_id;
 desc_value:='أصل ثابت — '||a.asset_code||' — '||a.name;
 insert into public.purchase_orders(order_number,display_name,supplier_id,currency,base_currency,exchange_rate,rate_date,order_date,status,subtotal,tax_amount,total_amount,base_total_amount,notes,created_by,approved_by,approved_at)
 values('FA-PO-'||upper(replace(gen_random_uuid()::text,'-','')),desc_value,target_supplier,base,base,1,current_date,current_date,'approved',cost_value,input_vat,cost_value+input_vat,cost_value+input_vat,nullif(btrim(document_notes),''),auth.uid(),auth.uid(),now()) returning * into po;
 insert into public.purchase_order_items(purchase_order_id,description,quantity,unit,unit_price,discount_amount,tax_amount,sequence) values(po.id,desc_value,f.quantity,'وحدة',unit_cost,0,input_vat,0) returning id into item_id;
 insert into private.asset_capitalizations(fixed_asset_id,source_kind,request_payload,source_reference,gross_cost,recoverable_vat,residual_amount,recognition_date,purchase_order_id,purchase_order_item_id,supplier_id,payment_account_id,created_by)
 values(f.id,'purchase',req,ref,cost_value,input_vat,round(cost_value*(f.profile_snapshot->>'residual_percent')::numeric/100,2),current_date,po.id,item_id,target_supplier,cash_bank_account,auth.uid()) returning * into c;
 -- This is a verified physical receipt, not an inventory movement.
 perform set_config('app.fixed_asset_acquisition','on',true);
 gr:=public.confirm_goods_receipt(jsonb_build_object('purchase_order_id',po.id,'supplier_delivery_reference',ref,'notes',document_notes,'items',jsonb_build_array(jsonb_build_object('purchase_order_item_id',item_id,'quantity_received',f.quantity,'accepted_quantity',f.quantity,'condition','accepted'))));
 gr_id:=(gr->>'id')::uuid;select id into strict gri_id from public.goods_receipt_items where goods_receipt_id=gr_id and purchase_order_item_id=item_id;
 j:=private.accounting_post_source_journal('fixed_assets','asset_receipt_posted',c.id::text,current_date,desc_value||' — استلام',ref,null,jsonb_build_array(jsonb_build_object('account_id',cip,'debit',cost_value,'credit',0,'description',desc_value),jsonb_build_object('account_id',grni,'debit',0,'credit',cost_value,'partner_type','supplier','partner_id',target_supplier)),auth.uid());
 inv:=public.approve_supplier_invoice(jsonb_build_object('purchase_order_id',po.id,'invoice_number',ref,'invoice_date',current_date,'notes',document_notes,'items',jsonb_build_array(jsonb_build_object('purchase_order_item_id',item_id,'goods_receipt_item_id',gri_id,'description',desc_value,'quantity',f.quantity,'unit_price',unit_cost,'discount_amount',0,'tax_amount',input_vat))));
 inv_id:=(inv->>'id')::uuid;
 select l.journal_entry_id into strict ij from public.accounting_source_links l join public.accounting_journal_entries e on e.id=l.journal_entry_id where l.source_module='procurement' and l.source_event='supplier_invoice_approved' and l.source_record_id=inv_id::text and l.link_status='active' and e.status='posted';
 if cash_bank_account is not null then
 payment:=public.record_supplier_payment(target_supplier,cost_value+input_vat,current_date,'Fixed asset invoice '||ref,c.id,cash_bank_account);
 if (payment->>'settlement_amount')::numeric is distinct from cost_value+input_vat or (payment->>'advance_amount')::numeric<>0 then raise exception 'Supplier payment could not be fully classified as settlement';end if;payment_id:=(payment->>'id')::uuid;
 end if;
 update private.asset_capitalizations set goods_receipt_id=gr_id,goods_receipt_item_id=gri_id,supplier_invoice_id=inv_id,supplier_payment_id=payment_id,recognition_journal_id=j,invoice_journal_id=ij where id=c.id;
 update private.fixed_assets set status='cip' where id=f.id;
 perform set_config('app.fixed_asset_acquisition','off',true);
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('fixed_assets',f.id::text,'fixed_asset_purchase_recognized',auth.uid(),jsonb_build_object('capitalization',c.id,'order',po.id,'receipt',gr_id,'invoice',inv_id,'payment',payment_id,'cost',cost_value,'vat',input_vat));
 return c.id;
end $$;
create function public.activate_fixed_asset(target_fixed_asset uuid,ready_date date,reason text) returns uuid language plpgsql security definer set search_path='' as $$
declare f private.fixed_assets%rowtype;c private.asset_capitalizations%rowtype;j uuid;cost_account uuid;cip uuid;
begin
 if not private.fixed_asset_post_allowed() then raise exception using errcode='42501',message='Fixed asset posting permission required';end if;
 f:=private.fixed_asset_recognition_lock(target_fixed_asset);
 select * into c from private.asset_capitalizations where fixed_asset_id=f.id for update;if not found or c.source_kind<>'purchase' then raise exception 'Purchased asset required';end if;
 if f.status='active' and c.in_service_date=ready_date then return c.readiness_journal_id;end if;
 if f.status<>'cip' or ready_date is null or ready_date<c.recognition_date or ready_date>current_date or nullif(btrim(reason),'') is null then raise exception using errcode='23514',message='Valid readiness date and confirmation required';end if;
 perform private.accounting_assert_date_open(ready_date);
 cost_account:=private.fixed_asset_snapshot_account(f,false);cip:=private.fixed_asset_posting_account('1.2.07','asset',false);
 j:=private.accounting_post_source_journal('fixed_assets','asset_ready_posted',c.id::text,ready_date,'رسملة أصل جاهز للاستخدام',c.source_reference,null,jsonb_build_array(jsonb_build_object('account_id',cost_account,'debit',c.gross_cost,'credit',0,'description',btrim(reason)),jsonb_build_object('account_id',cip,'debit',0,'credit',c.gross_cost)),auth.uid());
 update private.asset_capitalizations set in_service_date=ready_date,readiness_journal_id=j,ready_by=auth.uid(),ready_at=now() where id=c.id;update private.fixed_assets set status='active' where id=f.id;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('fixed_assets',f.id::text,'fixed_asset_activated',auth.uid(),jsonb_build_object('journal',j,'ready_date',ready_date,'reason',btrim(reason)));
 return j;
end $$;
-- Only an independently verified, not already posted, opening balance at accounting activation.
create function public.recognize_fixed_asset_opening(target_fixed_asset uuid,opening_reference text,opening_cost numeric,opening_depreciation numeric,historical_ready_date date,verified_unposted boolean,reason text) returns uuid language plpgsql security definer set search_path='' as $$
declare f private.fixed_assets%rowtype;c private.asset_capitalizations%rowtype;activation date;residual numeric;req jsonb;lines jsonb;j uuid;ref text:=btrim(opening_reference);cost_account uuid;equity_account uuid;accum_account uuid;nbv numeric;
begin
 if not private.fixed_asset_post_allowed() or public.current_identity_role()<>'owner' then raise exception using errcode='42501',message='Owner opening balance permission required';end if;
 if verified_unposted is distinct from true or ref is null or length(ref) not between 1 and 200 or nullif(btrim(reason),'') is null or opening_cost is null or opening_depreciation is null or opening_cost::text in ('NaN','Infinity','-Infinity') or opening_depreciation::text in ('NaN','Infinity','-Infinity') or opening_cost<=0 or opening_cost<>round(opening_cost,2) or opening_depreciation<0 or opening_depreciation<>round(opening_depreciation,2) or opening_cost>=1000000000000000 then raise exception using errcode='22023',message='Verified opening evidence and valid amounts required';end if;
 f:=private.fixed_asset_recognition_lock(target_fixed_asset);
 req:=jsonb_build_object('reference',ref,'cost',opening_cost,'depreciation',opening_depreciation,'ready_date',historical_ready_date,'reason',btrim(reason));
 select * into c from private.asset_capitalizations where fixed_asset_id=f.id;
 if found then if c.source_kind='opening' and c.request_payload=req then return c.id;end if;raise exception using errcode='23514',message='Fixed asset already recognized';end if;
 select activation_date into activation from public.accounting_settings where id=true;
 if f.status<>'draft' or activation is null or historical_ready_date is null or historical_ready_date>=activation or activation>current_date then raise exception using errcode='23514',message='Opening asset must be ready before accounting activation';end if;
 perform private.accounting_assert_date_open(activation);
 residual:=round(opening_cost*(f.profile_snapshot->>'residual_percent')::numeric/100,2);
 if opening_depreciation>opening_cost-residual or (f.profile_snapshot->>'method'='none' and opening_depreciation<>0) then raise exception using errcode='23514',message='Opening depreciation exceeds depreciable basis';end if;
 cost_account:=private.fixed_asset_snapshot_account(f,false);equity_account:=private.fixed_asset_posting_account('3.4','equity',false);nbv:=opening_cost-opening_depreciation;
 insert into private.asset_capitalizations(fixed_asset_id,source_kind,request_payload,source_reference,gross_cost,opening_accumulated,residual_amount,recognition_date,in_service_date,created_by,ready_by,ready_at) values(f.id,'opening',req,ref,opening_cost,opening_depreciation,residual,activation,historical_ready_date,auth.uid(),auth.uid(),now()) returning * into c;
 lines:=jsonb_build_array(jsonb_build_object('account_id',cost_account,'debit',opening_cost,'credit',0,'description','رصيد افتتاحي موثق'));
 if opening_depreciation>0 then accum_account:=private.fixed_asset_snapshot_account(f,true);lines:=lines||jsonb_build_array(jsonb_build_object('account_id',accum_account,'debit',0,'credit',opening_depreciation));end if;
 if nbv>0 then lines:=lines||jsonb_build_array(jsonb_build_object('account_id',equity_account,'debit',0,'credit',nbv));end if;
 j:=private.accounting_post_source_journal('fixed_assets','asset_opening_posted',c.id::text,activation,'رصيد افتتاحي أصل ثابت',ref,null,lines,auth.uid());
 update private.asset_capitalizations set recognition_journal_id=j where id=c.id;update private.fixed_assets set status='active' where id=f.id;
 insert into public.audit_log(table_name,record_id,action,actor_id,new_data) values('fixed_assets',f.id::text,'fixed_asset_opening_recognized',auth.uid(),jsonb_build_object('journal',j,'evidence',ref,'reason',btrim(reason),'verified_unposted',true));
 return c.id;
end $$;
-- Prevent stock posting from any fixed-asset purchase, including old Apps/manual receiving RPC.
create function private.guard_fixed_asset_inventory_receipt() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new.goods_receipt_item_id is not null and exists(select 1 from public.goods_receipt_items g join private.asset_capitalizations c on c.purchase_order_item_id=g.purchase_order_item_id where g.id=new.goods_receipt_item_id) then raise exception using errcode='23514',message='Fixed asset receipt cannot be posted to inventory';end if;return new;
end $$;
create trigger aa_fixed_asset_inventory_guard before insert on public.inventory_movements for each row execute function private.guard_fixed_asset_inventory_receipt();
-- Native documents protected until dedicated asset acquisition correction is implemented.
create function private.guard_fixed_asset_purchase_document() returns trigger language plpgsql security definer set search_path='' as $$
declare row_ids uuid[];linked boolean:=false;oldj jsonb;newj jsonb;
begin
 if current_setting('app.fixed_asset_acquisition',true)='on' then if tg_op='DELETE' then return old;else return new;end if;end if;
 if tg_op<>'INSERT' then oldj:=to_jsonb(old);end if;if tg_op<>'DELETE' then newj:=to_jsonb(new);end if;
 if tg_table_name='purchase_orders' then row_ids:=array[(oldj->>'id')::uuid,(newj->>'id')::uuid];select exists(select 1 from private.asset_capitalizations where purchase_order_id=any(row_ids)) into linked;
 elsif tg_table_name in ('purchase_order_items','goods_receipts','supplier_invoices') then row_ids:=array[(oldj->>'purchase_order_id')::uuid,(newj->>'purchase_order_id')::uuid];select exists(select 1 from private.asset_capitalizations where purchase_order_id=any(row_ids)) into linked;
 elsif tg_table_name='goods_receipt_items' then row_ids:=array[(oldj->>'goods_receipt_id')::uuid,(newj->>'goods_receipt_id')::uuid];select exists(select 1 from public.goods_receipts g join private.asset_capitalizations c on c.purchase_order_id=g.purchase_order_id where g.id=any(row_ids)) into linked;
 elsif tg_table_name='supplier_invoice_lines' then row_ids:=array[(oldj->>'supplier_invoice_id')::uuid,(newj->>'supplier_invoice_id')::uuid];select exists(select 1 from public.supplier_invoices i join private.asset_capitalizations c on c.purchase_order_id=i.purchase_order_id where i.id=any(row_ids)) into linked;
 end if;
 if linked then raise exception using errcode='23514',message='Fixed asset procurement document is protected; use dedicated asset workflow';end if;
 if tg_op='DELETE' then return old;else return new;end if;
end $$;
create trigger fixed_asset_document_guard before update or delete on public.purchase_orders for each row execute function private.guard_fixed_asset_purchase_document();
create trigger fixed_asset_document_guard before insert or update or delete on public.purchase_order_items for each row execute function private.guard_fixed_asset_purchase_document();
create trigger fixed_asset_document_guard before insert or update or delete on public.goods_receipts for each row execute function private.guard_fixed_asset_purchase_document();
create trigger fixed_asset_document_guard before insert or update or delete on public.goods_receipt_items for each row execute function private.guard_fixed_asset_purchase_document();
create trigger fixed_asset_document_guard before insert or update or delete on public.supplier_invoices for each row execute function private.guard_fixed_asset_purchase_document();
create trigger fixed_asset_document_guard before insert or update or delete on public.supplier_invoice_lines for each row execute function private.guard_fixed_asset_purchase_document();
create function private.guard_fixed_asset_journal() returns trigger language plpgsql security definer set search_path='' as $$
declare j uuid; 
begin
 if tg_table_name='accounting_journal_entries' then j:=old.id;elsif tg_op='INSERT' then j:=new.journal_entry_id;else j:=old.journal_entry_id;end if;
 if exists(select 1 from private.asset_capitalizations c where j in (c.recognition_journal_id,c.invoice_journal_id,c.readiness_journal_id) or (tg_table_name='accounting_journal_lines' and tg_op='UPDATE' and (to_jsonb(new)->>'journal_entry_id')::uuid in (c.recognition_journal_id,c.invoice_journal_id,c.readiness_journal_id))) then raise exception using errcode='23514',message='Fixed asset financial journal is protected; use dedicated correction workflow';end if;
 if tg_op='DELETE' then return old;else return new;end if;
end $$;
create trigger fixed_asset_journal_guard before update or delete on public.accounting_journal_entries for each row execute function private.guard_fixed_asset_journal();
create trigger fixed_asset_journal_guard before insert or update or delete on public.accounting_journal_lines for each row execute function private.guard_fixed_asset_journal();
create function private.guard_recognized_asset_quantity() returns trigger language plpgsql security definer set search_path='' as $$
begin if new.total_quantity<old.total_quantity and new.total_quantity<(select coalesce(sum(quantity),0) from private.fixed_assets where operational_asset_id=old.id and status in ('cip','active')) then raise exception using errcode='23514',message='Recognized asset quantity requires financial disposal workflow';end if;return new;end $$;
create trigger fixed_asset_quantity_guard before update of total_quantity on public.assets for each row execute function private.guard_recognized_asset_quantity();
create function private.guard_recognized_asset_loss() returns trigger language plpgsql security definer set search_path='' as $$
begin if new.status='approved' and old.status is distinct from new.status and exists(select 1 from public.asset_assignment_items i join private.fixed_assets f on f.operational_asset_id=i.asset_id where i.id=new.assignment_item_id and f.status in ('cip','active')) then raise exception using errcode='23514',message='Recognized fixed asset loss requires dedicated financial disposal workflow';end if;return new;end $$;
create trigger aa_fixed_asset_loss_guard before update of status on public.asset_settlements for each row execute function private.guard_recognized_asset_loss();
revoke all on function private.fixed_asset_post_allowed(),private.fixed_asset_posting_account(text,text,boolean),private.fixed_asset_snapshot_account(private.fixed_assets,boolean),private.fixed_asset_recognition_lock(uuid),private.guard_fixed_asset_inventory_receipt(),private.guard_fixed_asset_purchase_document(),private.guard_fixed_asset_journal(),private.guard_recognized_asset_quantity(),private.guard_recognized_asset_loss() from public,anon,authenticated;
revoke all on function public.get_fixed_asset_capitalization_workspace(),public.purchase_fixed_asset(uuid,uuid,text,numeric,numeric,uuid,text),public.activate_fixed_asset(uuid,date,text),public.recognize_fixed_asset_opening(uuid,text,numeric,numeric,date,boolean,text) from public,anon,authenticated;
grant execute on function public.get_fixed_asset_capitalization_workspace(),public.purchase_fixed_asset(uuid,uuid,text,numeric,numeric,uuid,text),public.activate_fixed_asset(uuid,date,text),public.recognize_fixed_asset_opening(uuid,text,numeric,numeric,date,boolean,text) to authenticated;
-- Account-level reconciliation identifies legacy/manual values outside this subledger.
create function public.get_fixed_asset_capitalization_reconciliation() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare result jsonb;
begin
 if not private.fixed_asset_access(false) then raise exception using errcode='42501',message='Fixed asset financial permission required';end if;
 with expected as (
 select case when f.status='cip' then (select id from public.accounting_accounts where account_code='1.2.07') else (f.category_snapshot->>'cost_account_id')::uuid end account_id,c.gross_cost net
 from private.asset_capitalizations c join private.fixed_assets f on f.id=c.fixed_asset_id where f.status in ('cip','active')
 union all select (f.category_snapshot->>'accumulated_depreciation_account_id')::uuid,-c.opening_accumulated from private.asset_capitalizations c join private.fixed_assets f on f.id=c.fixed_asset_id where c.opening_accumulated>0
 ),subledger as(select account_id,sum(net) net from expected group by account_id),
 gl as(select l.account_id,sum(l.debit-l.credit) net from public.accounting_journal_lines l join public.accounting_journal_entries j on j.id=l.journal_entry_id where j.status in ('posted','reversed') and j.entry_date<=current_date group by l.account_id),
 x as(select a.account_code code,a.name_ar name,coalesce(s.net,0) subledger,coalesce(g.net,0) gl,coalesce(g.net,0)-coalesce(s.net,0) difference from public.accounting_accounts a left join subledger s on s.account_id=a.id left join gl g on g.account_id=a.id where a.is_posting and a.account_code like '1.2.%')
 select coalesce(jsonb_agg(to_jsonb(x) order by code),'[]'::jsonb) into result from x;
 return result;
end $$;
revoke all on function public.get_fixed_asset_capitalization_reconciliation() from public,anon,authenticated;
grant execute on function public.get_fixed_asset_capitalization_reconciliation() to authenticated;

notify pgrst,'reload schema';
