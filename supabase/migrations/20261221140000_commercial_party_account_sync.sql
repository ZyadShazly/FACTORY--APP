-- Commercial master-data synchronization for UAT/staging.
-- A customer or supplier is linked to one posting subaccount.
-- Creating a direct child under 1.1.03 / 2.1.01 creates the matching party.
alter table public.customers add column if not exists account_id uuid;
alter table public.suppliers add column if not exists account_id uuid;
alter table public.accounting_accounts add column if not exists customer_id uuid;
alter table public.accounting_accounts add column if not exists supplier_id uuid;

create unique index if not exists customers_account_uidx on public.customers(account_id) where account_id is not null;
create unique index if not exists suppliers_account_uidx on public.suppliers(account_id) where account_id is not null;
create unique index if not exists accounting_accounts_customer_uidx on public.accounting_accounts(customer_id) where customer_id is not null;
create unique index if not exists accounting_accounts_supplier_uidx on public.accounting_accounts(supplier_id) where supplier_id is not null;

do $$
begin
  if not exists(select 1 from pg_constraint where conname='customers_account_id_fkey') then
    alter table public.customers add constraint customers_account_id_fkey foreign key(account_id) references public.accounting_accounts(id) on delete restrict;
  end if;
  if not exists(select 1 from pg_constraint where conname='suppliers_account_id_fkey') then
    alter table public.suppliers add constraint suppliers_account_id_fkey foreign key(account_id) references public.accounting_accounts(id) on delete restrict;
  end if;
  if not exists(select 1 from pg_constraint where conname='accounting_accounts_customer_id_fkey') then
    alter table public.accounting_accounts add constraint accounting_accounts_customer_id_fkey foreign key(customer_id) references public.customers(id) on delete restrict;
  end if;
  if not exists(select 1 from pg_constraint where conname='accounting_accounts_supplier_id_fkey') then
    alter table public.accounting_accounts add constraint accounting_accounts_supplier_id_fkey foreign key(supplier_id) references public.suppliers(id) on delete restrict;
  end if;
end $$;

create or replace function private.next_party_account_code(parent_account uuid)
returns text language plpgsql security definer set search_path=''
as $$
declare parent_code text; next_no integer;
begin
  select account_code into parent_code from public.accounting_accounts where id=parent_account for update;
  if parent_code is null then raise exception using errcode='23503',message='Party control account was not found'; end if;
  select coalesce(max((substring(a.account_code from length(parent_code)+2))::integer),0)+1
    into next_no
  from public.accounting_accounts a
  where a.parent_id=parent_account
    and substring(a.account_code from length(parent_code)+2) ~ '^[0-9]+$';
  return parent_code||'.'||next_no::text;
end $$;

create or replace function private.sync_customer_account()
returns trigger language plpgsql security definer set search_path=''
as $$
declare parent_id uuid; new_account_id uuid; code_value text;
begin
  if new.account_id is not null then
    if tg_op='UPDATE' and new.name is distinct from old.name then
      update public.accounting_accounts set name_ar=new.name,name_en=new.name,updated_at=now()
      where id=new.account_id and name_ar is distinct from new.name;
    end if;
    return new;
  end if;
  select id into parent_id from public.accounting_accounts where account_code='1.1.03' and is_active and is_posting;
  if parent_id is null then raise exception using errcode='23514',message='Accounts receivable control account is missing or inactive'; end if;
  code_value:=private.next_party_account_code(parent_id);
  insert into public.accounting_accounts(account_code,name_ar,name_en,parent_id,account_type,normal_balance,is_posting,is_active,description,customer_id)
  values(code_value,new.name,new.name,parent_id,'asset','debit',true,true,'Customer account linked automatically',new.id)
  returning id into new_account_id;
  update public.customers c set account_id=new_account_id where c.id=new.id;
  return new;
end $$;

