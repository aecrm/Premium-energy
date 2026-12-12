-- AE Ecosystem · Электр зарядка ҳисоботи · база схемаси v1 (Supabase / Postgres)
-- Қоидалар (тариф, солиқ, нарх, комиссия) санаси билан сақланади: валид_from.
-- Эски қоида ЎЗГАРТИРИЛМАЙДИ, янги қатор қўшилади, шунда эски ойлар ҳисоби ўзгармайди.

create extension if not exists pgcrypto;

-- ===== Созламалар =====
create table firms(id uuid primary key default gen_random_uuid(), name text not null unique, active boolean not null default true);

create table tax_types(            -- солиқ турини ўзингиз қўшасиз
  id uuid primary key default gen_random_uuid(),
  name text not null unique,
  kind text not null check (kind in ('vat','profit','turnover')));  -- ҚҚС ичида / фойдадан / айланмадан

create table firm_taxes(           -- фирма солиқ ставкаси тарихи
  id uuid primary key default gen_random_uuid(),
  firm_id uuid not null references firms on delete restrict,
  tax_type_id uuid not null references tax_types on delete restrict,
  rate numeric(6,4) not null check (rate between 0 and 1),
  valid_from date not null,
  unique (firm_id, tax_type_id, valid_from));

create table tariffs(valid_from date primary key, price numeric(12,2) not null check (price>=0)); -- давлат тарифи

create table points(
  id uuid primary key default gen_random_uuid(),
  firm_id uuid not null references firms on delete restrict,
  name text not null unique,
  active boolean not null default true,
  opened date not null default current_date);

create table point_terms(          -- нуқта шартлари тарихи
  id uuid primary key default gen_random_uuid(),
  point_id uuid not null references points on delete restrict,
  valid_from date not null,
  sale_price numeric(12,2) not null check (sale_price>=0),
  commission numeric(6,4) not null default 0 check (commission between 0 and 1),
  source text not null check (source in ('device','program')),   -- аппарат / дастур
  vat boolean not null default false,
  profit_tax boolean not null default false,
  unique (point_id, valid_from));

create table expense_types(id uuid primary key default gen_random_uuid(), name text not null unique, active boolean not null default true);

-- ===== Ойлик маълумот =====
create table readings(             -- давлат счётчиги
  id uuid primary key default gen_random_uuid(),
  point_id uuid not null references points on delete restrict,
  month date not null check (extract(day from month)=1),
  start_kwh numeric not null, end_kwh numeric not null check (end_kwh>=start_kwh),
  note text, unique (point_id, month));

create table device_readings(      -- аппарат счётчиги
  id uuid primary key default gen_random_uuid(),
  point_id uuid not null references points on delete restrict,
  device text not null,
  month date not null check (extract(day from month)=1),
  start_kwh numeric not null, end_kwh numeric not null check (end_kwh>=start_kwh),
  unique (point_id, device, month));

create table sales(                -- дастур сессиялари
  id uuid primary key default gen_random_uuid(),
  point_id uuid not null references points on delete restrict,
  sale_date date not null, kwh numeric not null check (kwh>=0), pay_type text);

create table expenses(
  id uuid primary key default gen_random_uuid(),
  point_id uuid not null references points on delete restrict,
  exp_date date not null,
  type_id uuid not null references expense_types on delete restrict,
  amount numeric(14,2) not null check (amount>=0), note text);

create table periods(month date primary key check (extract(day from month)=1), closed boolean not null default false);

-- ===== Фойдаланувчилар ва рол =====
create table profiles(user_id uuid primary key references auth.users on delete cascade,
  role text not null check (role in ('admin','accountant','boss')), full_name text);

create function app_role() returns text language sql stable security definer set search_path=public
as $$ select role from profiles where user_id=auth.uid() $$;

do $$ declare t text; begin
 foreach t in array array['firms','tax_types','firm_taxes','tariffs','points','point_terms','expense_types',
                          'readings','device_readings','sales','expenses','periods'] loop
  execute format('alter table %I enable row level security',t);
  -- кўриш: ҳамма кирган фойдаланувчи (бошлиқ ҳам)
  execute format('create policy read_%1$s on %1$I for select to authenticated using (app_role() is not null)',t);
  -- ёзиш: фақат ҳисобчи ва админ
  execute format('create policy write_%1$s on %1$I for all to authenticated using (app_role() in (''admin'',''accountant'')) with check (app_role() in (''admin'',''accountant''))',t);
 end loop; end $$;

alter table profiles enable row level security;
create policy own_profile on profiles for select to authenticated using (user_id=auth.uid() or app_role()='admin');
create policy admin_profiles on profiles for all to authenticated using (app_role()='admin') with check (app_role()='admin');

-- ===== Ҳимоя: эски қоида ва ёпилган ой ўзгармайди =====
create function protect_history() returns trigger language plpgsql as $$
begin
 if old.valid_from < date_trunc('month',current_date)::date then
  raise exception 'Эски давр қоидасини ўзгартириб бўлмайди. Янги қатор қўшинг (valid_from билан).';
 end if;
 if tg_op='DELETE' then return old; else return new; end if;
end $$;
create trigger h1 before update or delete on firm_taxes for each row execute function protect_history();
create trigger h2 before update or delete on tariffs for each row execute function protect_history();
create trigger h3 before update or delete on point_terms for each row execute function protect_history();

