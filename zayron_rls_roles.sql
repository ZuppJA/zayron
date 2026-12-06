-- ============================================================================
-- ZAYRON — endurecimento de papéis por RLS (Row Level Security)
-- Arquivo: zayron_rls_roles.sql — APLICAR DEPOIS de zayron_schema.sql e
-- de zayron_rls_fix.sql. Idempotente: pode ser executado mais de uma vez
-- sem erro (CREATE OR REPLACE / DROP IF EXISTS / ADD COLUMN IF NOT EXISTS).
--
-- O QUE ESTE ARQUIVO FAZ
--   Substitui as políticas permissivas da base (ex.: products_write_auth,
--   que liberava escrita para QUALQUER usuário autenticado) por políticas
--   que verificam o papel (role) do usuário no banco de dados.
--
-- A AMEAÇA QUE ELE FECHA
--   Antes, um cliente logado podia chamar a API do Supabase diretamente
--   com a chave pública do site (PostgREST) e, por exemplo: apagar
--   produtos de outros vendedores, criar categorias, promover a própria
--   conta a admin (UPDATE profiles SET role='admin'), ler conversas de
--   outros usuários ou suspender contas. O aplicativo (index.html) já
--   escondia essas ações na interface, mas a interface não é segurança:
--   a API aceitava tudo. Depois deste arquivo, o banco nega essas
--   operações mesmo com a chave pública em mãos.
--
-- O QUE ESTE ARQUIVO NÃO MUDA (deliberado)
--   * GRANTs de zayron_rls_fix.sql — NÃO revogados. O papel anon continua
--     podendo ler o catálogo (é o que faz o site abrir sem login).
--   * Funções RPC SECURITY DEFINER do chat (create_seller_chat,
--     send_seller_chat_message, etc.) — continuam funcionando, pois
--     SECURITY DEFINER contorna o RLS por desenho. O chat continua sendo
--     acessado pelas RPCs, não por acesso direto às tabelas.
--   * Configurações de Auth, buckets do Storage e as políticas do Storage
--     (ver "FICOU DE FORA" no fim do arquivo).
--   * NUNCA usar "FORCE ROW LEVEL SECURITY" nas tabelas: ele faria o
--     próprio dono do banco passar pelas políticas e quebraria o trigger
--     handle_new_user (seção 0.3).
--
-- COMO APLICAR
--   Supabase Dashboard → projeto zayron → SQL Editor → New query → colar
--   este arquivo inteiro → Run. Depois rode as verificações da seção 5
--   (parte é comentário: exige personificar papéis no banco real).
--
-- BOOTSTRAP DO PRIMEIRO ADMIN (importante)
--   Não existe cadastro de admin no site: todo mundo nasce 'client' e
--   ninguém pode se promover (o trigger da seção 4 bloqueia). O primeiro
--   admin precisa ser criado à mão no SQL Editor, como dono do banco:
--     update public.profiles set role = 'admin'
--     where id = '<uuid do usuário>';
--   A Gestão aprova pedidos de vendedor pela RPC review_seller_request
--   (ainda TODO no schema) ou, provisoriamente, com o mesmo UPDATE acima
--   trocando role para 'seller'.
-- ============================================================================

-- ================================================================
-- SEÇÃO 0 — PRÉ-REQUISITOS (lacunas encontradas no inventário)
-- Estas NÃO são regras de RLS: são falhas do esquema atual que
-- impedem o próprio aplicativo de funcionar e sem as quais as
-- políticas abaixo nem poderiam ser criadas. Estão separadas aqui
-- para poderem ser revisadas/removidas independentemente.
-- ================================================================

-- 0.1 A função getComments() do app filtra comentários por
--     status = 'approved', mas a tabela comments NÃO tinha a coluna
--     status. Sem ela, a listagem de comentários falha e as políticas
--     de leitura de comentários (seção 3) nem compilam.
alter table public.comments
  add column if not exists status text not null default 'approved';

-- 0.2 O app grava publication_status = 'hidden' (ocultar produto:
--     saveProduct e setSellerPublication), mas o CHECK do schema só
--     aceitava ('draft','published'). Sem este ajuste, ocultar um
--     produto falha com erro de CHECK.
alter table public.products drop constraint if exists products_publication_status_check;
alter table public.products
  add constraint products_publication_status_check
  check (publication_status in ('draft','published','hidden'));

