-- Registre financier par boutique : entrées, dépenses et catégories personnalisées.
create table if not exists public.gurisha_finance_transactions (
 id bigint generated always as identity primary key,
 shop_id uuid not null,
 kind text not null check (kind in ('income','expense')),
 category text not null,
 amount numeric(14,2) not null check (amount > 0),
 happened_on date not null,
 description text,
 purchase_id bigint unique,
 created_by uuid references auth.users(id),
 created_at timestamptz not null default now()
);
create index if not exists gurisha_finance_shop_date_idx on public.gurisha_finance_transactions(shop_id,happened_on desc,id desc);
alter table public.gurisha_finance_transactions enable row level security;
revoke all on public.gurisha_finance_transactions from anon,authenticated;

create table if not exists public.gurisha_expense_categories (
 id bigint generated always as identity primary key,
 shop_id uuid not null,
 name text not null,
 created_at timestamptz not null default now(),
 unique(shop_id,name)
);
alter table public.gurisha_expense_categories enable row level security;
revoke all on public.gurisha_expense_categories from anon,authenticated;

create or replace function public.gurisha_add_fund_entry(p_shop_id uuid,p_amount numeric,p_date date,p_note text default null)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_role text;
begin
 v_role:=public.gurisha_require_shop_role(p_shop_id,array['owner']);
 if p_amount is null or p_amount<=0 or p_date is null then raise exception 'Montant ou date invalide.'; end if;
 insert into public.gurisha_finance_transactions(shop_id,kind,category,amount,happened_on,description,created_by)
 values(p_shop_id,'income','Fonds ajoutés',p_amount,p_date,nullif(trim(p_note),''),auth.uid());
 return jsonb_build_object('success',true);
end; $$;

create or replace function public.gurisha_add_fund_expense(p_shop_id uuid,p_amount numeric,p_date date,p_category text,p_note text default null)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_role text;
begin
 v_role:=public.gurisha_require_shop_role(p_shop_id,array['owner','manager','gestionnaire']);
 if p_amount is null or p_amount<=0 or p_date is null or nullif(trim(p_category),'') is null then raise exception 'Montant, date ou catégorie invalide.'; end if;
 if p_category='Réapprovisionnement' then raise exception 'Les réapprovisionnements sont enregistrés automatiquement.'; end if;
 insert into public.gurisha_finance_transactions(shop_id,kind,category,amount,happened_on,description,created_by)
 values(p_shop_id,'expense',trim(p_category),p_amount,p_date,nullif(trim(p_note),''),auth.uid());
 return jsonb_build_object('success',true);
end; $$;

create or replace function public.gurisha_add_expense_category(p_shop_id uuid,p_name text)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_role text;
begin
 v_role:=public.gurisha_require_shop_role(p_shop_id,array['owner']);
 if nullif(trim(p_name),'') is null or length(trim(p_name))>60 then raise exception 'Nom de catégorie invalide.'; end if;
 insert into public.gurisha_expense_categories(shop_id,name) values(p_shop_id,trim(p_name))
 on conflict(shop_id,name) do nothing;
 return jsonb_build_object('success',true);
end; $$;

create or replace function public.gurisha_finance_summary(p_shop_id uuid,p_date_from date default null,p_date_to date default null)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_role text; v_income numeric; v_expense numeric; v_rows jsonb; v_categories jsonb;
begin
 v_role:=public.gurisha_require_shop_role(p_shop_id,array['owner','manager','gestionnaire']);
 select coalesce(sum(amount) filter(where kind='income'),0),coalesce(sum(amount) filter(where kind='expense'),0)
 into v_income,v_expense from public.gurisha_finance_transactions where shop_id=p_shop_id;
 select coalesce(jsonb_agg(jsonb_build_object('id',id,'kind',kind,'category',category,'amount',amount,'happened_on',happened_on,'description',description) order by happened_on desc,id desc),'[]'::jsonb)
 into v_rows from public.gurisha_finance_transactions where shop_id=p_shop_id
 and (p_date_from is null or happened_on>=p_date_from) and (p_date_to is null or happened_on<=p_date_to);
 select coalesce(jsonb_agg(name order by name),'[]'::jsonb) into v_categories from public.gurisha_expense_categories where shop_id=p_shop_id;
 return jsonb_build_object('income_total',v_income,'expense_total',v_expense,'balance',v_income-v_expense,'transactions',v_rows,'categories',v_categories);
