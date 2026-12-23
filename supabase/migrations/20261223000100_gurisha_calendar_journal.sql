-- Calendrier de caisse, journal des événements et archives documentaires de GURISHA.
create table if not exists public.gurisha_calendar_events (
 id bigint generated always as identity primary key,
 shop_id uuid not null references public.shops(id) on delete cascade,
 event_date date not null,
 event_type text not null,
 title text not null,
 amount numeric(14,2),
 details text not null,
 person_name text,
 created_by uuid references auth.users(id),
 created_by_name text,
 created_at timestamptz not null default now()
);
create index if not exists gurisha_calendar_events_shop_date_idx
 on public.gurisha_calendar_events(shop_id,event_date desc,created_at desc);

create table if not exists public.gurisha_calendar_documents (
 id bigint generated always as identity primary key,
 shop_id uuid not null references public.shops(id) on delete cascade,
 document_date date not null,
 category text not null,
 title text not null,
 description text,
 sender_name text,
 storage_path text not null unique,
 original_name text not null,
 mime_type text not null,
 size_bytes bigint not null default 0,
 uploaded_by uuid references auth.users(id),
 uploaded_by_name text,
 uploaded_at timestamptz not null default now()
);
create index if not exists gurisha_calendar_documents_shop_date_idx
 on public.gurisha_calendar_documents(shop_id,document_date desc,uploaded_at desc);

alter table public.gurisha_calendar_events enable row level security;
alter table public.gurisha_calendar_documents enable row level security;
revoke all on public.gurisha_calendar_events,public.gurisha_calendar_documents from anon,authenticated;

insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values('gurisha-calendar-documents','gurisha-calendar-documents',false,20971520,
 array['image/jpeg','image/png','image/webp','image/heic','application/pdf'])
on conflict(id) do update set public=false,file_size_limit=20971520,
 allowed_mime_types=excluded.allowed_mime_types;

drop policy if exists gurisha_calendar_docs_read on storage.objects;
create policy gurisha_calendar_docs_read on storage.objects for select to authenticated
 using(bucket_id='gurisha-calendar-documents'
 and public.gurisha_require_shop_role(((storage.foldername(name))[1])::uuid,array['owner','manager','gestionnaire']) is not null);
drop policy if exists gurisha_calendar_docs_upload on storage.objects;
create policy gurisha_calendar_docs_upload on storage.objects for insert to authenticated
 with check(bucket_id='gurisha-calendar-documents'
 and public.gurisha_require_shop_role(((storage.foldername(name))[1])::uuid,array['owner','manager','gestionnaire']) is not null);

create or replace function public.gurisha_calendar_month(p_shop_id uuid,p_month date)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_role text; v_first date; v_last date; v_rows jsonb;
begin
 v_role:=public.gurisha_require_shop_role(p_shop_id,array['owner','manager','gestionnaire']);
 if p_month is null then raise exception 'Mois invalide.'; end if;
 v_first:=date_trunc('month',p_month)::date;
 v_last:=(v_first+interval '1 month-1 day')::date;
 with days as (
  select gs.day::date as day from generate_series(v_first::timestamp,v_last::timestamp,interval '1 day') as gs(day)
 ), sums as (
  select d.day,
   coalesce((select sum(t.amount) from public.gurisha_finance_transactions t where t.shop_id=p_shop_id and t.happened_on<d.day and t.kind='income'),0)
   -coalesce((select sum(t.amount) from public.gurisha_finance_transactions t where t.shop_id=p_shop_id and t.happened_on<d.day and t.kind='expense'),0) as previous_balance,
   coalesce((select sum(t.amount) from public.gurisha_finance_transactions t where t.shop_id=p_shop_id and t.happened_on=d.day and t.kind='income'),0) as income,
   coalesce((select sum(t.amount) from public.gurisha_finance_transactions t where t.shop_id=p_shop_id and t.happened_on=d.day and t.kind='expense'),0) as expense,
   (select count(*) from public.gurisha_calendar_events e where e.shop_id=p_shop_id and e.event_date=d.day) as event_count,
   (select count(*) from public.gurisha_calendar_documents f where f.shop_id=p_shop_id and f.document_date=d.day) as document_count
  from days d
 )
 select coalesce(jsonb_agg(jsonb_build_object('day',day,'previous_balance',previous_balance,'income',income,'expense',expense,
  'closing_balance',previous_balance+income-expense,'event_count',event_count,'document_count',document_count) order by day),'[]'::jsonb)
 into v_rows from sums;
 return jsonb_build_object('month',v_first,'days',v_rows);
end; $$;

create or replace function public.gurisha_calendar_day(p_shop_id uuid,p_date date)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_role text; v_previous numeric(14,2); v_income numeric(14,2); v_expense numeric(14,2);
 v_transactions jsonb; v_events jsonb; v_documents jsonb;
