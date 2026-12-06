-- ============================================================================
-- ZAYRON V1.0.0 — esquema do banco (Supabase, projeto "zayron")
-- ============================================================================
-- COMO USAR
--   1. No painel do Supabase, abra o projeto "zayron" → SQL Editor → New query.
--   2. Cole este arquivo inteiro e rode (Run). Ele é idempotente nas partes
--      principais (create ... if not exists / create or replace).
--   3. Em Authentication → URL Configuration, configure:
--        Site URL:      https://zuppja.github.io/zayron/
--        Redirect URLs: https://zuppja.github.io/zayron/
--   4. Copie a Publishable key (Project Settings → API) para a constante
--      SUPABASE_ANON_KEY no index.html. Nunca cole a service_role key no site.
--
-- ORIGEM
--   Adaptação do backend do Fios & Artes (projeto ateliê-amigurumi), cujas
--   tabelas foram verificadas no painel (16 tabelas em public + buckets
--   "brand" e "product-images"). As colunas abaixo foram DERIVADAS do que o
--   index.html V4.41.0 realmente consulta/insere/atualiza (selects, inserts
--   e updates do código) — não de um dump do banco original.
--
-- SUPOSIÇÕES (marcadas com [SUPOSIÇÃO] abaixo) — revisar antes de produção:
--   * Tipos exatos de algumas colunas (ex.: price numeric(10,2), status como
--     text com CHECK em vez de enum próprio) e valores de status de chats.
--   * As políticas RLS aqui são uma BASE permissiva para o app funcionar
--     (leitura pública do catálogo; escrita por usuários autenticados, com
--     as verificações de dono/papel feitas no aplicativo e nas funções RPC).
--     Aperte-as conforme o modelo de gestão da ZAYRON.
--   * As tabelas seller_chats / seller_chat_messages / seller_chat_participants
--     não são consultadas diretamente pelo app — só via RPCs — então suas
--     colunas foram INFERIDAS da função get_seller_chat_message_actions
--     (v4_40_3) e dos argumentos das RPCs usadas pelo app.
--   * Apenas as 2 funções de ações de mensagem do chat (abaixo) foram
--     reproduzidas VERBATIM do arquivo v4_40_3_chat_message_permissions.sql.
--     As demais RPCs do app (listadas no fim) NÃO estavam no repositório e
--     foram RECONSTRUÍDAS aqui apenas as essenciais de chat vendedor↔cliente;
--     as de suporte/gestão estão como TODO no fim do arquivo.
-- ============================================================================

create extension if not exists "pgcrypto";

-- ---------------------------------------------------------------- enums
do $$ begin
  create type public.user_role as enum ('client','seller','admin');
exception when duplicate_object then null; end $$;
do $$ begin
  create type public.user_status as enum ('active','suspended','deleted');
exception when duplicate_object then null; end $$;

-- ---------------------------------------------------------------- profiles
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  name text,
  surname text,
  whatsapp text,
  birth_date date,
  gender text,
  role public.user_role not null default 'client',
  status public.user_status not null default 'active',
  seller_display_name text,
  seller_whatsapp text,
  seller_description text,
  created_at timestamptz not null default now()
);

-- ---------------------------------------------------------------- categories
create table if not exists public.categories (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  slug text not null unique,
  active boolean not null default true,
  created_at timestamptz not null default now()
);