-- 0.3 NÃO EXISTIA nenhum mecanismo de criação de perfil no cadastro.
--     O app faz signUp com metadados (name, whatsapp, birth_date,
--     gender) e depois lê public.profiles — mas nenhum trigger e
--     nenhum INSERT criavam a linha. Na prática, após o cadastro o
--     loadProfile() não achava o perfil e o app deslogava o usuário.
--     Este trigger (padrão oficial do Supabase) cria o perfil na hora
--     do cadastro, com role 'client' e status 'active'.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $function$
declare
  v_birth date;
begin
  if (new.raw_user_meta_data ->> 'birth_date') ~ '^\d{4}-\d{2}-\d{2}$' then
    v_birth := (new.raw_user_meta_data ->> 'birth_date')::date;
  end if;
  insert into public.profiles (id, name, whatsapp, birth_date, gender, role, status)
  values (
    new.id,
    nullif(new.raw_user_meta_data ->> 'name', ''),
    nullif(new.raw_user_meta_data ->> 'whatsapp', ''),
    v_birth,
    nullif(new.raw_user_meta_data ->> 'gender', ''),
    'client',
    'active'
  )
  on conflict (id) do nothing;
  return new;
end;
$function$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- ================================================================
-- SEÇÃO 1 — FUNÇÕES AUXILIARES (SECURITY DEFINER)
-- Por que SECURITY DEFINER: uma política que consulta public.profiles
-- diretamente entraria em recursão infinita (a política de profiles
-- chamaria a si mesma). As funções com SECURITY DEFINER leem profiles
-- contornando o RLS, então as políticas podem usá-las sem recursão.
-- search_path travado em public (proteção contra hijack de schema) e
-- EXECUTE liberado só para anon/authenticated/service_role.
-- ================================================================

create or replace function public.my_role()
returns public.user_role
language sql stable security definer set search_path = public
as $$
  select role from public.profiles where id = auth.uid();
$$;

create or replace function public.my_status()
returns public.user_status
language sql stable security definer set search_path = public
as $$
  select status from public.profiles where id = auth.uid();
$$;

create or replace function public.is_admin()
returns boolean
language sql stable security definer set search_path = public
as $$
  select public.my_role() = 'admin'::public.user_role
     and public.my_status() = 'active'::public.user_status;
$$;

create or replace function public.is_seller()
returns boolean
language sql stable security definer set search_path = public
as $$
  select public.my_role() = 'seller'::public.user_role
     and public.my_status() = 'active'::public.user_status;
$$;

create or replace function public.is_seller_or_admin()
returns boolean
language sql stable security definer set search_path = public
as $$
  select public.my_role() in ('seller'::public.user_role, 'admin'::public.user_role)
     and public.my_status() = 'active'::public.user_status;
$$;

-- Participante do chat? (lê seller_chat_participants contornando o RLS;
-- usar direto na política causaria recursão entre as tabelas de chat.)
create or replace function public.is_chat_participant(p_chat_id uuid)
returns boolean
language sql stable security definer set search_path = public
as $$
  select exists (
    select 1 from public.seller_chat_participants
    where chat_id = p_chat_id and user_id = auth.uid()
  );
$$;

-- Dono do produto? (para as políticas de product_categories/images.)
create or replace function public.is_product_owner(p_product_id uuid)
returns boolean
language sql stable security definer set search_path = public
as $$
  select exists (
    select 1 from public.products
    where id = p_product_id and seller_id = auth.uid()
  );
$$;

revoke all on function public.my_role() from public;
revoke all on function public.my_status() from public;
revoke all on function public.is_admin() from public;
revoke all on function public.is_seller() from public;
revoke all on function public.is_seller_or_admin() from public;
revoke all on function public.is_chat_participant(uuid) from public;
revoke all on function public.is_product_owner(uuid) from public;
grant execute on function public.my_role() to anon, authenticated, service_role;
grant execute on function public.my_status() to anon, authenticated, service_role;
grant execute on function public.is_admin() to anon, authenticated, service_role;
grant execute on function public.is_seller() to anon, authenticated, service_role;
grant execute on function public.is_seller_or_admin() to anon, authenticated, service_role;
grant execute on function public.is_chat_participant(uuid) to anon, authenticated, service_role;
grant execute on function public.is_product_owner(uuid) to anon, authenticated, service_role;

-- Garante o RLS ligado nas 16 tabelas (não muda nada se já estava).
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