begin
 v_role:=public.gurisha_require_shop_role(p_shop_id,array['owner','manager','gestionnaire']);
 if p_date is null then raise exception 'Date invalide.'; end if;
 select coalesce(sum(amount) filter(where kind='income'),0)-coalesce(sum(amount) filter(where kind='expense'),0)
 into v_previous from public.gurisha_finance_transactions where shop_id=p_shop_id and happened_on<p_date;
 select coalesce(sum(amount) filter(where kind='income'),0),coalesce(sum(amount) filter(where kind='expense'),0)
 into v_income,v_expense from public.gurisha_finance_transactions where shop_id=p_shop_id and happened_on=p_date;
 select coalesce(jsonb_agg(jsonb_build_object('id',id,'kind',kind,'category',category,'amount',amount,'description',description)
  order by id),'[]'::jsonb) into v_transactions
 from public.gurisha_finance_transactions where shop_id=p_shop_id and happened_on=p_date;
 select coalesce(jsonb_agg(jsonb_build_object('id',id,'event_type',event_type,'title',title,'amount',amount,'details',details,
  'person_name',person_name,'created_by_name',created_by_name,'created_at',created_at) order by created_at desc),'[]'::jsonb)
 into v_events from public.gurisha_calendar_events where shop_id=p_shop_id and event_date=p_date;
 select coalesce(jsonb_agg(jsonb_build_object('id',id,'category',category,'title',title,'description',description,
  'sender_name',sender_name,'original_name',original_name,'mime_type',mime_type,'size_bytes',size_bytes,
  'storage_path',storage_path,'uploaded_by_name',uploaded_by_name,'uploaded_at',uploaded_at) order by uploaded_at desc),'[]'::jsonb)
 into v_documents from public.gurisha_calendar_documents where shop_id=p_shop_id and document_date=p_date;
 return jsonb_build_object('date',p_date,'previous_balance',v_previous,'income',v_income,'expense',v_expense,
  'closing_balance',v_previous+v_income-v_expense,'transactions',v_transactions,'events',v_events,'documents',v_documents);
end; $$;

create or replace function public.gurisha_add_calendar_event(
 p_shop_id uuid,p_date date,p_event_type text,p_title text,p_details text,p_amount numeric default null,p_person_name text default null
) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_role text; v_actor text; v_id bigint; v_title text;
begin
 v_role:=public.gurisha_require_shop_role(p_shop_id,array['owner','manager','gestionnaire']);
 if p_date is null or nullif(trim(p_event_type),'') is null or nullif(trim(p_details),'') is null then
  raise exception 'La date, le type et la description sont obligatoires.';
 end if;
 v_title:=nullif(trim(p_title),'');
 if p_event_type='Autre événement' and v_title is null then raise exception 'Donnez un titre à cet événement.'; end if;
 if v_title is null then v_title:=trim(p_event_type); end if;
 if p_amount is not null and p_amount<0 then raise exception 'Le montant ne peut pas être négatif.'; end if;
 select coalesce(nullif(raw_user_meta_data->>'full_name',''),nullif(raw_user_meta_data->>'name',''),email,'Utilisateur')
 into v_actor from auth.users where id=auth.uid();
 insert into public.gurisha_calendar_events(shop_id,event_date,event_type,title,amount,details,person_name,created_by,created_by_name)
 values(p_shop_id,p_date,trim(p_event_type),v_title,p_amount,nullif(trim(p_details),''),nullif(trim(p_person_name),''),auth.uid(),coalesce(v_actor,'Utilisateur'))
 returning id into v_id;
 return jsonb_build_object('success',true,'id',v_id,'title',v_title);
end; $$;

create or replace function public.gurisha_add_calendar_document(
 p_shop_id uuid,p_date date,p_category text,p_title text,p_description text,p_sender_name text,
 p_storage_path text,p_original_name text,p_mime_type text,p_size_bytes bigint
) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_role text; v_actor text; v_id bigint;
begin
 v_role:=public.gurisha_require_shop_role(p_shop_id,array['owner','manager','gestionnaire']);
 if p_date is null or nullif(trim(p_category),'') is null or nullif(trim(p_title),'') is null
  or nullif(trim(p_storage_path),'') is null or nullif(trim(p_original_name),'') is null then
  raise exception 'Informations du document incomplètes.';
 end if;
 if p_storage_path not like p_shop_id::text||'/calendar/'||p_date::text||'/%' then raise exception 'Chemin du document invalide.'; end if;
 if p_mime_type not in ('image/jpeg','image/png','image/webp','image/heic','application/pdf') then raise exception 'Format de document non autorisé.'; end if;
 if p_size_bytes is null or p_size_bytes<1 or p_size_bytes>20971520 then raise exception 'Le fichier doit faire 20 Mo maximum.'; end if;
 select coalesce(nullif(raw_user_meta_data->>'full_name',''),nullif(raw_user_meta_data->>'name',''),email,'Utilisateur')
 into v_actor from auth.users where id=auth.uid();
 insert into public.gurisha_calendar_documents(shop_id,document_date,category,title,description,sender_name,storage_path,original_name,mime_type,size_bytes,uploaded_by,uploaded_by_name)
 values(p_shop_id,p_date,trim(p_category),trim(p_title),nullif(trim(p_description),''),nullif(trim(p_sender_name),''),p_storage_path,trim(p_original_name),p_mime_type,p_size_bytes,auth.uid(),coalesce(v_actor,'Utilisateur'))
 returning id into v_id;
 return jsonb_build_object('success',true,'id',v_id);
end; $$;

revoke all on function public.gurisha_calendar_month(uuid,date) from public,anon;
revoke all on function public.gurisha_calendar_day(uuid,date) from public,anon;
revoke all on function public.gurisha_add_calendar_event(uuid,date,text,text,text,numeric,text) from public,anon;
revoke all on function public.gurisha_add_calendar_document(uuid,date,text,text,text,text,text,text,text,bigint) from public,anon;
grant execute on function public.gurisha_calendar_month(uuid,date) to authenticated;
grant execute on function public.gurisha_calendar_day(uuid,date) to authenticated;
grant execute on function public.gurisha_add_calendar_event(uuid,date,text,text,text,numeric,text) to authenticated;
grant execute on function public.gurisha_add_calendar_document(uuid,date,text,text,text,text,text,text,text,bigint) to authenticated;