end; $$;

-- Remplace la fonction de réapprovisionnement : l'achat et sa sortie financière sont atomiques.
create or replace function public.gurisha_record_purchase(
 p_product_id text,p_quantity integer,p_unit_cost numeric,p_shop_id uuid
) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare
 v_role text; v_payload jsonb; v_products jsonb; v_product jsonb; v_updated jsonb;
 v_idx integer; v_name text; v_total numeric; v_purchase_id bigint; v_created timestamptz;
begin
 v_role:=public.gurisha_require_shop_role(p_shop_id,array['owner','manager','gestionnaire','cashier','caissier']);
 if p_product_id is null or p_product_id='' or p_quantity is null or p_quantity<1 or p_unit_cost is null or p_unit_cost<0 then
  raise exception 'Quantité ou prix d’achat invalide.';
 end if;
 select payload into v_payload from public.gurisha_shop_data where shop_id=p_shop_id for update;
 if v_payload is null then raise exception 'Données de la boutique introuvables.'; end if;
 v_products:=v_payload->'products';
 select value,ordinality::integer into v_product,v_idx from jsonb_array_elements(v_products) with ordinality where value->>'id'=p_product_id limit 1;
 if v_product is null then raise exception 'Article introuvable.'; end if;
 v_name:=coalesce(v_product->>'name','Article');v_total:=p_quantity*p_unit_cost;
 v_updated:=jsonb_set(v_product,'{lotB}',to_jsonb(coalesce((v_product->>'lotB')::integer,0)+p_quantity),true);
 v_updated:=jsonb_set(v_updated,'{buyPrice}',to_jsonb(p_unit_cost),true);
 v_products:=jsonb_set(v_products,array[(v_idx-1)::text],v_updated,false);
 insert into public.gurisha_purchases(shop_id,product_id,product_name,quantity,unit_cost,total_cost)
 values(p_shop_id,p_product_id,v_name,p_quantity,p_unit_cost,v_total)
 returning id,created_at into v_purchase_id,v_created;
 insert into public.gurisha_finance_transactions(shop_id,kind,category,amount,happened_on,description,purchase_id,created_by)
 values(p_shop_id,'expense','Réapprovisionnement',v_total,(v_created at time zone 'Africa/Bujumbura')::date,
        v_name||' — '||p_quantity||' unité(s)',v_purchase_id,auth.uid());
 update public.gurisha_shop_data set payload=jsonb_set(v_payload,'{products}',v_products),updated_at=now() where shop_id=p_shop_id;
 return jsonb_build_object('success',true,'product_name',v_name,'quantity',p_quantity,'total_cost',v_total,'purchase_id',v_purchase_id);
end; $$;

revoke all on function public.gurisha_add_fund_entry(uuid,numeric,date,text) from public,anon;
revoke all on function public.gurisha_add_fund_expense(uuid,numeric,date,text,text) from public,anon;
revoke all on function public.gurisha_add_expense_category(uuid,text) from public,anon;
revoke all on function public.gurisha_finance_summary(uuid,date,date) from public,anon;
revoke all on function public.gurisha_record_purchase(text,integer,numeric,uuid) from public,anon;
grant execute on function public.gurisha_add_fund_entry(uuid,numeric,date,text) to authenticated;
grant execute on function public.gurisha_add_fund_expense(uuid,numeric,date,text,text) to authenticated;
grant execute on function public.gurisha_add_expense_category(uuid,text) to authenticated;
grant execute on function public.gurisha_finance_summary(uuid,date,date) to authenticated;
grant execute on function public.gurisha_record_purchase(text,integer,numeric,uuid) to authenticated;
