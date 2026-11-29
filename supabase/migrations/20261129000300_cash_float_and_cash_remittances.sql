-- Fond de caisse permanent, historique des ajustements et remises de caisse automatiques.
create table if not exists public.gurisha_cash_float_settings (
  shop_id uuid primary key references public.shops(id) on delete cascade,
  amount numeric(14,2) not null default 30000 check (amount >= 0),
  updated_at timestamptz not null default now(),
  updated_by uuid references auth.users(id)
);
create table if not exists public.gurisha_cash_float_history (
  id bigint generated always as identity primary key,
  shop_id uuid not null references public.shops(id) on delete cascade,
  old_amount numeric(14,2) not null,
  new_amount numeric(14,2) not null,
  changed_at timestamptz not null default now(),
  changed_by uuid references auth.users(id)
);
alter table public.gurisha_cash_float_settings enable row level security;
alter table public.gurisha_cash_float_history enable row level security;
revoke all on public.gurisha_cash_float_settings, public.gurisha_cash_float_history from public, anon, authenticated;

alter table public.gurisha_finance_transactions
  add column if not exists cash_control_id uuid;
alter table public.gurisha_cash_float_history
  add column if not exists changed_by_name text;
create unique index if not exists gurisha_finance_cash_control_unique
  on public.gurisha_finance_transactions(cash_control_id)
  where cash_control_id is not null;

create or replace function public.gurisha_set_cash_float(p_shop_id uuid,p_amount numeric)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_role text; v_old numeric(14,2); v_actor text;
begin
 v_role:=public.gurisha_require_shop_role(p_shop_id,array['owner','manager','gestionnaire']);
 select coalesce(nullif(raw_user_meta_data->>'full_name',''),nullif(raw_user_meta_data->>'name',''),email,'Utilisateur') into v_actor from auth.users where id=auth.uid();
 if p_amount is null or p_amount<0 then raise exception 'Le fond de caisse doit être positif ou nul.'; end if;
 insert into public.gurisha_cash_float_settings(shop_id,amount,updated_by)
 values(p_shop_id,coalesce((select closing_float from public.gurisha_cash_controls where shop_id=p_shop_id and status='closed' order by closed_at desc limit 1),30000),auth.uid())
 on conflict(shop_id) do nothing;
 select amount into v_old from public.gurisha_cash_float_settings where shop_id=p_shop_id for update;
 if v_old is distinct from p_amount then
   insert into public.gurisha_cash_float_history(shop_id,old_amount,new_amount,changed_by,changed_by_name)
   values(p_shop_id,v_old,p_amount,auth.uid(),coalesce(v_actor,'Utilisateur'));
   update public.gurisha_cash_float_settings set amount=p_amount,updated_at=now(),updated_by=auth.uid()
   where shop_id=p_shop_id;
   update public.gurisha_cash_controls set opening_float=p_amount
   where shop_id=p_shop_id and status='open';
 end if;
 return jsonb_build_object('success',true,'old_amount',v_old,'new_amount',p_amount);
end; $$;

create or replace function public.gurisha_get_cash_control(p_shop_id uuid)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare
 v_role text; v_shop_created timestamptz; v_open public.gurisha_cash_controls%rowtype;
 v_last public.gurisha_cash_controls%rowtype; v_period_start timestamptz;
 v_opening_float numeric(14,2); v_sales numeric(14,2); v_count integer;
 v_history jsonb := '[]'::jsonb; v_float_history jsonb := '[]'::jsonb;