-- ---------------------------------------------------------------- products
create table if not exists public.products (
  id uuid primary key default gen_random_uuid(),
  seller_id uuid not null references public.profiles(id) on delete cascade,
  category_id uuid references public.categories(id) on delete set null,
  name text not null,
  price numeric(10,2) not null check (price >= 0),
  sale_price numeric(10,2) check (sale_price is null or sale_price >= 0),
  discount_percent numeric not null default 0 check (discount_percent >= 0 and discount_percent <= 100),
  stock integer not null default 0 check (stock >= 0),
  description text not null default '',
  whatsapp text,
  active boolean not null default true,
  publication_status text not null default 'draft'
    check (publication_status in ('draft','published')),
  moderation_status text not null default 'approved'
    check (moderation_status in ('approved','pending_review','suspended')),
  moderation_note text,
  featured boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists idx_products_seller on public.products (seller_id);
create index if not exists idx_products_publication on public.products (publication_status, active, created_at desc);
create index if not exists idx_products_category on public.products (category_id);

-- ---------------------------------------------------------------- product_categories (N:N)
create table if not exists public.product_categories (
  product_id uuid not null references public.products(id) on delete cascade,
  category_id uuid not null references public.categories(id) on delete cascade,
  primary key (product_id, category_id)
);

-- ---------------------------------------------------------------- product_images
create table if not exists public.product_images (
  id uuid primary key default gen_random_uuid(),
  product_id uuid not null references public.products(id) on delete cascade,
  storage_path text not null,
  position integer not null default 0,
  position_x numeric not null default 50,
  position_y numeric not null default 50,
  zoom numeric not null default 1,
  created_at timestamptz not null default now()
);
create index if not exists idx_product_images_product on public.product_images (product_id, position);

-- ---------------------------------------------------------------- cart_items
create table if not exists public.cart_items (
  user_id uuid not null references public.profiles(id) on delete cascade,
  product_id uuid not null references public.products(id) on delete cascade,
  quantity integer not null default 1 check (quantity > 0),
  created_at timestamptz not null default now(),
  primary key (user_id, product_id)
);

-- ---------------------------------------------------------------- favorites
create table if not exists public.favorites (
  user_id uuid not null references public.profiles(id) on delete cascade,
  product_id uuid not null references public.products(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_id, product_id)
);

-- ---------------------------------------------------------------- comments
create table if not exists public.comments (
  id uuid primary key default gen_random_uuid(),
  product_id uuid not null references public.products(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  content text not null check (char_length(content) <= 300),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists idx_comments_product on public.comments (product_id, created_at);

-- ---------------------------------------------------------------- comment_reports
create table if not exists public.comment_reports (
  id uuid primary key default gen_random_uuid(),
  comment_id uuid not null references public.comments(id) on delete cascade,
  reporter_user_id uuid not null references public.profiles(id) on delete cascade,
  comment_user_id uuid references public.profiles(id) on delete set null,
  product_id uuid references public.products(id) on delete set null,
  comment_content text,
  status text not null default 'pending'
    check (status in ('pending','resolved','ignored')),
  created_at timestamptz not null default now()
);
create index if not exists idx_comment_reports_status on public.comment_reports (status, created_at);

-- ---------------------------------------------------------------- category_requests
create table if not exists public.category_requests (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  name text not null,
  slug text not null,
  status text not null default 'pending'
    check (status in ('pending','approved','rejected')),
  requested_at timestamptz not null default now()
);

-- ---------------------------------------------------------------- seller_requests
create table if not exists public.seller_requests (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  product_type text,
  status text not null default 'pending'
    check (status in ('pending','approved','rejected')),
  rejection_reason text,
  requested_at timestamptz not null default now(),
  reviewed_at timestamptz
);

-- ---------------------------------------------------------------- seller_follows
create table if not exists public.seller_follows (
  user_id uuid not null references public.profiles(id) on delete cascade,
  seller_id uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_id, seller_id)
);

-- ---------------------------------------------------------------- notifications
create table if not exists public.notifications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  type text,
  title text,
  message text,
  data jsonb not null default '{}'::jsonb,
  read_at timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists idx_notifications_user on public.notifications (user_id, created_at desc);

-- ---------------------------------------------------------------- seller_chats
-- [SUPOSIÇÃO] Colunas inferidas da função get_seller_chat_message_actions
-- (v4_40_3) e dos argumentos das RPCs usadas pelo app. status: valores
-- observados no app incluem 'closed' e 'waiting_customer'; o padrão 'open'
-- é uma suposição.
create table if not exists public.seller_chats (
  id uuid primary key default gen_random_uuid(),
  seller_id uuid references public.profiles(id) on delete set null,
  customer_id uuid references public.profiles(id) on delete set null,
  product_id uuid references public.products(id) on delete set null,
  conversation_type text not null default 'seller_customer'
    check (conversation_type in ('seller_customer','customer_support','seller_support','management_internal')),
  status text not null default 'open',
  assigned_agent_id uuid references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  last_message_at timestamptz
);
create index if not exists idx_seller_chats_seller on public.seller_chats (seller_id, updated_at desc);
create index if not exists idx_seller_chats_customer on public.seller_chats (customer_id, updated_at desc);

-- ---------------------------------------------------------------- seller_chat_participants
create table if not exists public.seller_chat_participants (
  chat_id uuid not null references public.seller_chats(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  last_read_at timestamptz,
  joined_at timestamptz not null default now(),
  primary key (chat_id, user_id)
);

-- ---------------------------------------------------------------- seller_chat_messages
create table if not exists public.seller_chat_messages (
  id uuid primary key default gen_random_uuid(),
  chat_id uuid not null references public.seller_chats(id) on delete cascade,
  sender_id uuid not null references public.profiles(id) on delete cascade,
  content text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz,
  edited_at timestamptz,
  deleted_at timestamptz
);
create index if not exists idx_seller_chat_messages_chat on public.seller_chat_messages (chat_id, created_at);

-- ================================================================ RLS
-- Base permissiva (ver "SUPOSIÇÕES" no cabeçalho). Leitura pública do
-- catálogo; escrita apenas para usuários autenticados. As checagens de
-- dono/papel vivem no aplicativo e nas funções RPC abaixo.
alter table public.profiles enable row level security;
alter table public.categories enable row level security;
alter table public.products enable row level security;
alter table public.product_categories enable row level security;
alter table public.product_images enable row level security;
alter table public.cart_items enable row level security;
alter table public.favorites enable row level security;
alter table public.comments enable row level security;
alter table public.comment_reports enable row level security;
alter table public.category_requests enable row level security;
alter table public.seller_requests enable row level security;
alter table public.seller_follows enable row level security;
alter table public.notifications enable row level security;
alter table public.seller_chats enable row level security;
alter table public.seller_chat_participants enable row level security;
alter table public.seller_chat_messages enable row level security;

-- GRANTs: sem eles o RLS sozinho não libera nada. O papel anon (visitante
-- sem login) precisa de SELECT nas tabelas para ler o catálogo; o papel
-- authenticated precisa de INSERT/UPDATE/DELETE (o RLS limita cada operação
-- às políticas abaixo). Sem este bloco o site mostra "permission denied
-- for table categories".
grant usage on schema public to anon, authenticated;
grant select on all tables in schema public to anon, authenticated;
grant insert, update, delete on all tables in schema public to authenticated;
grant usage, select on all sequences in schema public to anon, authenticated;
grant execute on all functions in schema public to anon, authenticated;

-- catálogo: leitura para todos, escrita para autenticados
drop policy if exists "categories_read_all" on public.categories;
create policy "categories_read_all" on public.categories for select using (true);
drop policy if exists "categories_write_auth" on public.categories;
create policy "categories_write_auth" on public.categories for all using (auth.uid() is not null) with check (auth.uid() is not null);

drop policy if exists "products_read_all" on public.products;
create policy "products_read_all" on public.products for select using (true);
drop policy if exists "products_write_auth" on public.products;
create policy "products_write_auth" on public.products for all using (auth.uid() is not null) with check (auth.uid() is not null);

drop policy if exists "product_categories_read_all" on public.product_categories;
create policy "product_categories_read_all" on public.product_categories for select using (true);
drop policy if exists "product_categories_write_auth" on public.product_categories;
create policy "product_categories_write_auth" on public.product_categories for all using (auth.uid() is not null) with check (auth.uid() is not null);

drop policy if exists "product_images_read_all" on public.product_images;
create policy "product_images_read_all" on public.product_images for select using (true);
drop policy if exists "product_images_write_auth" on public.product_images;
create policy "product_images_write_auth" on public.product_images for all using (auth.uid() is not null) with check (auth.uid() is not null);

drop policy if exists "profiles_read_all" on public.profiles;
create policy "profiles_read_all" on public.profiles for select using (true);
drop policy if exists "profiles_write_own" on public.profiles;
create policy "profiles_write_own" on public.profiles for all using (auth.uid() = id) with check (auth.uid() = id);
drop policy if exists "profiles_insert_own" on public.profiles;
create policy "profiles_insert_own" on public.profiles for insert with check (auth.uid() = id);

-- dados do próprio usuário (carrinho, favoritos, comentários, etc.)
drop policy if exists "cart_items_own" on public.cart_items;
create policy "cart_items_own" on public.cart_items for all using (auth.uid() = user_id) with check (auth.uid() = user_id);
drop policy if exists "favorites_own" on public.favorites;
create policy "favorites_own" on public.favorites for all using (auth.uid() = user_id) with check (auth.uid() = user_id);
drop policy if exists "comments_read_all" on public.comments;
create policy "comments_read_all" on public.comments for select using (true);
drop policy if exists "comments_write_auth" on public.comments;
create policy "comments_write_auth" on public.comments for all using (auth.uid() is not null) with check (auth.uid() is not null);
drop policy if exists "comment_reports_auth" on public.comment_reports;
create policy "comment_reports_auth" on public.comment_reports for all using (auth.uid() is not null) with check (auth.uid() is not null);
drop policy if exists "category_requests_auth" on public.category_requests;
create policy "category_requests_auth" on public.category_requests for all using (auth.uid() is not null) with check (auth.uid() is not null);
drop policy if exists "seller_requests_auth" on public.seller_requests;
create policy "seller_requests_auth" on public.seller_requests for all using (auth.uid() is not null) with check (auth.uid() is not null);
drop policy if exists "seller_follows_own" on public.seller_follows;
create policy "seller_follows_own" on public.seller_follows for all using (auth.uid() = user_id) with check (auth.uid() = user_id);
drop policy if exists "notifications_own" on public.notifications;
create policy "notifications_own" on public.notifications for all using (auth.uid() = user_id) with check (auth.uid() = user_id);

-- chat: participantes do chat (a checagem fina vive nas funções RPC)
drop policy if exists "seller_chats_participant" on public.seller_chats;
create policy "seller_chats_participant" on public.seller_chats for all using (
  auth.uid() = seller_id or auth.uid() = customer_id or auth.uid() = assigned_agent_id
  or exists (select 1 from public.seller_chat_participants p where p.chat_id = id and p.user_id = auth.uid())
) with check (auth.uid() is not null);
drop policy if exists "seller_chat_participants_self" on public.seller_chat_participants;
create policy "seller_chat_participants_self" on public.seller_chat_participants for all using (auth.uid() = user_id) with check (auth.uid() = user_id);
drop policy if exists "seller_chat_messages_participant" on public.seller_chat_messages;
create policy "seller_chat_messages_participant" on public.seller_chat_messages for all using (
  exists (select 1 from public.seller_chat_participants p where p.chat_id = seller_chat_messages.chat_id and p.user_id = auth.uid())
) with check (auth.uid() is not null);

-- ================================================================ Storage
-- Buckets públicos "brand" e "product-images" (mesmos do Fios & Artes).
insert into storage.buckets (id, name, public)
values ('brand','brand', true), ('product-images','product-images', true)
on conflict (id) do nothing;

drop policy if exists "brand_public_read" on storage.objects;
create policy "brand_public_read" on storage.objects for select using (bucket_id = 'brand');
drop policy if exists "brand_auth_write" on storage.objects;
create policy "brand_auth_write" on storage.objects for all using (bucket_id = 'brand' and auth.uid() is not null) with check (bucket_id = 'brand' and auth.uid() is not null);
drop policy if exists "product_images_public_read" on storage.objects;
create policy "product_images_public_read" on storage.objects for select using (bucket_id = 'product-images');
drop policy if exists "product_images_auth_write" on storage.objects;
create policy "product_images_auth_write" on storage.objects for all using (bucket_id = 'product-images' and auth.uid() is not null) with check (bucket_id = 'product-images' and auth.uid() is not null);

-- ================================================================ Categorias iniciais (ZAYRON)
insert into public.categories (name, slug, active) values
  ('Acessórios','acessorios', true),
  ('Moda','moda', true),
  ('Casa & Decoração','casa-e-decoracao', true),
  ('Beleza','beleza', true),
  ('Eletrônicos','eletronicos', true),
  ('Esporte','esporte', true),
  ('Infantil','infantil', true),
  ('Outros','outros', true)
on conflict (slug) do nothing;

-- ================================================================ Funções RPC do chat
-- --- 1) VERBATIM de v4_40_3_chat_message_permissions.sql (Fios & Artes) ---
-- Regras: não lida + não respondida => Editar + Excluir;
--         lida + não respondida     => apenas Excluir;
--         lida + respondida         => Sem opções.
create or replace function public.get_seller_chat_message_actions(p_message_id uuid)
returns table(can_edit boolean, can_delete boolean)
language sql stable security definer set search_path=public
as $function$
with actor as (
  select id, role from public.profiles
  where id=auth.uid() and status='active'::public.user_status
), target as (
  select m.id,m.chat_id,m.sender_id,m.created_at,m.deleted_at,
         c.conversation_type,c.status,a.role actor_role
  from public.seller_chat_messages m
  join public.seller_chats c on c.id=m.chat_id
  join actor a on true
  where m.id=p_message_id
), accessible as (
  select t.* from target t
  where t.sender_id=auth.uid() and t.deleted_at is null and (
    (t.conversation_type='seller_customer'
      and t.actor_role<>'admin'::public.user_role
      and exists(select 1 from public.seller_chats c where c.id=t.chat_id and (c.seller_id=auth.uid() or c.customer_id=auth.uid())))
    or
    (t.conversation_type in('customer_support','seller_support')
      and t.status<>'closed'
      and (
        exists(select 1 from public.seller_chats c where c.id=t.chat_id and c.customer_id=auth.uid())
        or (t.actor_role='admin'::public.user_role and exists(select 1 from public.seller_chats c where c.id=t.chat_id and c.assigned_agent_id=auth.uid()))
      ))
    or
    (t.conversation_type='management_internal'
      and t.actor_role='admin'::public.user_role
      and exists(select 1 from public.seller_chat_participants p where p.chat_id=t.chat_id and p.user_id=auth.uid()))
  )
), flags as (
  select a.*,
    exists(select 1 from public.seller_chat_participants p where p.chat_id=a.chat_id and p.user_id<>auth.uid() and p.last_read_at is not null and p.last_read_at>=a.created_at) recipient_read,
    exists(select 1 from public.seller_chat_messages reply where reply.chat_id=a.chat_id and reply.sender_id<>auth.uid() and reply.created_at>a.created_at) recipient_replied
  from accessible a
)
select ((not recipient_read) and (not recipient_replied)) as can_edit,
       (not recipient_replied) as can_delete
from flags;
$function$;
grant execute on function public.get_seller_chat_message_actions(uuid) to authenticated;

create or replace function public.get_seller_chat_message_actions_bulk(p_chat_id uuid)
returns table(message_id uuid, can_edit boolean, can_delete boolean)
language sql stable security definer set search_path=public
as $function$
with actor as (
  select id, role from public.profiles
  where id=auth.uid() and status='active'::public.user_status
), target as (
  select m.id,m.chat_id,m.sender_id,m.created_at,m.deleted_at,
         c.conversation_type,c.status,a.role actor_role
  from public.seller_chat_messages m
  join public.seller_chats c on c.id=m.chat_id
  join actor a on true
  where m.chat_id=p_chat_id
), accessible as (
  select t.* from target t
  where t.sender_id=auth.uid() and t.deleted_at is null and (
    (t.conversation_type='seller_customer'
      and t.actor_role<>'admin'::public.user_role
      and exists(select 1 from public.seller_chats c where c.id=t.chat_id and (c.seller_id=auth.uid() or c.customer_id=auth.uid())))
    or
    (t.conversation_type in('customer_support','seller_support')
      and t.status<>'closed'
      and (
        exists(select 1 from public.seller_chats c where c.id=t.chat_id and c.customer_id=auth.uid())
        or (t.actor_role='admin'::public.user_role and exists(select 1 from public.seller_chats c where c.id=t.chat_id and c.assigned_agent_id=auth.uid()))
      ))
    or
    (t.conversation_type='management_internal'
      and t.actor_role='admin'::public.user_role
      and exists(select 1 from public.seller_chat_participants p where p.chat_id=t.chat_id and p.user_id=auth.uid()))
  )
), flags as (
  select a.id,
    exists(select 1 from public.seller_chat_participants p where p.chat_id=a.chat_id and p.user_id<>auth.uid() and p.last_read_at is not null and p.last_read_at>=a.created_at) recipient_read,
    exists(select 1 from public.seller_chat_messages reply where reply.chat_id=a.chat_id and reply.sender_id<>auth.uid() and reply.created_at>a.created_at) recipient_replied
  from accessible a
)
select id as message_id,
       ((not recipient_read) and (not recipient_replied)) as can_edit,
       (not recipient_replied) as can_delete
from flags;
$function$;
revoke all on function public.get_seller_chat_message_actions_bulk(uuid) from public;
grant execute on function public.get_seller_chat_message_actions_bulk(uuid) to authenticated;

-- --- 2) RECONSTRUÍDAS [SUPOSIÇÃO] — essenciais do chat vendedor↔cliente ---
-- O app chama estas RPCs; suas definições originais não estavam no repositório.
-- Foram reconstruídas a partir dos argumentos e do uso no index.html.
-- Revisar o formato exato do retorno (o app lê os campos abaixo).

create or replace function public.create_seller_chat(p_seller_id uuid, p_product_id uuid default null)
returns uuid language plpgsql security definer set search_path=public as $function$
declare v_chat uuid;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if auth.uid() = p_seller_id then raise exception 'cannot chat with yourself'; end if;
  select id into v_chat from public.seller_chats
   where conversation_type='seller_customer' and seller_id=p_seller_id and customer_id=auth.uid()
     and (p_product_id is null or product_id=p_product_id) and status<>'closed'
   order by updated_at desc limit 1;
  if v_chat is not null then return v_chat; end if;
  insert into public.seller_chats (seller_id, customer_id, product_id, conversation_type, status)
  values (p_seller_id, auth.uid(), p_product_id, 'seller_customer', 'open') returning id into v_chat;
  insert into public.seller_chat_participants (chat_id, user_id) values (v_chat, p_seller_id), (v_chat, auth.uid())
  on conflict do nothing;
  return v_chat;
end; $function$;
grant execute on function public.create_seller_chat(uuid, uuid) to authenticated;

create or replace function public.get_seller_chat(p_chat_id uuid)
returns setof public.seller_chats language sql stable security definer set search_path=public as $function$
  select * from public.seller_chats c where c.id=p_chat_id
  and (c.seller_id=auth.uid() or c.customer_id=auth.uid() or c.assigned_agent_id=auth.uid()
       or exists (select 1 from public.seller_chat_participants p where p.chat_id=c.id and p.user_id=auth.uid()));
$function$;
grant execute on function public.get_seller_chat(uuid) to authenticated;

create or replace function public.list_seller_chat_messages(p_chat_id uuid, p_limit integer default 60, p_before timestamptz default null)
returns setof public.seller_chat_messages language sql stable security definer set search_path=public as $function$
  select m.* from public.seller_chat_messages m
  where m.chat_id=p_chat_id and m.deleted_at is null
    and (p_before is null or m.created_at < p_before)
    and exists (select 1 from public.seller_chat_participants p where p.chat_id=m.chat_id and p.user_id=auth.uid())
  order by m.created_at desc limit greatest(p_limit,1);
$function$;
grant execute on function public.list_seller_chat_messages(uuid, integer, timestamptz) to authenticated;

create or replace function public.send_seller_chat_message(p_chat_id uuid, p_content text)
returns uuid language plpgsql security definer set search_path=public as $function$
declare v_id uuid;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if not exists (select 1 from public.seller_chat_participants p where p.chat_id=p_chat_id and p.user_id=auth.uid()) then
    raise exception 'not a participant';
  end if;
  insert into public.seller_chat_messages (chat_id, sender_id, content)
  values (p_chat_id, auth.uid(), p_content) returning id into v_id;
  update public.seller_chats set updated_at=now(), last_message_at=now() where id=p_chat_id;
  return v_id;
end; $function$;
grant execute on function public.send_seller_chat_message(uuid, text) to authenticated;

create or replace function public.mark_seller_chat_read(p_chat_id uuid)
returns void language sql security definer set search_path=public as $function$
  update public.seller_chat_participants set last_read_at=now()
  where chat_id=p_chat_id and user_id=auth.uid();
$function$;
grant execute on function public.mark_seller_chat_read(uuid) to authenticated;

create or replace function public.mark_seller_chat_unread(p_chat_id uuid)
returns void language sql security definer set search_path=public as $function$
  update public.seller_chat_participants set last_read_at=null
  where chat_id=p_chat_id and user_id=auth.uid();
$function$;
grant execute on function public.mark_seller_chat_unread(uuid) to authenticated;

create or replace function public.edit_seller_chat_message(p_message_id uuid, p_content text)
returns void language plpgsql security definer set search_path=public as $function$
declare v_flags record;
begin
  select * into v_flags from public.get_seller_chat_message_actions(p_message_id);
  if v_flags is null or not v_flags.can_edit then raise exception 'cannot edit this message'; end if;
  update public.seller_chat_messages set content=p_content, edited_at=now(), updated_at=now()
  where id=p_message_id and sender_id=auth.uid() and deleted_at is null;
end; $function$;
grant execute on function public.edit_seller_chat_message(uuid, text) to authenticated;

create or replace function public.delete_seller_chat_message(p_message_id uuid)
returns void language plpgsql security definer set search_path=public as $function$
declare v_flags record;
begin
  select * into v_flags from public.get_seller_chat_message_actions(p_message_id);
  if v_flags is null or not v_flags.can_delete then raise exception 'cannot delete this message'; end if;
  update public.seller_chat_messages set deleted_at=now() where id=p_message_id and sender_id=auth.uid();
end; $function$;
grant execute on function public.delete_seller_chat_message(uuid) to authenticated;

create or replace function public.delete_seller_chat(p_chat_id uuid)
returns void language sql security definer set search_path=public as $function$
  delete from public.seller_chats where id=p_chat_id
  and (seller_id=auth.uid() or customer_id=auth.uid());
$function$;
grant execute on function public.delete_seller_chat(uuid) to authenticated;

create or replace function public.get_seller_chat_section_counts()
returns table(section text, total_count bigint, unread_count bigint)
language sql stable security definer set search_path=public as $function$
  -- [SUPOSIÇÃO] Seções derivadas dos tipos de conversa. O app lê
  -- section / total_count / unread_count (unread = mensagens de outros
  -- participantes após last_read_at). Ajustar os rótulos se o app esperar
  -- outros nomes de seção.
  select 'sellers'::text as section,
         count(distinct c.id) as total_count,
         count(distinct c.id) filter (where exists (
           select 1 from public.seller_chat_messages m
           where m.chat_id=c.id and m.sender_id<>auth.uid() and m.deleted_at is null
             and m.created_at > coalesce((select p.last_read_at from public.seller_chat_participants p where p.chat_id=c.id and p.user_id=auth.uid()), '-infinity'::timestamptz)
         )) as unread_count
  from public.seller_chats c
  where c.conversation_type='seller_customer' and (c.seller_id=auth.uid() or c.customer_id=auth.uid())
  union all
  select 'support'::text,
         count(distinct c.id), count(distinct c.id) filter (where exists (
           select 1 from public.seller_chat_messages m
           where m.chat_id=c.id and m.sender_id<>auth.uid() and m.deleted_at is null
             and m.created_at > coalesce((select p.last_read_at from public.seller_chat_participants p where p.chat_id=c.id and p.user_id=auth.uid()), '-infinity'::timestamptz)
         ))
  from public.seller_chats c
  where c.conversation_type in ('customer_support','seller_support') and (c.customer_id=auth.uid() or c.assigned_agent_id=auth.uid())
  union all
  select 'management'::text,
         count(distinct c.id), count(distinct c.id) filter (where exists (
           select 1 from public.seller_chat_messages m
           where m.chat_id=c.id and m.sender_id<>auth.uid() and m.deleted_at is null
             and m.created_at > coalesce((select p.last_read_at from public.seller_chat_participants p where p.chat_id=c.id and p.user_id=auth.uid()), '-infinity'::timestamptz)
         ))
  from public.seller_chats c
  where c.conversation_type='management_internal'
    and exists (select 1 from public.seller_chat_participants p where p.chat_id=c.id and p.user_id=auth.uid());
$function$;
grant execute on function public.get_seller_chat_section_counts() to authenticated;

create or replace function public.set_seller_chat_status(p_chat_id uuid, p_status text)
returns void language sql security definer set search_path=public as $function$
  update public.seller_chats set status=p_status, updated_at=now() where id=p_chat_id
  and (seller_id=auth.uid() or customer_id=auth.uid() or assigned_agent_id=auth.uid());
$function$;
grant execute on function public.set_seller_chat_status(uuid, text) to authenticated;

-- --- 3) TODO — RPCs do app NÃO reconstruídas (definições originais não
-- estavam no repositório; portar do projeto ateliê-amigurumi via
-- Supabase Dashboard → Database → Functions, ou reimplementar):
--   Suporte: create_support_chat_for_user, create_support_ticket_with_message,
--     create_user_support_chat, create_management_chat, get_support_chat_meta,
--     list_support_agents, claim_support_chat, transfer_support_chat,
--     get_seller_chat (ok, acima), set_seller_chat_status (ok, acima)
--   Admin: admin_list_users, admin_delete_user, admin_delete_category,
--     admin_reactivate_product, admin_set_product_featured,
--     admin_remove_reported_comment, admin_ignore_comment_report,
--     review_product_moderation, review_category_request, review_seller_request,
--     send_admin_user_notification, send_user_notification,
--     clear_my_notifications, consume_stock_for_whatsapp, report_comment
-- Sem essas, as telas de Central de Suporte e Gestão do app retornam erro
-- de RPC; catálogo, sacola, favoritos, comentários, chat vendedor↔cliente
-- e área do vendedor funcionam com o que está neste arquivo.
-- ============================================================================
-- FIM — ZAYRON V1.0.0
-- ============================================================================