-- ================================================================
-- SEÇÃO 2 — REMOVE AS POLÍTICAS PERMISSIVAS (uma a uma, explícito)
-- NÃO removidas (já eram restritas e continuam valendo):
--   cart_items_own, favorites_own, seller_follows_own
--   (FOR ALL usando auth.uid() = user_id — dono apenas).
-- ================================================================

drop policy if exists "categories_read_all" on public.categories;
drop policy if exists "categories_write_auth" on public.categories;

drop policy if exists "products_read_all" on public.products;
drop policy if exists "products_write_auth" on public.products;

drop policy if exists "product_categories_read_all" on public.product_categories;
drop policy if exists "product_categories_write_auth" on public.product_categories;

drop policy if exists "product_images_read_all" on public.product_images;
drop policy if exists "product_images_write_auth" on public.product_images;

drop policy if exists "profiles_read_all" on public.profiles;
drop policy if exists "profiles_write_own" on public.profiles;
drop policy if exists "profiles_insert_own" on public.profiles;

drop policy if exists "comments_read_all" on public.comments;
drop policy if exists "comments_write_auth" on public.comments;

drop policy if exists "comment_reports_auth" on public.comment_reports;

drop policy if exists "category_requests_auth" on public.category_requests;

drop policy if exists "seller_requests_auth" on public.seller_requests;

drop policy if exists "notifications_own" on public.notifications;

drop policy if exists "seller_chats_participant" on public.seller_chats;

drop policy if exists "seller_chat_participants_self" on public.seller_chat_participants;

drop policy if exists "seller_chat_messages_participant" on public.seller_chat_messages;

-- ================================================================
-- SEÇÃO 3 — POLÍTICAS POR PAPEL
-- Convenção de nomes: <tabela>_<operação>_<quem>. Políticas permissivas
-- somam (basta UMA permitir). Não há política = negado.
-- ================================================================

-- ---------------------------------------------------------------- categories
-- Leitura pública (o catálogo abre sem login). Escrita só da Gestão.
create policy "categories_select_public" on public.categories
  for select to anon, authenticated using (true);
create policy "categories_insert_admin" on public.categories
  for insert to authenticated with check (public.is_admin());
create policy "categories_update_admin" on public.categories
  for update to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "categories_delete_admin" on public.categories
  for delete to authenticated using (public.is_admin());

-- ---------------------------------------------------------------- products
-- Leitura: o que é público (publicado + ativo + aprovado), o próprio
-- produto do vendedor (ele precisa ver rascunhos/ocultos na área dele)
-- ou tudo, para a Gestão. Visitante vê só o catálogo público.
create policy "products_select_catalog" on public.products
  for select to anon, authenticated using (
    (publication_status = 'published' and active is true and moderation_status = 'approved')
    or seller_id = auth.uid()
    or public.is_admin()
  );
-- Criação pelo vendedor: só produto próprio, sem destaque e já aprovado
-- (destaque e aprovação são privilégios da Gestão; o padrão do app já
--  é featured=false e moderation_status='approved' — ver duplicate).
create policy "products_insert_seller" on public.products
  for insert to authenticated with check (
    public.is_seller()
    and seller_id = auth.uid()
    and featured is false
    and moderation_status = 'approved'
  );
-- Criação pela Gestão em nome de um vendedor (saveProduct com pfSeller).
create policy "products_insert_admin" on public.products
  for insert to authenticated with check (public.is_admin());
-- Edição: dono (publicação, preço, estoque...) ou Gestão (destaque, etc.).
-- O trigger da seção 4 impede o vendedor de se auto-aprovar ou de se
-- destacar, mesmo que a política deixe passar.
create policy "products_update_owner" on public.products
  for update to authenticated
  using (seller_id = auth.uid() and public.is_seller())
  with check (seller_id = auth.uid() and public.is_seller());
create policy "products_update_admin" on public.products
  for update to authenticated
  using (public.is_admin()) with check (public.is_admin());
-- Exclusão: dono ou Gestão.
create policy "products_delete_owner" on public.products
  for delete to authenticated using (seller_id = auth.uid() and public.is_seller());
create policy "products_delete_admin" on public.products
  for delete to authenticated using (public.is_admin());

-- ---------------------------------------------------------------- product_categories
-- Leitura pública. Escrita: dono do produto ou Gestão. Sem UPDATE
-- (o app faz delete + insert para trocar as categorias).
create policy "product_categories_select_public" on public.product_categories
  for select to anon, authenticated using (true);
