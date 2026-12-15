-- 002: акциз (сўм/кВт·с) ва ставка чегараси (ишга туширилган)
alter table tax_types drop constraint tax_types_kind_check;
alter table tax_types add constraint tax_types_kind_check check (kind in ('vat','profit','turnover','per_kwh'));
alter table firm_taxes drop constraint firm_taxes_rate_check;
alter table firm_taxes alter column rate type numeric(14,4);
alter table firm_taxes add constraint firm_taxes_rate_check check (rate>=0);
insert into tax_types(name,kind) values ('Акциз солиғи (сўм/кВт·с)','per_kwh');

create or replace function monthly_report(p_month date)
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
  rate_at(f.id,'vat',m.d) vr, rate_at(f.id,'profit',m.d) pr, rate_at(f.id,'turnover',m.d) tr, rate_at(f.id,'per_kwh',m.d) kr
 from m cross join firms f
 join points p on p.firm_id=f.id and p.opened<m.d+interval '1 month'
 join lateral (select * from point_terms pt where pt.point_id=p.id and pt.valid_from<=m.d order by pt.valid_from desc limit 1) t on true),
c as (select *, sold*sale_price rev, obtained*tariff el from b),
d as (select *, rev*commission cm, case when flag_vat then (rev-el)*vr/(1+vr) else 0 end va, rev*tr+sold*kr tn from c),
e as (select *, case when flag_pt then rev-el-cm-exp_sum-va-tn else 0 end pb from d),
g as (select *, sum(pb) over (partition by fid) fb from e)
select fname, pid, pname, src, obtained, sold, rev, el, cm, va, tn,
       case when fb>0 then pb*pr else 0 end,
       exp_sum,
       rev-el-cm-va-tn-(case when fb>0 then pb*pr else 0 end)-exp_sum
from g order by fname, pname $$;

-- 003: ўчирганда боғлиқ маълумот ҳам ўчади (каскад), эски қоидани админ ўчира олади (ишга туширилган)
alter table points drop constraint points_firm_id_fkey, add constraint points_firm_id_fkey foreign key (firm_id) references firms on delete cascade;
alter table firm_taxes drop constraint firm_taxes_firm_id_fkey, add constraint firm_taxes_firm_id_fkey foreign key (firm_id) references firms on delete cascade;
alter table firm_taxes drop constraint firm_taxes_tax_type_id_fkey, add constraint firm_taxes_tax_type_id_fkey foreign key (tax_type_id) references tax_types on delete cascade;
alter table point_terms drop constraint point_terms_point_id_fkey, add constraint point_terms_point_id_fkey foreign key (point_id) references points on delete cascade;
alter table readings drop constraint readings_point_id_fkey, add constraint readings_point_id_fkey foreign key (point_id) references points on delete cascade;
alter table device_readings drop constraint device_readings_point_id_fkey, add constraint device_readings_point_id_fkey foreign key (point_id) references points on delete cascade;
alter table sales drop constraint sales_point_id_fkey, add constraint sales_point_id_fkey foreign key (point_id) references points on delete cascade;
alter table expenses drop constraint expenses_point_id_fkey, add constraint expenses_point_id_fkey foreign key (point_id) references points on delete cascade;
alter table expenses drop constraint expenses_type_id_fkey, add constraint expenses_type_id_fkey foreign key (type_id) references expense_types on delete cascade;
create or replace function protect_history() returns trigger language plpgsql as $$
begin
 if tg_op='DELETE' and coalesce(app_role(),'')='admin' then return old; end if;
 if old.valid_from < date_trunc('month',current_date)::date then
  raise exception 'Эски давр қоидасини ўзгартириб бўлмайди. Янги қатор қўшинг (valid_from билан).';
 end if;
 if tg_op='DELETE' then return old; else return new; end if;
end $$;
