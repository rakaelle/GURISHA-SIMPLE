-- Réapprovisionnement rapide : premier achat dans Lot A si aucun lot actif,
-- puis achats suivants dans Lot B. La logique de vente qui fait basculer B vers A reste inchangée.

create or replace function public.gurisha_record_purchase(
  p_product_id text,
  p_quantity integer,
  p_unit_cost numeric,
  p_shop_id uuid
) returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_role text;
  v_payload jsonb;
  v_products jsonb;
  v_product jsonb;
  v_updated jsonb;
  v_idx integer;
  v_name text;
  v_total numeric;
  v_lot_a integer;
  v_lot_b integer;
  v_target_lot text;
begin
  v_role := public.gurisha_require_shop_role(
    p_shop_id,
    array['owner','manager','gestionnaire','cashier','caissier']
  );

  if p_shop_id is null or v_role not in ('owner','manager','gestionnaire','cashier','caissier') then
    raise exception 'Vous n’êtes pas autorisé à enregistrer un réapprovisionnement.';
  end if;

  if p_product_id is null or p_product_id='' or p_quantity is null or p_quantity<1
     or p_unit_cost is null or p_unit_cost<0 then
    raise exception 'Quantité ou prix d’achat invalide.';
  end if;

  select payload into v_payload
    from public.gurisha_shop_data
   where shop_id=p_shop_id
   for update;

  if v_payload is null then
    raise exception 'Données de la boutique introuvables.';
  end if;

  v_products := v_payload->'products';

  select value, ordinality::integer
    into v_product, v_idx
    from jsonb_array_elements(v_products) with ordinality
   where value->>'id'=p_product_id
   limit 1;

  if v_product is null then
    raise exception 'Article introuvable.';
  end if;

  v_name := coalesce(v_product->>'name','Article');
  v_total := p_quantity*p_unit_cost;
  v_lot_a := coalesce((v_product->>'lotA')::integer,0);
  v_lot_b := coalesce((v_product->>'lotB')::integer,0);

  if v_lot_a=0 and v_lot_b=0 then
    v_target_lot := 'lotA';
    v_updated := jsonb_set(
      v_product,
      '{lotA}',
      to_jsonb(v_lot_a+p_quantity),
      true
    );
  else
    v_target_lot := 'lotB';
    v_updated := jsonb_set(
      v_product,
      '{lotB}',
      to_jsonb(v_lot_b+p_quantity),
      true
    );
  end if;

  v_updated := jsonb_set(v_updated,'{buyPrice}',to_jsonb(p_unit_cost),true);
  v_products := jsonb_set(v_products,array[(v_idx-1)::text],v_updated,false);

  insert into public.gurisha_purchases(
    shop_id,product_id,product_name,quantity,unit_cost,total_cost
  )
  values(p_shop_id,p_product_id,v_name,p_quantity,p_unit_cost,v_total);

  update public.gurisha_shop_data
     set payload=jsonb_set(v_payload,'{products}',v_products),
         updated_at=now()
   where shop_id=p_shop_id;

  return jsonb_build_object(
    'success',true,
    'product_name',v_name,
    'quantity',p_quantity,
    'total_cost',v_total,
    'target_lot',v_target_lot
  );
end;
$$;

revoke all on function public.gurisha_record_purchase(text,integer,numeric,uuid) from public,anon;
grant execute on function public.gurisha_record_purchase(text,integer,numeric,uuid) to authenticated;