begin
 v_role:=public.gurisha_require_shop_role(p_shop_id,array['owner','manager','gestionnaire','cashier','caissier']);
 insert into public.gurisha_cash_float_settings(shop_id,amount,updated_by)
 values(p_shop_id,coalesce((select closing_float from public.gurisha_cash_controls where shop_id=p_shop_id and status='closed' order by closed_at desc limit 1),30000),auth.uid())
 on conflict(shop_id) do nothing;
 select amount into v_opening_float from public.gurisha_cash_float_settings where shop_id=p_shop_id;
 select created_at into v_shop_created from public.shops where id=p_shop_id;
 select * into v_open from public.gurisha_cash_controls where shop_id=p_shop_id and status='open' order by opened_at desc limit 1;
 select * into v_last from public.gurisha_cash_controls where shop_id=p_shop_id and status='closed' order by closed_at desc limit 1;
 if v_open.id is not null then
   v_period_start:=v_open.period_start; v_opening_float:=v_open.opening_float;
 else
   v_period_start:=coalesce(v_last.closed_at,v_shop_created,now());
 end if;
 select coalesce(sum(total_amount),0),count(*)::integer into v_sales,v_count
 from public.gurisha_sales where shop_id=p_shop_id and created_at>=v_period_start;
 if v_role in ('owner','manager','gestionnaire') then
   select coalesce(jsonb_agg(jsonb_build_object(
    'id',h.id,'period_start',h.period_start,'opened_at',h.opened_at,'closed_at',h.closed_at,
    'opening_float',h.opening_float,'total_sales',h.total_sales,'sales_count',h.sales_count,
    'cash_collected',h.cash_collected,'closing_float',h.closing_float,
    'expected_cash',h.expected_cash,'discrepancy',h.discrepancy
   ) order by h.closed_at desc),'[]'::jsonb) into v_history
   from (select * from public.gurisha_cash_controls where shop_id=p_shop_id and status='closed' order by closed_at desc limit 20) h;
   select coalesce(jsonb_agg(jsonb_build_object(
     'old_amount',old_amount,'new_amount',new_amount,'changed_at',changed_at,'changed_by',changed_by,'changed_by_name',changed_by_name
   ) order by changed_at desc),'[]'::jsonb) into v_float_history
   from (select * from public.gurisha_cash_float_history where shop_id=p_shop_id order by changed_at desc limit 20) fh;
 end if;
 return jsonb_build_object(
  'open',case when v_open.id is null then null else jsonb_build_object(
    'id',v_open.id,'opened_at',v_open.opened_at,'period_start',v_open.period_start,'opening_float',v_open.opening_float) end,
  'period_start',v_period_start,'opening_float',v_opening_float,'sales_total',v_sales,
  'sales_count',v_count,'last_closed_at',v_last.closed_at,'history',v_history,
  'float_history',v_float_history
 );
end; $$;

create or replace function public.gurisha_start_cash_control(p_shop_id uuid)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare
 v_role text; v_payload jsonb; v_shop_created timestamptz; v_last public.gurisha_cash_controls%rowtype;
 v_existing public.gurisha_cash_controls%rowtype; v_period_start timestamptz;
 v_opening_float numeric(14,2); v_id uuid;
begin
 v_role:=public.gurisha_require_shop_role(p_shop_id,array['owner','manager','gestionnaire']);
 select payload into v_payload from public.gurisha_shop_data where shop_id=p_shop_id for update;
 if v_payload is null then raise exception 'Données de la boutique introuvables.'; end if;
 select * into v_existing from public.gurisha_cash_controls where shop_id=p_shop_id and status='open' limit 1;
 if v_existing.id is not null then raise exception 'Un contrôle de caisse est déjà ouvert.'; end if;
 insert into public.gurisha_cash_float_settings(shop_id,amount,updated_by)
 values(p_shop_id,coalesce((select closing_float from public.gurisha_cash_controls where shop_id=p_shop_id and status='closed' order by closed_at desc limit 1),30000),auth.uid())
 on conflict(shop_id) do nothing;
 select amount into v_opening_float from public.gurisha_cash_float_settings where shop_id=p_shop_id;
 select created_at into v_shop_created from public.shops where id=p_shop_id;
 select * into v_last from public.gurisha_cash_controls where shop_id=p_shop_id and status='closed' order by closed_at desc limit 1;
 v_period_start:=coalesce(v_last.closed_at,v_shop_created,now());
 insert into public.gurisha_cash_controls(shop_id,period_start,opened_by,opening_float)
 values(p_shop_id,v_period_start,auth.uid(),v_opening_float) returning id into v_id;
 return jsonb_build_object('success',true,'control_id',v_id,'period_start',v_period_start,'opening_float',v_opening_float);
end; $$;

create or replace function public.gurisha_close_cash_control(
 p_shop_id uuid,p_cash_collected numeric,p_closing_float numeric
) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare
 v_role text; v_actor text; v_payload jsonb; v_control public.gurisha_cash_controls%rowtype;
 v_closed_at timestamptz; v_sales numeric(14,2); v_count integer;
 v_expected numeric(14,2); v_discrepancy numeric(14,2); v_old_float numeric(14,2);