create or replace function private.sync_supplier_account()
returns trigger language plpgsql security definer set search_path=''
as $$
declare parent_id uuid; new_account_id uuid; code_value text;
begin
  if new.account_id is not null then
    if tg_op='UPDATE' and new.name is distinct from old.name then
      update public.accounting_accounts set name_ar=new.name,name_en=new.name,updated_at=now()
      where id=new.account_id and name_ar is distinct from new.name;
    end if;
    return new;
  end if;
  select id into parent_id from public.accounting_accounts where account_code='2.1.01' and is_active and is_posting;
  if parent_id is null then raise exception using errcode='23514',message='Accounts payable control account is missing or inactive'; end if;
  code_value:=private.next_party_account_code(parent_id);
  insert into public.accounting_accounts(account_code,name_ar,name_en,parent_id,account_type,normal_balance,is_posting,is_active,description,supplier_id)
  values(code_value,new.name,new.name,parent_id,'liability','credit',true,true,'Supplier account linked automatically',new.id)
  returning id into new_account_id;
  update public.suppliers s set account_id=new_account_id where s.id=new.id;
  return new;
end $$;

create or replace function private.sync_account_party()
returns trigger language plpgsql security definer set search_path=''
as $$
declare parent_code text; new_customer_id uuid; new_supplier_id uuid;
begin
  if new.customer_id is not null or new.supplier_id is not null then
    if tg_op='UPDATE' and new.name_ar is distinct from old.name_ar then
      if new.customer_id is not null then
        update public.customers c set name=new.name_ar where c.id=new.customer_id and c.name is distinct from new.name_ar;
      elsif new.supplier_id is not null then
        update public.suppliers s set name=new.name_ar where s.id=new.supplier_id and s.name is distinct from new.name_ar;
      end if;
    end if;
    return new;
  end if;
  if new.parent_id is null then return new; end if;
  select account_code into parent_code from public.accounting_accounts where id=new.parent_id;
  if parent_code='1.1.03' then
    insert into public.customers(name,phone,account_id,command_id) values(new.name_ar,null,new.id,gen_random_uuid()) returning id into new_customer_id;
    update public.accounting_accounts a set customer_id=new_customer_id where a.id=new.id;
  elsif parent_code='2.1.01' then
    insert into public.suppliers(name,phone,account_id,command_id) values(new.name_ar,null,new.id,gen_random_uuid()) returning id into new_supplier_id;
    update public.accounting_accounts a set supplier_id=new_supplier_id where a.id=new.id;
  end if;
  return new;
end $$;

drop trigger if exists customers_account_sync on public.customers;
create trigger customers_account_sync after insert or update of name,account_id on public.customers for each row execute function private.sync_customer_account();
drop trigger if exists suppliers_account_sync on public.suppliers;
create trigger suppliers_account_sync after insert or update of name,account_id on public.suppliers for each row execute function private.sync_supplier_account();
drop trigger if exists accounting_account_party_sync on public.accounting_accounts;
create trigger accounting_account_party_sync after insert or update of name_ar,parent_id,customer_id,supplier_id on public.accounting_accounts for each row execute function private.sync_account_party();

-- Backfill active commercial parties that predate the synchronization feature.
do $$
declare
  row_item record;
  parent_id uuid;
  new_account_id uuid;
  code_value text;
begin
  select id into parent_id from public.accounting_accounts where account_code='1.1.03' and is_active and is_posting;
  for row_item in select id,name from public.customers where archived_at is null and account_id is null order by created_at,id loop
    code_value:=private.next_party_account_code(parent_id);
    insert into public.accounting_accounts(account_code,name_ar,name_en,parent_id,account_type,normal_balance,is_posting,is_active,description,customer_id)
    values(code_value,row_item.name,row_item.name,parent_id,'asset','debit',true,true,'Customer account linked by synchronization backfill',row_item.id)
    returning id into new_account_id;
    update public.customers set account_id=new_account_id where id=row_item.id and account_id is null;
  end loop;

  select id into parent_id from public.accounting_accounts where account_code='2.1.01' and is_active and is_posting;
  for row_item in select id,name from public.suppliers where archived_at is null and account_id is null order by created_at,id loop
    code_value:=private.next_party_account_code(parent_id);
    insert into public.accounting_accounts(account_code,name_ar,name_en,parent_id,account_type,normal_balance,is_posting,is_active,description,supplier_id)
    values(code_value,row_item.name,row_item.name,parent_id,'liability','credit',true,true,'Supplier account linked by synchronization backfill',row_item.id)
    returning id into new_account_id;
    update public.suppliers set account_id=new_account_id where id=row_item.id and account_id is null;
  end loop;
end $$;
