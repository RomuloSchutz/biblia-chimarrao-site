-- Analytics exclusivo do site institucional. O PWA não carrega este módulo nem envia estes eventos.
create table if not exists public.site_analytics_events (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null,
  user_id uuid references auth.users(id) on delete set null,
  event_name text not null check (event_name in ('page_view','book_view','signup_success','checkout_start','checkout_created','checkout_return_success','checkout_return_pending','checkout_return_failure')),
  page_path text not null check (char_length(page_path) between 1 and 240),
  product_code text references public.commercial_products(code) on delete set null,
  order_id uuid references public.orders(id) on delete set null,
  occurred_at timestamptz not null default now()
);
create index if not exists site_analytics_events_occurred_idx on public.site_analytics_events(occurred_at desc);
create index if not exists site_analytics_events_product_idx on public.site_analytics_events(product_code, occurred_at desc);
create index if not exists site_analytics_events_session_idx on public.site_analytics_events(session_id, occurred_at desc);
alter table public.site_analytics_events enable row level security;
revoke all on table public.site_analytics_events from anon, authenticated;
revoke all on table public.site_page_views from anon, authenticated;

create or replace function public.record_site_analytics_event(
  p_session_id uuid,
  p_event_name text,
  p_page_path text,
  p_product_code text default null,
  p_order_id uuid default null
) returns boolean
language plpgsql security definer set search_path = public, auth, pg_temp
as $$
begin
  if p_session_id is null then return false; end if;
  if p_event_name not in ('page_view','book_view','signup_success','checkout_start','checkout_created','checkout_return_success','checkout_return_pending','checkout_return_failure') then return false; end if;
  if p_page_path is null or char_length(p_page_path) < 1 or char_length(p_page_path) > 240 then return false; end if;
  if p_event_name in ('checkout_start','checkout_created') and auth.uid() is null then return false; end if;
  insert into public.site_analytics_events(session_id,user_id,event_name,page_path,product_code,order_id)
  values(p_session_id,auth.uid(),p_event_name,p_page_path,p_product_code,p_order_id);
  if p_event_name='page_view' then insert into public.site_page_views(session_id,page_path) values(p_session_id,p_page_path); end if;
  return true;
end;
$$;
revoke all on function public.record_site_analytics_event(uuid,text,text,text,uuid) from public;
grant execute on function public.record_site_analytics_event(uuid,text,text,text,uuid) to anon, authenticated;

create or replace function public.get_site_analytics(p_start timestamptz default now()-interval '30 days', p_end timestamptz default now())
returns jsonb language plpgsql stable security definer set search_path = public, auth, pg_temp
as $$
declare
  v_start timestamptz := coalesce(p_start,now()-interval '30 days');
  v_end timestamptz := coalesce(p_end,now());
  v_result jsonb;
begin
  if auth.uid() is null or not public.is_app_admin() then raise exception 'Acesso administrativo necessário' using errcode='42501'; end if;
  if v_end <= v_start or v_end-v_start > interval '2 years' then raise exception 'Período inválido. Escolha até 24 meses.' using errcode='22023'; end if;
  with page_data as (
    select count(*)::bigint views,count(distinct session_id)::bigint visitors from public.site_page_views
    where viewed_at>=v_start and viewed_at<v_end and page_path not like '/admin/%'
      and page_path not like '/entrar/%' and page_path not like '/minha-conta/%' and page_path not like '/ler-livro/%'
  ), events as (
    select event_name,product_code,order_id,user_id,occurred_at from public.site_analytics_events where occurred_at>=v_start and occurred_at<v_end
  ), event_counts as (
    select count(*) filter(where event_name='book_view')::bigint book_views,
      count(*) filter(where event_name='signup_success')::bigint signups,
      count(*) filter(where event_name='checkout_start')::bigint checkout_starts,
      count(*) filter(where event_name='checkout_created')::bigint checkout_created
    from events
  ), site_order_candidates as (
    select distinct on (o.id) o.id,o.status,o.amount_cents,o.product_code,o.created_at,o.paid_at
    from public.orders o join events e on e.event_name in ('checkout_created','checkout_start')
      and e.user_id=o.user_id and e.product_code=o.product_code
      and o.created_at between e.occurred_at-interval '10 minutes' and e.occurred_at+interval '3 minutes'
    where o.created_at>=v_start and o.created_at<v_end order by o.id,e.occurred_at desc
  ), top_pages as (
    select coalesce(jsonb_agg(jsonb_build_object('path',path,'views',views) order by views desc),'[]'::jsonb) data
    from (select page_path path,count(*) views from public.site_page_views where viewed_at>=v_start and viewed_at<v_end
      and page_path not like '/admin/%' and page_path not like '/entrar/%' and page_path not like '/minha-conta/%'
      and page_path not like '/ler-livro/%' group by page_path order by count(*) desc limit 8) p
  ), top_books as (
    select coalesce(jsonb_agg(jsonb_build_object('code',code,'title',title,'views',views) order by views desc),'[]'::jsonb) data
    from (select e.product_code code,coalesce(cp.title,e.product_code) title,count(*) views from events e
      left join public.commercial_products cp on cp.code=e.product_code where e.event_name='book_view'
      and e.product_code is not null group by e.product_code,cp.title order by count(*) desc limit 8) b
  )
  select jsonb_build_object('period_start',v_start,'period_end',v_end,
    'visitors',(select visitors from page_data),'page_views',(select views from page_data),
    'registrations',(select signups from event_counts),'book_views',(select book_views from event_counts),
    'checkout_starts',(select checkout_starts from event_counts),'checkout_created',(select checkout_created from event_counts),
    'sales_total',(select count(*) from site_order_candidates where status='paid'),
    'sales_pending',(select count(*) from site_order_candidates where status='pending'),
    'sales_failed',(select count(*) from site_order_candidates where status in ('failed','cancelled')),
    'sales_refunded',(select count(*) from site_order_candidates where status='refunded'),
    'revenue_cents',(select coalesce(sum(amount_cents),0) from site_order_candidates where status='paid'),
    'top_pages',(select data from top_pages),'top_books',(select data from top_books)
  ) into v_result;
  return v_result;
end;
$$;
revoke all on function public.get_site_analytics(timestamptz,timestamptz) from public,anon;
grant execute on function public.get_site_analytics(timestamptz,timestamptz) to authenticated;