begin
 v_role:=public.gurisha_require_shop_role(p_shop_id,array['owner','manager','gestionnaire']);
 select coalesce(nullif(raw_user_meta_data->>'full_name',''),nullif(raw_user_meta_data->>'name',''),email,'Utilisateur') into v_actor from auth.users where id=auth.uid();
 if p_cash_collected is null or p_cash_collected<0 or p_closing_float is null or p_closing_float<0 then
  raise exception 'Les montants saisis doivent être positifs ou nuls.';
 end if;
 select payload into v_payload from public.gurisha_shop_data where shop_id=p_shop_id for update;
 if v_payload is null then raise exception 'Données de la boutique introuvables.'; end if;
 select * into v_control from public.gurisha_cash_controls where shop_id=p_shop_id and status='open' for update;
 if not found then raise exception 'Aucun contrôle de caisse ouvert.'; end if;
 v_closed_at:=clock_timestamp();
 select coalesce(sum(total_amount),0),count(*)::integer into v_sales,v_count
 from public.gurisha_sales where shop_id=p_shop_id and created_at>=v_control.period_start and created_at<=v_closed_at;
 v_expected:=v_control.opening_float+v_sales;
 v_discrepancy:=(p_cash_collected+p_closing_float)-v_expected;
 update public.gurisha_cash_controls
 set closed_at=v_closed_at,closed_by=auth.uid(),total_sales=v_sales,sales_count=v_count,
 cash_collected=p_cash_collected,closing_float=p_closing_float,expected_cash=v_expected,
 discrepancy=v_discrepancy,status='closed' where id=v_control.id;

 insert into public.gurisha_cash_float_settings(shop_id,amount,updated_by)
 values(p_shop_id,p_closing_float,auth.uid())
 on conflict(shop_id) do update set amount=excluded.amount,updated_at=now(),updated_by=auth.uid()
 returning amount into v_old_float;
 if v_old_float is distinct from v_control.opening_float and v_old_float is distinct from p_closing_float then
   insert into public.gurisha_cash_float_history(shop_id,old_amount,new_amount,changed_by,changed_by_name)
   values(p_shop_id,v_control.opening_float,p_closing_float,auth.uid(),coalesce(v_actor,'Utilisateur'));
 elsif p_closing_float is distinct from v_control.opening_float then
   insert into public.gurisha_cash_float_history(shop_id,old_amount,new_amount,changed_by,changed_by_name)
   values(p_shop_id,v_control.opening_float,p_closing_float,auth.uid(),coalesce(v_actor,'Utilisateur'));
 end if;

 if p_cash_collected>0 then
   insert into public.gurisha_finance_transactions(
     shop_id,kind,category,amount,happened_on,description,cash_control_id,created_by
   ) values(
     p_shop_id,'income','Remise de caisse',p_cash_collected,
     (v_closed_at at time zone 'Africa/Bujumbura')::date,
     'Remise issue du contrôle de caisse',v_control.id,auth.uid()
   ) on conflict(cash_control_id) where cash_control_id is not null do nothing;
 end if;
 return jsonb_build_object(
  'success',true,'control_id',v_control.id,'period_start',v_control.period_start,
  'closed_at',v_closed_at,'opening_float',v_control.opening_float,'sales_total',v_sales,
  'sales_count',v_count,'expected_cash',v_expected,'cash_collected',p_cash_collected,
  'closing_float',p_closing_float,'counted_cash',p_cash_collected+p_closing_float,
  'discrepancy',v_discrepancy
 );
end; $$;

revoke all on function public.gurisha_set_cash_float(uuid,numeric) from public,anon;
grant execute on function public.gurisha_set_cash_float(uuid,numeric) to authenticated;
revoke all on function public.gurisha_get_cash_control(uuid) from public,anon;
revoke all on function public.gurisha_start_cash_control(uuid) from public,anon;
revoke all on function public.gurisha_close_cash_control(uuid,numeric,numeric) from public,anon;
grant execute on function public.gurisha_get_cash_control(uuid) to authenticated;
grant execute on function public.gurisha_start_cash_control(uuid) to authenticated;
grant execute on function public.gurisha_close_cash_control(uuid,numeric,numeric) to authenticated;