create policy "product_categories_insert_owner" on public.product_categories
  for insert to authenticated with check (
    (public.is_seller() and public.is_product_owner(product_id)) or public.is_admin()
  );
create policy "product_categories_delete_owner" on public.product_categories
  for delete to authenticated using (
    (public.is_seller() and public.is_product_owner(product_id)) or public.is_admin()
  );

-- ---------------------------------------------------------------- product_images
-- Leitura pública. Escrita (inclui reordenar): dono do produto ou Gestão.
create policy "product_images_select_public" on public.product_images
  for select to anon, authenticated using (true);
create policy "product_images_insert_owner" on public.product_images
  for insert to authenticated with check (
    (public.is_seller() and public.is_product_owner(product_id)) or public.is_admin()
  );
create policy "product_images_update_owner" on public.product_images
  for update to authenticated
  using ((public.is_seller() and public.is_product_owner(product_id)) or public.is_admin())
  with check ((public.is_seller() and public.is_product_owner(product_id)) or public.is_admin());
create policy "product_images_delete_owner" on public.product_images
  for delete to authenticated using (
    (public.is_seller() and public.is_product_owner(product_id)) or public.is_admin()
  );

-- ---------------------------------------------------------------- profiles
-- Leitura pública (o app exibe nome/WhatsApp de vendedores no catálogo).
-- Atenção: isso expõe o whatsapp do vendedor a qualquer visitante —
-- é o comportamento atual do app (loadAll seleciona whatsapp). Ver
-- "FICOU DE FORA" no fim do arquivo.
create policy "profiles_select_public" on public.profiles
  for select to anon, authenticated using (true);
-- Cadastro direto (reserva caso o trigger 0.3 falhe): só a própria linha,
-- sempre como cliente ativo. Promoção a seller/admin por aqui é negada.
create policy "profiles_insert_own_client" on public.profiles
  for insert to authenticated with check (
    auth.uid() = id and role = 'client' and status = 'active'
  );
-- O usuário edita os próprios dados (nome, WhatsApp, dados da loja...).
-- role/status NÃO podem mudar por aqui: o trigger da seção 4 bloqueia.
create policy "profiles_update_own" on public.profiles
  for update to authenticated
  using (auth.uid() = id) with check (auth.uid() = id);
-- A Gestão muda status (suspender/reativar) e papel (via RPC de revisão).
create policy "profiles_update_admin" on public.profiles
  for update to authenticated
  using (public.is_admin()) with check (public.is_admin());
-- Exclusão de conta: só a Gestão (via RPC admin_delete_user).
create policy "profiles_delete_admin" on public.profiles
  for delete to authenticated using (public.is_admin());

-- ---------------------------------------------------------------- cart_items, favorites, seller_follows
-- Políticas existentes (cart_items_own, favorites_own, seller_follows_own)
-- já eram "dono apenas" e foram MANTIDAS — não há nada a trocar aqui.

-- ---------------------------------------------------------------- comments
-- Leitura: comentário aprovado (público), o próprio ou qualquer um para
-- a Gestão (moderação). Exige a coluna status (seção 0.1).
create policy "comments_select_public" on public.comments
  for select to anon, authenticated using (
    status = 'approved' or user_id = auth.uid() or public.is_admin()
  );
-- Publicar: qualquer usuário logado, sempre como autor.
create policy "comments_insert_own" on public.comments
  for insert to authenticated with check (auth.uid() = user_id);
-- Editar/excluir: autor ou Gestão. O trigger da seção 4 impede o autor
-- de trocar product_id, user_id ou status do próprio comentário.
create policy "comments_update_own" on public.comments
  for update to authenticated
  using (auth.uid() = user_id) with check (auth.uid() = user_id);
create policy "comments_update_admin" on public.comments
  for update to authenticated
  using (public.is_admin()) with check (public.is_admin());
create policy "comments_delete_own" on public.comments
  for delete to authenticated using (auth.uid() = user_id);
create policy "comments_delete_admin" on public.comments
  for delete to authenticated using (public.is_admin());

-- ---------------------------------------------------------------- comment_reports
-- Denúncias: só a Gestão lê e resolve. Criar: qualquer usuário logado,
-- sempre como denunciante (o app usa a RPC report_comment, que é
-- SECURITY DEFINER; esta política é o caminho direto equivalente).
create policy "comment_reports_select_admin" on public.comment_reports
  for select to authenticated using (public.is_admin());
