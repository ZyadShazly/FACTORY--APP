
create schema nextep_platform;
revoke all on schema nextep_platform from public, anon, authenticated;
grant usage on schema nextep_platform to authenticated;

create table nextep_platform.platform_admins (
 user_id uuid primary key references auth.users(id) on delete cascade,
 enabled boolean not null default true,
 created_at timestamptz not null default now()
);
create table nextep_platform.tenants (
 id uuid primary key default gen_random_uuid(),
 slug text not null unique check (slug ~ '^[a-z0-9][a-z0-9-]{1,62}$'),
 name text not null check (length(btrim(name)) between 2 and 150),
 country text not null check (country ~ '^[A-Z]{2}$'),
 currency text not null check (currency ~ '^[A-Z]{3}$'),
 status text not null default 'draft' check (status in ('draft','archived')),
 created_by uuid references auth.users(id) on delete set null,
 created_at timestamptz not null default now(),
 updated_at timestamptz not null default now()
);
create table nextep_platform.tenant_audit (
 id bigint generated always as identity primary key,
 tenant_id uuid not null references nextep_platform.tenants(id),
 actor_id uuid references auth.users(id) on delete set null,
 action text not null check(action in ('create','archive','restore')),
 occurred_at timestamptz not null default now()
);
alter table nextep_platform.platform_admins enable row level security;
alter table nextep_platform.tenants enable row level security;
alter table nextep_platform.tenant_audit enable row level security;
revoke all on all tables in schema nextep_platform from public, anon, authenticated;
revoke all on all sequences in schema nextep_platform from public, anon, authenticated;

create function nextep_platform.command(p_action text, p_payload jsonb default '{}'::jsonb)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
 v_actor uuid := auth.uid();
 v_allowed boolean;
 v_tenant nextep_platform.tenants%rowtype;
 v_id uuid;
begin
 select exists(select 1 from nextep_platform.platform_admins a where a.user_id=v_actor and a.enabled) into v_allowed;
 if p_action='access' then return jsonb_build_object('allowed',v_allowed); end if;
 if v_actor is null or not v_allowed then raise exception 'Platform access denied' using errcode='42501'; end if;
 if p_action='list' then
   return coalesce((select jsonb_agg(to_jsonb(t) - 'created_by' order by t.created_at desc) from nextep_platform.tenants t),'[]'::jsonb);
 elsif p_action='create' then
   insert into nextep_platform.tenants(name,slug,country,currency,created_by)
   values(btrim(p_payload->>'name'),lower(btrim(p_payload->>'slug')),upper(btrim(p_payload->>'country')),upper(btrim(p_payload->>'currency')),v_actor)
   returning * into v_tenant;
 elsif p_action in ('archive','restore') then
   v_id := (p_payload->>'id')::uuid;
   update nextep_platform.tenants set status=case when p_action='archive' then 'archived' else 'draft' end, updated_at=now()
   where id=v_id and status=case when p_action='archive' then 'draft' else 'archived' end returning * into v_tenant;
   if not found then raise exception 'Tenant not found or invalid transition' using errcode='22023'; end if;
 else raise exception 'Unsupported action' using errcode='22023';
 end if;
 insert into nextep_platform.tenant_audit(tenant_id,actor_id,action) values(v_tenant.id,v_actor,p_action);
 return to_jsonb(v_tenant)-'created_by';
end;
$$;
revoke all on function nextep_platform.command(text,jsonb) from public, anon, authenticated;
grant execute on function nextep_platform.command(text,jsonb) to authenticated;
create function public.nextep_platform_command(p_action text,p_payload jsonb default '{}'::jsonb)
returns jsonb language sql security invoker set search_path = ''
as $$ select nextep_platform.command(p_action,p_payload) $$;
revoke all on function public.nextep_platform_command(text,jsonb) from public, anon, authenticated;
grant execute on function public.nextep_platform_command(text,jsonb) to authenticated;
comment on table nextep_platform.tenants is 'Draft registry only. No ERP access/provisioning until tenant isolation has passed independent verification.';