create function guard_period() returns trigger language plpgsql security definer set search_path=public as $$
declare r record; d date;
begin
 r := case when tg_op='DELETE' then old else new end;
 d := date_trunc('month',(to_jsonb(r)->>tg_argv[0])::date)::date;
 if exists(select 1 from periods where month=d and closed) and coalesce(app_role(),'')<>'admin' then
  raise exception 'Давр ёпилган: %', to_char(d,'YYYY-MM');
 end if;
 return r;
end $$;
create trigger g1 before insert or update or delete on readings for each row execute function guard_period('month');
create trigger g2 before insert or update or delete on device_readings for each row execute function guard_period('month');
create trigger g3 before insert or update or delete on sales for each row execute function guard_period('sale_date');
create trigger g4 before insert or update or delete on expenses for each row execute function guard_period('exp_date');

-- ===== Ҳисоб: ставка санага қараб =====
create function rate_at(p_firm uuid, p_kind text, p_d date) returns numeric language sql stable as $$
 select coalesce(sum(rate),0) from (
  select distinct on (ft.tax_type_id) ft.rate
  from firm_taxes ft join tax_types tt on tt.id=ft.tax_type_id
  where ft.firm_id=p_firm and tt.kind=p_kind and ft.valid_from<=p_d
  order by ft.tax_type_id, ft.valid_from desc) z $$;

-- Ойлик ҳисобот: ҳар нуқта бўйича. Фойда солиғи фирма бўйича умумий базадан, нуқтага улуш билан.
create function monthly_report(p_month date)
returns table(firm text, point_id uuid, point text, source text, obtained numeric, sold numeric, revenue numeric,
              electricity numeric, commission numeric, vat numeric, turnover_tax numeric, profit_tax numeric,
              expenses numeric, profit numeric)
language sql stable set search_path=public as $$
with m as (select date_trunc('month',p_month)::date d),
b as (
 select f.id fid, f.name fname, p.id pid, p.name pname, t.source src, t.sale_price, t.commission, t.vat flag_vat, t.profit_tax flag_pt,
  coalesce((select end_kwh-start_kwh from readings r where r.point_id=p.id and r.month=m.d),0) obtained,
  case t.source
   when 'device' then coalesce((select sum(end_kwh-start_kwh) from device_readings x where x.point_id=p.id and x.month=m.d),0)
   else coalesce((select sum(kwh) from sales s where s.point_id=p.id and s.sale_date>=m.d and s.sale_date<m.d+interval '1 month'),0)
  end sold,
  coalesce((select price from tariffs where valid_from<=m.d order by valid_from desc limit 1),0) tariff,
  coalesce((select sum(amount) from expenses e where e.point_id=p.id and e.exp_date>=m.d and e.exp_date<m.d+interval '1 month'),0) exp_sum,
  rate_at(f.id,'vat',m.d) vr, rate_at(f.id,'profit',m.d) pr, rate_at(f.id,'turnover',m.d) tr
 from m cross join firms f
 join points p on p.firm_id=f.id and p.opened<m.d+interval '1 month'
 join lateral (select * from point_terms pt where pt.point_id=p.id and pt.valid_from<=m.d order by pt.valid_from desc limit 1) t on true),
c as (select *, sold*sale_price rev, obtained*tariff el from b),
d as (select *, rev*commission cm, case when flag_vat then (rev-el)*vr/(1+vr) else 0 end va, rev*tr tn from c),
e as (select *, case when flag_pt then rev-el-cm-exp_sum-va-tn else 0 end pb from d),
g as (select *, sum(pb) over (partition by fid) fb from e)
select fname, pid, pname, src, obtained, sold, rev, el, cm, va, tn,
       case when fb>0 then pb*pr else 0 end,
       exp_sum,
       rev-el-cm-va-tn-(case when fb>0 then pb*pr else 0 end)-exp_sum
from g order by fname, pname $$;

-- ===== Бошланғич рўйхатлар =====
insert into tax_types(name,kind) values ('ҚҚС','vat'),('Фойда солиғи','profit'),('Айланма солиғи','turnover');
insert into expense_types(name) values ('Ижара'),('Коммунал'),('Ҳисобчи ҳақи'),('Ходим маоши'),('Таъмир / хизмат'),('Интернет / дастур'),('Қўшимча чиқим'),('Бошқа');

-- ===== Қўшимчалар (ишга туширилган) =====
alter table points add column meter_no text;
alter table readings add column read_date date;
alter table device_readings add column read_date date;

revoke execute on function app_role() from public, anon;
grant execute on function app_role() to authenticated;

-- биринчи рўйхатдан ўтган фойдаланувчи = админ, қолганлар = бошлиқ (фақат кўриш)
create function handle_new_user() returns trigger language plpgsql security definer set search_path=public as $$
begin
 insert into profiles(user_id,role) values (new.id, case when exists(select 1 from profiles) then 'boss' else 'admin' end);
 return new;
end $$;
create trigger on_auth_user_created after insert on auth.users for each row execute function handle_new_user();

-- ===== Тасдиқлаш (хавфсизлик) =====
alter table profiles add column email text;
alter table profiles drop constraint profiles_role_check;
alter table profiles add constraint profiles_role_check check (role in ('admin','accountant','boss','pending'));
-- янги фойдаланувчи: биринчиси админ, қолганлари 'pending' (админ тасдиқлагунча кира олмайди)
create or replace function handle_new_user() returns trigger language plpgsql security definer set search_path=public as $$
begin
 insert into profiles(user_id,role,email) values (new.id, case when exists(select 1 from profiles) then 'pending' else 'admin' end, new.email);
 return new;
end $$;
-- кўриш ҳуқуқи фақат admin / accountant / boss ролларига