create policy "comment_reports_insert_own" on public.comment_reports
  for insert to authenticated with check (auth.uid() = reporter_user_id);
create policy "comment_reports_update_admin" on public.comment_reports
  for update to authenticated
  using (public.is_admin()) with check (public.is_admin());
create policy "comment_reports_delete_admin" on public.comment_reports
  for delete to authenticated using (public.is_admin());

-- ---------------------------------------------------------------- category_requests
-- Pedido de categoria: o autor vê o próprio, a Gestão vê todos e resolve.
create policy "category_requests_select" on public.category_requests
  for select to authenticated using (user_id = auth.uid() or public.is_admin());
create policy "category_requests_insert_own" on public.category_requests
  for insert to authenticated with check (auth.uid() = user_id);
create policy "category_requests_update_admin" on public.category_requests
  for update to authenticated
  using (public.is_admin()) with check (public.is_admin());
create policy "category_requests_delete_admin" on public.category_requests
  for delete to authenticated using (public.is_admin());

-- ---------------------------------------------------------------- seller_requests
-- Pedido para virar vendedor: o autor vê o próprio (o app lê o último
-- pedido em loadAll), a Gestão vê os pendentes e resolve.
create policy "seller_requests_select" on public.seller_requests
  for select to authenticated using (user_id = auth.uid() or public.is_admin());
create policy "seller_requests_insert_own" on public.seller_requests
  for insert to authenticated with check (auth.uid() = user_id);
create policy "seller_requests_update_admin" on public.seller_requests
  for update to authenticated
  using (public.is_admin()) with check (public.is_admin());
create policy "seller_requests_delete_admin" on public.seller_requests
  for delete to authenticated using (public.is_admin());

-- ---------------------------------------------------------------- notifications
-- Ler: destinatário ou Gestão. Criar: só a Gestão (o app cria via RPCs
-- SECURITY DEFINER: send_user_notification / send_admin_user_notification).
-- Marcar como lida / apagar: destinatário ou Gestão.
create policy "notifications_select" on public.notifications
  for select to authenticated using (user_id = auth.uid() or public.is_admin());
create policy "notifications_insert_admin" on public.notifications
  for insert to authenticated with check (public.is_admin());
create policy "notifications_update" on public.notifications
  for update to authenticated
  using (user_id = auth.uid() or public.is_admin())
  with check (user_id = auth.uid() or public.is_admin());
create policy "notifications_delete" on public.notifications
  for delete to authenticated using (user_id = auth.uid() or public.is_admin());

-- ---------------------------------------------------------------- seller_chats
-- Ler: vendedor, cliente, agente designado, participante ou Gestão.
-- Escrita DIRETA: só a Gestão. Participantes escrevem SOMENTE pelas
-- RPCs (create/get/send/mark/edit/delete/set_status), que são
-- SECURITY DEFINER e já verificam participação internamente.
create policy "seller_chats_select_participant" on public.seller_chats
  for select to authenticated using (
    seller_id = auth.uid()
    or customer_id = auth.uid()
    or assigned_agent_id = auth.uid()
    or public.is_chat_participant(id)
    or public.is_admin()
  );
create policy "seller_chats_insert_admin" on public.seller_chats
  for insert to authenticated with check (public.is_admin());
create policy "seller_chats_update_admin" on public.seller_chats
  for update to authenticated
  using (public.is_admin()) with check (public.is_admin());
create policy "seller_chats_delete_admin" on public.seller_chats
  for delete to authenticated using (public.is_admin());

-- ---------------------------------------------------------------- seller_chat_participants
-- Ler: a própria linha, qualquer participante do chat ou a Gestão.
-- (O app lê os participantes direto em resolveChatMessageActionFlags.)
-- Escrita direta: só a Gestão; a entrada/saída de participantes é
-- feita pelas RPCs de chat.
create policy "seller_chat_participants_select" on public.seller_chat_participants
  for select to authenticated using (
    user_id = auth.uid()
    or public.is_chat_participant(chat_id)
    or public.is_admin()
  );
create policy "seller_chat_participants_insert_admin" on public.seller_chat_participants
  for insert to authenticated with check (public.is_admin());
create policy "seller_chat_participants_update_admin" on public.seller_chat_participants
  for update to authenticated
  using (public.is_admin()) with check (public.is_admin());
create policy "seller_chat_participants_delete_admin" on public.seller_chat_participants
  for delete to authenticated using (public.is_admin());

-- ---------------------------------------------------------------- seller_chat_messages
-- Ler: participante do chat ou Gestão. Escrita direta: só a Gestão;
-- participantes enviam/editam/apagam SOMENTE pelas RPCs.
create policy "seller_chat_messages_select_participant" on public.seller_chat_messages
  for select to authenticated using (
    public.is_chat_participant(chat_id) or public.is_admin()
  );
create policy "seller_chat_messages_insert_admin" on public.seller_chat_messages
  for insert to authenticated with check (public.is_admin());
create policy "seller_chat_messages_update_admin" on public.seller_chat_messages
  for update to authenticated
  using (public.is_admin()) with check (public.is_admin());
create policy "seller_chat_messages_delete_admin" on public.seller_chat_messages
  for delete to authenticated using (public.is_admin());

-- ================================================================
-- SEÇÃO 4 — TRAVAS DE COLUNA (triggers)
-- O RLS não enxerga o valor ANTIGO da linha (não há "OLD" em
-- WITH CHECK), então a proteção de "não pode mudar o próprio papel"
-- precisa de trigger. O trigger dispara mesmo quando a política deixa
-- passar, e vale também para RPCs SECURITY DEFINER chamadas por
-- não-admin (a checagem usa auth.uid(), que continua sendo o autor
-- da chamada). Acesso direto ao banco (auth.uid() nulo, ex.: SQL
-- Editor) passa — o dono do banco já pode tudo mesmo, e é assim que
-- se faz o bootstrap do primeiro admin.
-- ================================================================

-- 4.1 profiles: ninguém muda o próprio role/status (só a Gestão).
create or replace function public.protect_profile_privileges()
returns trigger
language plpgsql
security definer
set search_path = public
as $function$
begin
  if (old.role is distinct from new.role or old.status is distinct from new.status)
     and auth.uid() is not null
     and not public.is_admin() then
    raise exception 'only an admin can change role or status';
  end if;
  return new;
end;
$function$;

drop trigger if exists trg_protect_profile_privileges on public.profiles;
create trigger trg_protect_profile_privileges
  before update on public.profiles
  for each row execute function public.protect_profile_privileges();

-- 4.2 products: o vendedor não pode se auto-destacar, se auto-aprovar
--     nem transferir o produto para outro vendedor. Permitido: tirar o
--     próprio destaque (featured true -> false) e reenviar um produto
--     suspenso para análise (suspended -> pending_review), que é o
--     fluxo de correção do app (saveProduct / isSellerCorrection).
create or replace function public.protect_product_privileges()
returns trigger
language plpgsql
security definer
set search_path = public
as $function$
begin
  if auth.uid() is not null and not public.is_admin() then
    if new.seller_id is distinct from old.seller_id then
      raise exception 'only an admin can change the product owner';
    end if;
    if new.featured is true and coalesce(old.featured, false) is false then
      raise exception 'only an admin can feature a product';
    end if;
    if new.moderation_status = 'approved'
       and old.moderation_status is distinct from 'approved' then
      raise exception 'only an admin can approve a product';
    end if;
  end if;
  return new;
end;
$function$;

drop trigger if exists trg_protect_product_privileges on public.products;
create trigger trg_protect_product_privileges
  before update on public.products
  for each row execute function public.protect_product_privileges();

-- 4.3 comments: o autor não pode mover o comentário para outro produto,
--     trocar o autor nem mudar o status (moderação é da Gestão).
create or replace function public.protect_comment_columns()
returns trigger
language plpgsql
security definer
set search_path = public
as $function$
begin
  if auth.uid() is not null and not public.is_admin() then
    if new.product_id is distinct from old.product_id
       or new.user_id is distinct from old.user_id
       or new.status is distinct from old.status then
      raise exception 'only an admin can change comment product, author or status';
    end if;
  end if;
  return new;
end;
$function$;

drop trigger if exists trg_protect_comment_columns on public.comments;
create trigger trg_protect_comment_columns
  before update on public.comments
  for each row execute function public.protect_comment_columns();

-- ================================================================
-- SEÇÃO 5 — VERIFICAÇÃO
-- A consulta abaixo roda no SQL Editor e lista as políticas ativas.
-- Os demais testes são COMENTÁRIO: exigem personificar cada papel no
-- banco real (o SQL Editor roda como dono do banco e IGNORA o RLS).
-- ================================================================

select schemaname, tablename, policyname, cmd, roles
from pg_policies
where schemaname = 'public'
order by tablename, policyname;

-- COMO TESTAR CADA PAPEL (no SQL Editor, um bloco por vez):
--   -- Personifica um usuário (troque <uuid> pelo id real):
--   select set_config('request.jwt.claims',
--     '{"sub":"<uuid>","role":"authenticated"}', true);
--   select auth.uid();  -- deve mostrar o <uuid>
--   -- Para voltar ao modo dono do banco: select set_config('request.jwt.claims','',true);
--   -- Para testar como visitante: select set_config('request.jwt.claims','{"role":"anon"}',true);
--
-- CHECKS ESPERADOS (rodar com o usuário personificado):
--   1. Anon lê o catálogo:
--        select count(*) from public.categories;          -- 8
--        select count(*) from public.products
--         where publication_status='published';           -- só públicos
--        insert into public.categories (name, slug) values ('X','x');
--        -- ERRO: new row violates row-level security policy
--   2. Cliente NÃO escala o próprio papel (dispara o trigger 4.1):
--        update public.profiles set role='admin' where id = auth.uid();
--        -- ERRO: only an admin can change role or status
--   3. Cliente NÃO edita o perfil de outro (0 linhas, sem erro):
--        update public.profiles set name='Roubado'
--         where id <> auth.uid();                          -- UPDATE 0
--   4. Cliente NÃO cria produto de outro vendedor:
--        insert into public.products (seller_id, name, price)
--        values ('<uuid-de-outro>', 'Golpe', 1);           -- ERRO RLS
--   5. Vendedor NÃO se destaca (política de insert):
--        insert into public.products
--          (seller_id, name, price, featured)
--        values (auth.uid(), 'Meu', 10, true);             -- ERRO RLS
--      Vendedor criando normal (featured omitido) funciona:
--        insert into public.products (seller_id, name, price)
--        values (auth.uid(), 'Meu', 10) returning id;      -- OK
--   6. Vendedor NÃO se auto-aprova após suspensão (trigger 4.2):
--        update public.products set moderation_status='approved'
--         where id='<produto suspenso próprio>';            -- ERRO trigger
--      Reenvio para análise funciona:
--        update public.products set moderation_status='pending_review'
--         where id='<produto suspenso próprio>';            -- OK
--   7. Cliente NÃO lê conversa alheia:
--        select count(*) from public.seller_chat_messages
--         where chat_id='<chat de outros>';                 -- 0
--   8. Admin (personificar o uuid do admin) gerencia:
--        insert into public.categories (name, slug) values ('Teste','teste');
--        -- OK; depois: delete from public.categories where slug='teste';
--   9. Cadastro cria perfil (verificar após um signUp real):
--        select id, role, status from public.profiles
--         order by created_at desc limit 1;                -- role='client'
--  10. Fluxo do app sem login continua igual (abrir o site, ver o
--      catálogo, abrir um produto e ler os comentários).
--
-- FICOU DE FORA (próximos passos, não incluídos aqui de propósito)
--   * Storage (bucket "product-images"): hoje QUALQUER usuário logado
--     pode subir/apagar qualquer arquivo do bucket (brand_auth_write /
--     product-images_auth_write). Endurecer exige amarrar o caminho do
--     arquivo ao dono do produto — mudar junto com o upload no app.
--   * profiles.whatsapp é lido publicamente pelo app (loadAll). Para
--     esconder, o app precisaria parar de selecionar a coluna para
--     visitantes (REVOKE de coluna quebraria o loadAll atual).
--   * RPCs de suporte/gestão ainda TODO no schema (review_seller_request,
--     review_product_moderation, send_user_notification, report_comment,
--     etc.): quando forem criadas, DEVEM ser SECURITY DEFINER e checar
--     public.is_admin() internamente, como já fazem as RPCs de chat.
--   * Exclusão em cascata (delete de produto apaga imagens/categorias
--     filhas): o Postgres não aplica RLS a deletes em cascata por FK,
--     mas vale confirmar no teste ao vivo (check 5/6 acima + excluir
--     um produto com imagens como vendedor).
-- ============================================================================
-- FIM — zayron_rls_roles.sql
-- ============================================================================
