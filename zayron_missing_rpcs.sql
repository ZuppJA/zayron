-- ============================================================================
-- ZAYRON — RPCs que faltavam + correções de funções existentes
-- Arquivo: zayron_missing_rpcs.sql — APLICAR DEPOIS de zayron_schema.sql,
-- de zayron_rls_fix.sql e de zayron_rls_roles.sql. Idempotente: pode ser
-- executado mais de uma vez (CREATE OR REPLACE / DROP IF EXISTS / DO
-- com checagem de existência). Não modifica os outros arquivos.
--
-- O QUE ESTE ARQUIVO FAZ
--   O app (index.html) chama 39 RPCs; só 12 existiam no banco. As outras
--   27 retornavam "Could not find the function ... in the schema cache"
--   — entre elas create_user_support_chat (abrir chamado) e
--   review_seller_request (aprovar vendedor na Gestão), as duas falhas
--   confirmadas em teste ao vivo em 2026-12-06. Este arquivo cria as 27
--   que faltavam e corrige 6 das 12 existentes, cujos parâmetros ou
--   retornos não batiam com o que o app envia/lê.
--
--   NOVAS (27): list_seller_chats, list_support_chats,
--     create_user_support_chat, create_support_ticket_with_message,
--     get_support_chat_meta, claim_support_chat, transfer_support_chat,
--     list_support_agents, create_management_chat,
--     create_support_chat_for_user, review_seller_request,
--     review_category_request, review_product_moderation,
--     admin_suspend_product, admin_reactivate_product,
--     admin_set_product_featured, admin_delete_category, admin_list_users,
--     admin_delete_user, admin_ignore_comment_report,
--     admin_remove_reported_comment, report_comment,
--     send_admin_user_notification, send_admin_announcement,
--     send_admin_seller_announcement, clear_my_notifications,
--     consume_stock_for_whatsapp.
--   CORRIGIDAS (6): send_seller_chat_message, edit_seller_chat_message,
--     delete_seller_chat_message, list_seller_chat_messages,
--     get_seller_chat, get_seller_chat_section_counts.
--
-- SEGURANÇA
--   Todas as funções são SECURITY DEFINER com search_path travado em
--   public e verificam o papel do autor internamente com os helpers
--   existentes (is_admin(), is_seller(), my_role(), my_status()). EXECUTE
--   é liberado só para authenticated; anon não executa nenhuma delas
--   (todas exigem login e devolvem erro sem ele). As funções de ajuda
--   internas (_notify_user, _display_name, _chat_list_base) não têm
--   GRANT para ninguém além do dono do banco.
--
-- PREMISAS RECONSTRUÍDAS (o comportamento exato não estava em lugar
-- nenhum; foi deduzido dos call sites no index.html — ver seção de
-- notas no fim do arquivo antes de considerar algo "definitivo"):
--   1. create_user_support_chat devolve o chamado ABERTO do autor ou
--      NULL se não houver (o app mostra o rascunho da primeira mensagem
--      quando recebe NULL); ela NÃO cria o chat.
--   2. seller_chat_messages.content foi renomeada para message: o app
--      só lê m.message / m.sender_name / m.sender_role (nunca .content);
--      com a coluna errada, as mensagens renderizavam em branco e o
--      realtime também chegava sem texto. A coluna era uma inferência do
--      schema ([SUPOSIÇÃO]).
--   3. As funções de lista devolvem as colunas calculadas que o app lê:
--      other_user_name, context_label, last_message_preview, unread_count
--      e total_count (contagem da página, igual em todas as linhas).
--   4. send/edit/delete de mensagem agora devolvem a linha da mensagem
--      (o app funde a linha devolvida no estado local).
--   5. Moderação de produto: aprovar => moderation_status='approved' e
--      active=true; reprovar/suspender => moderation_status='suspended'
--      + moderation_note=motivo; reativar => approved + active=true.
--   6. admin_remove_reported_comment marca comments.status='removed'
--      (nenhum outro status de comentário existe no app; só 'approved'
--      é exibido) e resolve a denúncia.
--   7. admin_delete_user recusa excluir a si mesmo e outros admins, e
--      apaga de auth.users (a cascata apaga o perfil e os dados).
--   8. Índices únicos parciais anti-duplicata (pedido de vendedor e de
--      categoria pendentes): as mensagens de erro do app ("já está
--      pendente", "já solicitou") pressupõem essa trava no banco.
--   9. is_admin()/is_seller()/is_seller_or_admin() passam a devolver
--      false (e não NULL) quando o autor não tem perfil — NULL num IF
--      do PL/pgSQL não dispara o raise e deixaria passar um não-admin.
--  10. send_user_notification NÃO é chamada pelo app (só
--      send_admin_user_notification) e por isso NÃO foi criada.
--  11. Os textos das notificações criadas pelas RPCs são reconstrução
--      (os toasts do app dizem que o vendedor/usuário é notificado).
-- ============================================================================

-- ================================================================
-- SEÇÃO 0 — CORREÇÕES DE ESQUEMA (pré-requisitos)
-- ================================================================

-- 0.1 A coluna de texto da mensagem do chat era "content", mas o app
--     só lê "message" (m.message, m.sender_name, m.sender_role). Sem
--     a renomeação, as mensagens listadas/enviadas renderizam em branco
--     e o realtime também chega sem texto. A tabela comments mantém
--     "content" (lá o app usa content de verdade).
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'seller_chat_messages'
      AND column_name = 'content'
  ) THEN
    ALTER TABLE public.seller_chat_messages RENAME COLUMN content TO message;
  END IF;
END $$;

-- 0.2 Trava anti-duplicata: um usuário não pode ter dois pedidos
--     pendentes do mesmo tipo (o app já bloqueia na interface e trata
--     o erro de duplicata; sem o índice, a trava não existia no banco).
CREATE UNIQUE INDEX IF NOT EXISTS idx_seller_requests_one_pending
  ON public.seller_requests (user_id) WHERE status = 'pending';
CREATE UNIQUE INDEX IF NOT EXISTS idx_category_requests_one_pending
  ON public.category_requests (user_id, slug) WHERE status = 'pending';

-- ================================================================
-- SEÇÃO 1 — AJUDAS INTERNAS + ENDURECIMENTO DOS HELPERS
-- ================================================================

-- 1.1 is_admin()/is_seller()/is_seller_or_admin() devolviam NULL (e não
--     false) quando o autor não tinha linha em profiles. Em política RLS
--     NULL vira falso e está tudo bem, mas num IF do PL/pgSQL o NULL
--     NÃO dispara o raise — um sem-perfil passaria na checagem. Versões
--     à prova de NULL (mesma assinatura e mesmo comportamento para quem
--     tem perfil).
create or replace function public.is_admin()
returns boolean
language sql stable security definer set search_path = public
as $$
  select coalesce(
    public.my_role() = 'admin'::public.user_role
    and public.my_status() = 'active'::public.user_status,
    false
  );
$$;

create or replace function public.is_seller()
returns boolean
language sql stable security definer set search_path = public
as $$
  select coalesce(
    public.my_role() = 'seller'::public.user_role
    and public.my_status() = 'active'::public.user_status,
    false
  );
$$;

create or replace function public.is_seller_or_admin()
returns boolean
language sql stable security definer set search_path = public
as $$
  select coalesce(
    public.my_role() in ('seller'::public.user_role, 'admin'::public.user_role)
    and public.my_status() = 'active'::public.user_status,
    false
  );
$$;

-- 1.2 Nome de exibição ("Nome Sobrenome" ou "Usuário").
create or replace function public._display_name(p_user_id uuid)
returns text
language sql stable security definer set search_path = public
as $$
  select coalesce(
    nullif(btrim(coalesce(p.name, '') || ' ' || coalesce(p.surname, '')), ''),
    'Usuário'
  )
  from public.profiles p where p.id = p_user_id;
$$;
revoke all on function public._display_name(uuid) from public;

-- 1.3 Insere uma notificação para um usuário (sem notificar se o id for
--     nulo). Uso interno das RPCs; sem GRANT para anon/authenticated.
create or replace function public._notify_user(
  p_user_id uuid, p_type text, p_title text, p_message text,
  p_data jsonb default '{}'::jsonb
)
returns uuid
language plpgsql security definer set search_path = public
as $function$
declare v_id uuid;
begin
  if p_user_id is null then return null; end if;
  insert into public.notifications (user_id, type, title, message, data)
  values (p_user_id, p_type, p_title, p_message, coalesce(p_data, '{}'::jsonb))
  returning id into v_id;
  return v_id;
end;
$function$;
revoke all on function public._notify_user(uuid, text, text, text, jsonb) from public;

-- 1.4 Base enriquecida das conversas visíveis ao autor (uso interno das
--     funções de lista e de get_seller_chat). Sem GRANT: só as RPCs
--     SECURITY DEFINER a chamam. Colunas: as de seller_chats +
--     other_user_name / context_label / last_message_preview / unread_count
--     — exatamente os campos que o app lê na lista e no cabeçalho do chat
--     (chatOtherName, chatListPreview, chatConversationHeaderName).
create or replace function public._chat_list_base()
returns table(
  id uuid, seller_id uuid, customer_id uuid, product_id uuid,
  conversation_type text, status text, assigned_agent_id uuid,
  created_at timestamptz, updated_at timestamptz, last_message_at timestamptz,
  other_user_name text, context_label text, last_message_preview text,
  unread_count bigint
)
language sql stable security definer set search_path = public
as $function$
  select
    c.id, c.seller_id, c.customer_id, c.product_id,
    c.conversation_type, c.status, c.assigned_agent_id,
    c.created_at, c.updated_at,
    lm.created_at as last_message_at,
    case
      when c.conversation_type = 'seller_customer' then
        case
          when c.seller_id = auth.uid() then public._display_name(c.customer_id)
          when c.customer_id = auth.uid() then coalesce(nullif(btrim(coalesce(sp.seller_display_name, '')), ''), public._display_name(c.seller_id))
          else public._display_name(c.seller_id)
        end
      when c.conversation_type in ('customer_support', 'seller_support') then
        case
          when coalesce(public.is_admin(), false) or c.assigned_agent_id = auth.uid()
          then public._display_name(c.customer_id)
          else 'Suporte ZAYRON'
        end
      else
        (select public._display_name(p.user_id)
         from public.seller_chat_participants p
         where p.chat_id = c.id and p.user_id <> auth.uid()
         order by p.joined_at limit 1)
    end as other_user_name,
    case
      when c.conversation_type = 'seller_customer' then coalesce(pr.name, 'Atendimento da loja')
      when c.conversation_type in ('customer_support', 'seller_support') then 'Chamado de suporte'
      else 'Conversa interna'
    end as context_label,
    case
      when lm.id is null then null
      when lm.deleted_at is not null then 'Mensagem excluída'
      else left(lm.message, 120)
    end as last_message_preview,
    (select count(*)
     from public.seller_chat_messages m
     where m.chat_id = c.id
       and m.sender_id <> auth.uid()
       and m.deleted_at is null
       and m.created_at > coalesce(
         (select p.last_read_at from public.seller_chat_participants p
          where p.chat_id = c.id and p.user_id = auth.uid()),
         '-infinity'::timestamptz)) as unread_count
  from public.seller_chats c
  left join public.profiles sp on sp.id = c.seller_id
  left join public.products pr on pr.id = c.product_id
  left join lateral (
    select m.id, m.message, m.created_at, m.deleted_at
    from public.seller_chat_messages m
    where m.chat_id = c.id
    order by m.created_at desc
    limit 1
  ) lm on true
  where
    (c.conversation_type = 'seller_customer'
      and (c.seller_id = auth.uid() or c.customer_id = auth.uid()))
    or (c.conversation_type in ('customer_support', 'seller_support')
      and (c.customer_id = auth.uid()
           or c.assigned_agent_id = auth.uid()
           or coalesce(public.is_admin(), false)))
    or (c.conversation_type = 'management_internal'
      and (coalesce(public.is_admin(), false)
           or exists (select 1 from public.seller_chat_participants p
                      where p.chat_id = c.id and p.user_id = auth.uid())));
$function$;
revoke all on function public._chat_list_base() from public;

-- ================================================================
-- SEÇÃO 2 — FUNÇÕES EXISTENTES CORRIGIDAS (DROP + CREATE, porque o
-- tipo de retorno ou o nome do parâmetro muda — CREATE OR REPLACE
-- não permite isso)
-- ================================================================

-- 2.1 send_seller_chat_message: o app envia p_message (não p_content)
--     e usa a linha devolvida (sent.id, sent.created_at, sent.message)
--     para trocar a mensagem otimista pela real. A versão antiga
--     devolvia só o uuid e gravava na coluna errada.
drop function if exists public.send_seller_chat_message(uuid, text);
create or replace function public.send_seller_chat_message(p_chat_id uuid, p_message text)
returns table(
  id uuid, chat_id uuid, sender_id uuid, message text,
  created_at timestamptz, updated_at timestamptz, edited_at timestamptz,
  deleted_at timestamptz, sender_name text, sender_role text
)
language plpgsql security definer set search_path = public
as $function$
declare
  v_chat public.seller_chats%rowtype;
  v_msg public.seller_chat_messages%rowtype;
  v_text text := btrim(coalesce(p_message, ''));
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if v_text = '' then raise exception 'Digite uma mensagem.'; end if;
  if char_length(v_text) > 1000 then raise exception 'A mensagem pode ter no máximo 1.000 caracteres.'; end if;
  select * into v_chat from public.seller_chats where id = p_chat_id;
  if not found then raise exception 'Conversa não encontrada.'; end if;
  if v_chat.status = 'closed' then raise exception 'Esta conversa está encerrada.'; end if;
  if not (public.is_chat_participant(p_chat_id)
          or v_chat.assigned_agent_id = auth.uid()
          or coalesce(public.is_admin(), false)) then
    raise exception 'not a participant';
  end if;
  insert into public.seller_chat_messages (chat_id, sender_id, message)
  values (p_chat_id, auth.uid(), v_text) returning * into v_msg;
  update public.seller_chats set updated_at = now(), last_message_at = now() where id = p_chat_id;
  -- Avisa os outros participantes (não o autor): cliente <-> vendedor,
  -- ou cliente <-> gestor no suporte. O app exibe via notifications.
  insert into public.notifications (user_id, type, title, message, data)
  select p.user_id,
         case when v_chat.conversation_type in ('customer_support', 'seller_support') then 'support_message' else 'seller_chat_message' end,
         case when v_chat.conversation_type in ('customer_support', 'seller_support') then 'Nova mensagem no suporte' else 'Nova mensagem no atendimento' end,
         left(v_text, 120),
         jsonb_build_object('chat_id', p_chat_id, 'conversation_type', v_chat.conversation_type)
  from public.seller_chat_participants p
  where p.chat_id = p_chat_id and p.user_id <> auth.uid();
  return query
  select v_msg.id, v_msg.chat_id, v_msg.sender_id, v_msg.message,
         v_msg.created_at, v_msg.updated_at, v_msg.edited_at, v_msg.deleted_at,
         public._display_name(v_msg.sender_id),
         (select pr.role::text from public.profiles pr where pr.id = v_msg.sender_id);
end;
$function$;
revoke all on function public.send_seller_chat_message(uuid, text) from public;
grant execute on function public.send_seller_chat_message(uuid, text) to authenticated;

-- 2.2 edit_seller_chat_message: o app envia p_message e funde a linha
--     devolvida no estado local. A versão antiga devolvia void.
drop function if exists public.edit_seller_chat_message(uuid, text);
create or replace function public.edit_seller_chat_message(p_message_id uuid, p_message text)
returns table(
  id uuid, chat_id uuid, sender_id uuid, message text,
  created_at timestamptz, updated_at timestamptz, edited_at timestamptz,
  deleted_at timestamptz, sender_name text, sender_role text
)
language plpgsql security definer set search_path = public
as $function$
declare
  v_flags record;
  v_msg public.seller_chat_messages%rowtype;
  v_text text := btrim(coalesce(p_message, ''));
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if v_text = '' then raise exception 'Digite uma mensagem.'; end if;
  if char_length(v_text) > 1000 then raise exception 'A mensagem pode ter no máximo 1.000 caracteres.'; end if;
  select * into v_flags from public.get_seller_chat_message_actions(p_message_id);
  if v_flags is null or not v_flags.can_edit then raise exception 'cannot edit this message'; end if;
  update public.seller_chat_messages
     set message = v_text, edited_at = now(), updated_at = now()
   where id = p_message_id and sender_id = auth.uid() and deleted_at is null
   returning * into v_msg;
  if not found then raise exception 'cannot edit this message'; end if;
  return query
  select v_msg.id, v_msg.chat_id, v_msg.sender_id, v_msg.message,
         v_msg.created_at, v_msg.updated_at, v_msg.edited_at, v_msg.deleted_at,
         public._display_name(v_msg.sender_id),
         (select pr.role::text from public.profiles pr where pr.id = v_msg.sender_id);
end;
$function$;
revoke all on function public.edit_seller_chat_message(uuid, text) from public;
grant execute on function public.edit_seller_chat_message(uuid, text) to authenticated;

-- 2.3 delete_seller_chat_message: o app funde a linha devolvida (com
--     deleted_at) no estado local. A versão antiga devolvia void.
drop function if exists public.delete_seller_chat_message(uuid);
create or replace function public.delete_seller_chat_message(p_message_id uuid)
returns table(
  id uuid, chat_id uuid, sender_id uuid, message text,
  created_at timestamptz, updated_at timestamptz, edited_at timestamptz,
  deleted_at timestamptz, sender_name text, sender_role text
)
language plpgsql security definer set search_path = public
as $function$
declare
  v_flags record;
  v_msg public.seller_chat_messages%rowtype;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  select * into v_flags from public.get_seller_chat_message_actions(p_message_id);
  if v_flags is null or not v_flags.can_delete then raise exception 'cannot delete this message'; end if;
  update public.seller_chat_messages
     set deleted_at = now()
   where id = p_message_id and sender_id = auth.uid()
   returning * into v_msg;
  if not found then raise exception 'cannot delete this message'; end if;
  return query
  select v_msg.id, v_msg.chat_id, v_msg.sender_id, v_msg.message,
         v_msg.created_at, v_msg.updated_at, v_msg.edited_at, v_msg.deleted_at,
         public._display_name(v_msg.sender_id),
         (select pr.role::text from public.profiles pr where pr.id = v_msg.sender_id);
end;
$function$;
revoke all on function public.delete_seller_chat_message(uuid) from public;
grant execute on function public.delete_seller_chat_message(uuid) to authenticated;

-- 2.4 list_seller_chat_messages: o app lê m.message (não content),
--     m.sender_name, m.sender_role e r.data[0].total_count para
--     paginar. A versão antiga devolvia as linhas cruas da tabela
--     (content vazio para o app, sem nome/papel do autor, sem total).
drop function if exists public.list_seller_chat_messages(uuid, integer, timestamptz);
create or replace function public.list_seller_chat_messages(p_chat_id uuid, p_limit integer default 60, p_before timestamptz default null)
returns table(
  id uuid, chat_id uuid, sender_id uuid, message text,
  created_at timestamptz, updated_at timestamptz, edited_at timestamptz,
  deleted_at timestamptz, sender_name text, sender_role text,
  total_count bigint
)
language sql stable security definer set search_path = public
as $function$
  select m.id, m.chat_id, m.sender_id, m.message, m.created_at, m.updated_at,
         m.edited_at, m.deleted_at,
         public._display_name(m.sender_id) as sender_name,
         (select pr.role::text from public.profiles pr where pr.id = m.sender_id) as sender_role,
         count(*) over () as total_count
  from public.seller_chat_messages m
  where m.chat_id = p_chat_id
    and m.deleted_at is null
    and (p_before is null or m.created_at < p_before)
    and (public.is_chat_participant(p_chat_id)
         or exists (select 1 from public.seller_chats c where c.id = p_chat_id and c.assigned_agent_id = auth.uid())
         or coalesce(public.is_admin(), false))
  order by m.created_at desc
  limit least(greatest(coalesce(p_limit, 60), 1), 200);
$function$;
revoke all on function public.list_seller_chat_messages(uuid, integer, timestamptz) from public;
grant execute on function public.list_seller_chat_messages(uuid, integer, timestamptz) to authenticated;

-- 2.5 get_seller_chat: o app funde a linha devolvida na lista de
--     conversas e lê other_user_name / context_label / status. A versão
--     antiga devolvia a linha crua (sem nome do outro lado) e não
--     deixava um gestor ver um chamado ainda sem responsável — o que
--     quebrava "Atender" (claim) de um chamado da fila.
drop function if exists public.get_seller_chat(uuid);
create or replace function public.get_seller_chat(p_chat_id uuid)
returns table(
  id uuid, seller_id uuid, customer_id uuid, product_id uuid,
  conversation_type text, status text, assigned_agent_id uuid,
  created_at timestamptz, updated_at timestamptz, last_message_at timestamptz,
  other_user_name text, context_label text, last_message_preview text,
  unread_count bigint
)
language sql stable security definer set search_path = public
as $function$
  select b.* from public._chat_list_base() b where b.id = p_chat_id;
$function$;
revoke all on function public.get_seller_chat(uuid) from public;
grant execute on function public.get_seller_chat(uuid) to authenticated;

-- 2.6 get_seller_chat_section_counts: a versão antiga só devolvia
--     sellers/support/management. Faltavam 'customers' (aba Chat do
--     vendedor) e 'clients' (aba Clientes da Gestão), então os selos
--     de não-lidas dessas abas sempre mostravam 0. Reescrita por papel
--     (mesma assinatura e mesmo retorno).
create or replace function public.get_seller_chat_section_counts()
returns table(section text, total_count bigint, unread_count bigint)
language sql stable security definer set search_path = public
as $function$
  -- Uma única linha por seção: a aba 'sellers' é a mesma para o cliente
  -- (chats com vendedores) e para a Gestão (chamados de vendedores),
  -- então as duas visões vivem num só ramo (dois ramos devolveriam
  -- duas linhas 'sellers' e a segunda zeraria a primeira no app).
  select 'sellers'::text as section,
         count(distinct c.id) as total_count,
         count(distinct c.id) filter (where exists (
           select 1 from public.seller_chat_messages m
           where m.chat_id = c.id and m.sender_id <> auth.uid() and m.deleted_at is null
             and m.created_at > coalesce((select p.last_read_at from public.seller_chat_participants p where p.chat_id = c.id and p.user_id = auth.uid()), '-infinity'::timestamptz)
         )) as unread_count
  from public.seller_chats c
  where (c.conversation_type = 'seller_customer' and c.customer_id = auth.uid()
           and coalesce(public.my_role()::text, '') = 'client')
     or (c.conversation_type = 'seller_support'
           and coalesce(public.is_admin(), false))
  union all
  select 'customers'::text,
         count(distinct c.id), count(distinct c.id) filter (where exists (
           select 1 from public.seller_chat_messages m
           where m.chat_id = c.id and m.sender_id <> auth.uid() and m.deleted_at is null
             and m.created_at > coalesce((select p.last_read_at from public.seller_chat_participants p where p.chat_id = c.id and p.user_id = auth.uid()), '-infinity'::timestamptz)
         ))
  from public.seller_chats c
  where c.conversation_type = 'seller_customer' and c.seller_id = auth.uid()
    and coalesce(public.my_role()::text, '') = 'seller'
  union all
  select 'support'::text,
         count(distinct c.id), count(distinct c.id) filter (where exists (
           select 1 from public.seller_chat_messages m
           where m.chat_id = c.id and m.sender_id <> auth.uid() and m.deleted_at is null
             and m.created_at > coalesce((select p.last_read_at from public.seller_chat_participants p where p.chat_id = c.id and p.user_id = auth.uid()), '-infinity'::timestamptz)
         ))
  from public.seller_chats c
  where c.conversation_type in ('customer_support', 'seller_support')
    and (c.customer_id = auth.uid() or c.assigned_agent_id = auth.uid())
    and coalesce(public.my_role()::text, '') in ('client', 'seller')
  union all
  select 'clients'::text,
         count(distinct c.id), count(distinct c.id) filter (where exists (
           select 1 from public.seller_chat_messages m
           where m.chat_id = c.id and m.sender_id <> auth.uid() and m.deleted_at is null
             and m.created_at > coalesce((select p.last_read_at from public.seller_chat_participants p where p.chat_id = c.id and p.user_id = auth.uid()), '-infinity'::timestamptz)
         ))
  from public.seller_chats c
  where c.conversation_type = 'customer_support'
    and coalesce(public.is_admin(), false)
  union all
  select 'management'::text,
         count(distinct c.id), count(distinct c.id) filter (where exists (
           select 1 from public.seller_chat_messages m
           where m.chat_id = c.id and m.sender_id <> auth.uid() and m.deleted_at is null
             and m.created_at > coalesce((select p.last_read_at from public.seller_chat_participants p where p.chat_id = c.id and p.user_id = auth.uid()), '-infinity'::timestamptz)
         ))
  from public.seller_chats c
  where c.conversation_type = 'management_internal'
    and (coalesce(public.is_admin(), false)
         or exists (select 1 from public.seller_chat_participants p where p.chat_id = c.id and p.user_id = auth.uid()));
$function$;
revoke all on function public.get_seller_chat_section_counts() from public;
grant execute on function public.get_seller_chat_section_counts() to authenticated;

-- ================================================================
-- SEÇÃO 3 — LISTAS DE CONVERSAS (não existiam: a lista de chats
-- falhava em silêncio e aparecia vazia)
-- O app chama com {p_section, p_search, p_filter, p_limit, p_offset}
-- e lê rows[0].total_count para paginar. Seções por papel:
--   cliente: sellers, support · vendedor: customers, support ·
--   gestão: clients, sellers, management.
-- Filtros: 'all' | 'closed' | 'unread'. Busca: nome do outro lado,
-- prévia da última mensagem ou rótulo do contexto.
-- ================================================================

create or replace function public.list_seller_chats(
  p_section text, p_search text, p_filter text,
  p_limit integer default 30, p_offset integer default 0
)
returns table(
  id uuid, seller_id uuid, customer_id uuid, product_id uuid,
  conversation_type text, status text, assigned_agent_id uuid,
  created_at timestamptz, updated_at timestamptz, last_message_at timestamptz,
  other_user_name text, context_label text, last_message_preview text,
  unread_count bigint, total_count bigint
)
language sql stable security definer set search_path = public
as $function$
  select b.*, count(*) over () as total_count
  from public._chat_list_base() b
  where
    (case
       when p_section = 'customers'   then b.conversation_type = 'seller_customer' and b.seller_id = auth.uid()
       when p_section = 'sellers'     then b.conversation_type = 'seller_customer' and b.customer_id = auth.uid()
       when p_section = 'management'  then b.conversation_type = 'management_internal'
       when p_section = 'support'     then b.conversation_type in ('customer_support', 'seller_support')
       else b.conversation_type = 'seller_customer'
     end)
    and (p_filter is null or p_filter = 'all'
         or (p_filter = 'closed' and b.status = 'closed')
         or (p_filter = 'unread' and b.unread_count > 0))
    and (p_search is null or btrim(p_search) = ''
         or b.other_user_name ilike '%' || p_search || '%'
         or coalesce(b.last_message_preview, '') ilike '%' || p_search || '%'
         or b.context_label ilike '%' || p_search || '%')
  order by b.last_message_at desc nulls last, b.updated_at desc
  limit least(greatest(coalesce(p_limit, 30), 1), 100)
  offset greatest(coalesce(p_offset, 0), 0);
$function$;
revoke all on function public.list_seller_chats(text, text, text, integer, integer) from public;
grant execute on function public.list_seller_chats(text, text, text, integer, integer) to authenticated;

create or replace function public.list_support_chats(
  p_section text, p_search text, p_filter text,
  p_limit integer default 30, p_offset integer default 0
)
returns table(
  id uuid, seller_id uuid, customer_id uuid, product_id uuid,
  conversation_type text, status text, assigned_agent_id uuid,
  created_at timestamptz, updated_at timestamptz, last_message_at timestamptz,
  other_user_name text, context_label text, last_message_preview text,
  unread_count bigint, total_count bigint
)
language sql stable security definer set search_path = public
as $function$
  select b.*, count(*) over () as total_count
  from public._chat_list_base() b
  where
    (case
       when p_section = 'clients'     then b.conversation_type = 'customer_support' and coalesce(public.is_admin(), false)
       when p_section = 'sellers'     then b.conversation_type = 'seller_support' and coalesce(public.is_admin(), false)
       when p_section = 'management'  then b.conversation_type = 'management_internal'
       else b.conversation_type in ('customer_support', 'seller_support')
     end)
    and (p_filter is null or p_filter = 'all'
         or (p_filter = 'closed' and b.status = 'closed')
         or (p_filter = 'unread' and b.unread_count > 0))
    and (p_search is null or btrim(p_search) = ''
         or b.other_user_name ilike '%' || p_search || '%'
         or coalesce(b.last_message_preview, '') ilike '%' || p_search || '%'
         or b.context_label ilike '%' || p_search || '%')
  order by b.last_message_at desc nulls last, b.updated_at desc
  limit least(greatest(coalesce(p_limit, 30), 1), 100)
  offset greatest(coalesce(p_offset, 0), 0);
$function$;
revoke all on function public.list_support_chats(text, text, text, integer, integer) from public;
grant execute on function public.list_support_chats(text, text, text, integer, integer) to authenticated;

-- ================================================================
-- SEÇÃO 4 — FLUXO DE SUPORTE E GESTÃO
-- Status de chamado no app: 'EM_ESPERA' (na fila), 'EM_ANDAMENTO'
-- (assumido por um gestor), 'closed' (encerrado). "Chamado aberto"
-- = status EM_ESPERA ou EM_ANDAMENTO (é o que isSupportActive testa).
-- ================================================================

-- 4.1 Sonda: devolve o uuid do chamado aberto do autor, ou NULL se
--     não houver. NÃO cria o chat: quando recebe NULL, o app mostra
--     o rascunho da primeira mensagem e cria o chamado só no envio
--     (create_support_ticket_with_message).
create or replace function public.create_user_support_chat()
returns uuid
language plpgsql security definer set search_path = public
as $function$
declare
  v_type text;
  v_chat uuid;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if coalesce(public.my_role()::text, '') not in ('client', 'seller')
     or coalesce(public.my_status()::text, '') <> 'active' then
    raise exception 'Somente clientes e vendedores podem abrir chamados.';
  end if;
  v_type := case when public.my_role() = 'seller' then 'seller_support' else 'customer_support' end;
  select c.id into v_chat
  from public.seller_chats c
  where c.conversation_type = v_type
    and c.customer_id = auth.uid()
    and c.status in ('EM_ESPERA', 'EM_ANDAMENTO')
  order by c.updated_at desc
  limit 1;
  return v_chat;
end;
$function$;
revoke all on function public.create_user_support_chat() from public;
grant execute on function public.create_user_support_chat() to authenticated;

-- 4.2 Cria o chamado com a primeira mensagem (ou anexa a mensagem ao
--     chamado aberto, se houver). Devolve o id do chat. O app define
--     status 'EM_ESPERA' e other_user_name 'Suporte ZAYRON' no local.
create or replace function public.create_support_ticket_with_message(p_message text)
returns uuid
language plpgsql security definer set search_path = public
as $function$
declare
  v_type text;
  v_chat uuid;
  v_text text := btrim(coalesce(p_message, ''));
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if coalesce(public.my_role()::text, '') not in ('client', 'seller')
     or coalesce(public.my_status()::text, '') <> 'active' then
    raise exception 'Somente clientes e vendedores podem abrir chamados.';
  end if;
  if v_text = '' then raise exception 'Digite uma mensagem.'; end if;
  if char_length(v_text) > 1000 then raise exception 'A mensagem pode ter no máximo 1.000 caracteres.'; end if;
  v_type := case when public.my_role() = 'seller' then 'seller_support' else 'customer_support' end;
  select c.id into v_chat
  from public.seller_chats c
  where c.conversation_type = v_type
    and c.customer_id = auth.uid()
    and c.status in ('EM_ESPERA', 'EM_ANDAMENTO')
  order by c.updated_at desc
  limit 1;
  if v_chat is null then
    insert into public.seller_chats (seller_id, customer_id, product_id, conversation_type, status)
    values (null, auth.uid(), null, v_type, 'EM_ESPERA')
    returning id into v_chat;
    insert into public.seller_chat_participants (chat_id, user_id)
    values (v_chat, auth.uid()) on conflict do nothing;
  end if;
  insert into public.seller_chat_messages (chat_id, sender_id, message)
  values (v_chat, auth.uid(), v_text);
  update public.seller_chats set updated_at = now(), last_message_at = now() where id = v_chat;
  return v_chat;
end;
$function$;
revoke all on function public.create_support_ticket_with_message(text) from public;
grant execute on function public.create_support_ticket_with_message(text) to authenticated;

-- 4.3 Metadados do chamado (o app faz Object.assign no chat aberto).
--     Nenhum consumidor específico no app além dessa fusão: devolve a
--     linha rica (cliente, gestor, status, contagem de mensagens).
create or replace function public.get_support_chat_meta(p_chat_id uuid)
returns table(
  chat_id uuid, customer_id uuid, customer_name text, customer_email text,
  customer_whatsapp text, agent_id uuid, agent_name text, agent_email text,
  status text, conversation_type text, created_at timestamptz,
  updated_at timestamptz, last_message_at timestamptz, message_count bigint
)
language sql stable security definer set search_path = public
as $function$
  select c.id, c.customer_id,
         public._display_name(c.customer_id),
         (select u.email from auth.users u where u.id = c.customer_id),
         (select p.whatsapp from public.profiles p where p.id = c.customer_id),
         c.assigned_agent_id,
         public._display_name(c.assigned_agent_id),
         (select u.email from auth.users u where u.id = c.assigned_agent_id),
         c.status, c.conversation_type, c.created_at, c.updated_at, c.last_message_at,
         (select count(*) from public.seller_chat_messages m where m.chat_id = c.id and m.deleted_at is null)
  from public.seller_chats c
  where c.id = p_chat_id
    and c.conversation_type in ('customer_support', 'seller_support')
    and (c.customer_id = auth.uid()
         or c.assigned_agent_id = auth.uid()
         or coalesce(public.is_admin(), false));
$function$;
revoke all on function public.get_support_chat_meta(uuid) from public;
grant execute on function public.get_support_chat_meta(uuid) to authenticated;

-- 4.4 Assumir chamado (Gestão): vira responsável, status EM_ANDAMENTO,
--     entra como participante e avisa o cliente.
create or replace function public.claim_support_chat(p_chat_id uuid)
returns void
language plpgsql security definer set search_path = public
as $function$
declare v_chat public.seller_chats%rowtype;
begin
  if not coalesce(public.is_admin(), false) then raise exception 'Acesso restrito à Gestão.'; end if;
  select * into v_chat from public.seller_chats where id = p_chat_id;
  if not found then raise exception 'Chamado não encontrado.'; end if;
  if v_chat.conversation_type not in ('customer_support', 'seller_support') then
    raise exception 'Este chamado não é de suporte.';
  end if;
  if v_chat.status = 'closed' then raise exception 'Este chamado está encerrado.'; end if;
  update public.seller_chats
     set assigned_agent_id = auth.uid(), status = 'EM_ANDAMENTO', updated_at = now()
   where id = p_chat_id;
  insert into public.seller_chat_participants (chat_id, user_id)
  values (p_chat_id, auth.uid()) on conflict do nothing;
  perform public._notify_user(
    v_chat.customer_id, 'support_message', 'Seu chamado está sendo atendido',
    'Um gestor da ZAYRON assumiu seu chamado e responderá em breve.',
    jsonb_build_object('chat_id', p_chat_id, 'conversation_type', v_chat.conversation_type));
end;
$function$;
revoke all on function public.claim_support_chat(uuid) from public;
grant execute on function public.claim_support_chat(uuid) to authenticated;

-- 4.5 Transferir chamado: o novo gestor precisa ser admin ativo; o
--     antigo perde o acesso ao histórico (o modal avisa isso).
create or replace function public.transfer_support_chat(p_chat_id uuid, p_new_agent_id uuid)
returns void
language plpgsql security definer set search_path = public
as $function$
declare
  v_chat public.seller_chats%rowtype;
  v_old_agent uuid;
  v_agent public.profiles%rowtype;
begin
  if not coalesce(public.is_admin(), false) then raise exception 'Acesso restrito à Gestão.'; end if;
  select * into v_chat from public.seller_chats where id = p_chat_id;
  if not found then raise exception 'Chamado não encontrado.'; end if;
  if v_chat.conversation_type not in ('customer_support', 'seller_support') then
    raise exception 'Este chamado não é de suporte.';
  end if;
  if v_chat.status = 'closed' then raise exception 'Este chamado está encerrado.'; end if;
  if p_new_agent_id = auth.uid() then raise exception 'Selecione outro gestor.'; end if;
  select * into v_agent from public.profiles where id = p_new_agent_id;
  if not found or v_agent.role <> 'admin' or v_agent.status <> 'active' then
    raise exception 'O gestor selecionado não está ativo.';
  end if;
  v_old_agent := v_chat.assigned_agent_id;
  update public.seller_chats
     set assigned_agent_id = p_new_agent_id, status = 'EM_ANDAMENTO', updated_at = now()
   where id = p_chat_id;
  if v_old_agent is not null and v_old_agent <> p_new_agent_id then
    delete from public.seller_chat_participants
    where chat_id = p_chat_id and user_id = v_old_agent;
  end if;
  insert into public.seller_chat_participants (chat_id, user_id)
  values (p_chat_id, p_new_agent_id) on conflict do nothing;
  perform public._notify_user(
    p_new_agent_id, 'support_message', 'Chamado transferido para você',
    'Um chamado de suporte foi transferido para você pela Gestão.',
    jsonb_build_object('chat_id', p_chat_id, 'conversation_type', v_chat.conversation_type));
end;
$function$;
revoke all on function public.transfer_support_chat(uuid, uuid) from public;
grant execute on function public.transfer_support_chat(uuid, uuid) to authenticated;

-- 4.6 Gestores disponíveis para transferência (admins ativos, menos o
--     autor; o app mostra nome + sobrenome, com e-mail de fallback).
create or replace function public.list_support_agents()
returns table(id uuid, name text, surname text, email text)
language plpgsql stable security definer set search_path = public
as $function$
begin
  if not coalesce(public.is_admin(), false) then raise exception 'Acesso restrito à Gestão.'; end if;
  return query
  select p.id, p.name, p.surname, u.email
  from public.profiles p
  left join auth.users u on u.id = p.id
  where p.role = 'admin' and p.status = 'active' and p.id <> auth.uid()
  order by p.name;
end;
$function$;
revoke all on function public.list_support_agents() from public;
grant execute on function public.list_support_agents() to authenticated;

-- 4.7 Conversa interna (Gestão): entre o autor e outro gestor. Reusa a
--     conversa aberta, se houver; senão cria com os dois participantes.
create or replace function public.create_management_chat(p_user_id uuid)
returns uuid
language plpgsql security definer set search_path = public
as $function$
declare v_chat uuid;
begin
  if not coalesce(public.is_admin(), false) then raise exception 'Acesso restrito à Gestão.'; end if;
  if p_user_id = auth.uid() then raise exception 'Selecione outro gestor.'; end if;
  if not exists (select 1 from public.profiles where id = p_user_id) then
    raise exception 'Usuário não encontrado.';
  end if;
  select c.id into v_chat
  from public.seller_chats c
  where c.conversation_type = 'management_internal' and c.status <> 'closed'
    and exists (select 1 from public.seller_chat_participants p where p.chat_id = c.id and p.user_id = auth.uid())
    and exists (select 1 from public.seller_chat_participants p where p.chat_id = c.id and p.user_id = p_user_id)
  order by c.updated_at desc
  limit 1;
  if v_chat is not null then return v_chat; end if;
  insert into public.seller_chats (seller_id, customer_id, product_id, conversation_type, status)
  values (null, null, null, 'management_internal', 'open')
  returning id into v_chat;
  insert into public.seller_chat_participants (chat_id, user_id)
  values (v_chat, auth.uid()), (v_chat, p_user_id) on conflict do nothing;
  return v_chat;
end;
$function$;
revoke all on function public.create_management_chat(uuid) from public;
grant execute on function public.create_management_chat(uuid) to authenticated;

-- 4.8 Abrir suporte para um usuário (Gestão): cria (ou reusa) o chamado
--     dele; o tipo segue o papel do alvo (seller_support p/ vendedor,
--     customer_support p/ cliente). O gestor não vira participante até
--     assumir o chamado.
create or replace function public.create_support_chat_for_user(p_user_id uuid)
returns uuid
language plpgsql security definer set search_path = public
as $function$
declare
  v_type text;
  v_chat uuid;
  v_role public.user_role;
begin
  if not coalesce(public.is_admin(), false) then raise exception 'Acesso restrito à Gestão.'; end if;
  select role into v_role from public.profiles where id = p_user_id;
  if not found then raise exception 'Usuário não encontrado.'; end if;
  v_type := case when v_role = 'seller' then 'seller_support' else 'customer_support' end;
  select c.id into v_chat
  from public.seller_chats c
  where c.conversation_type = v_type
    and c.customer_id = p_user_id
    and c.status in ('EM_ESPERA', 'EM_ANDAMENTO')
  order by c.updated_at desc
  limit 1;
  if v_chat is not null then return v_chat; end if;
  insert into public.seller_chats (seller_id, customer_id, product_id, conversation_type, status)
  values (null, p_user_id, null, v_type, 'EM_ESPERA')
  returning id into v_chat;
  insert into public.seller_chat_participants (chat_id, user_id)
  values (v_chat, p_user_id) on conflict do nothing;
  return v_chat;
end;
$function$;
revoke all on function public.create_support_chat_for_user(uuid) from public;
grant execute on function public.create_support_chat_for_user(uuid) to authenticated;

-- ================================================================
-- SEÇÃO 5 — GESTÃO: SOLICITAÇÕES, MODERAÇÃO, USUÁRIOS, DENÚNCIAS,
-- NOTIFICAÇÕES E ESTOQUE
-- ================================================================

-- 5.1 Aprovar/recusar pedido de vendedor. Aprovar: pedido approved +
--     profiles.role='seller' (só se ainda for 'client') + avisa o
--     usuário. Recusar: motivo obrigatório + status rejected +
--     rejection_reason + avisa o usuário com o motivo.
create or replace function public.review_seller_request(p_request_id uuid, p_approve boolean, p_reason text)
returns void
language plpgsql security definer set search_path = public
as $function$
declare v_req public.seller_requests%rowtype;
begin
  if not coalesce(public.is_admin(), false) then raise exception 'Acesso restrito à Gestão.'; end if;
  select * into v_req from public.seller_requests where id = p_request_id;
  if not found then raise exception 'Solicitação não encontrada.'; end if;
  if v_req.status <> 'pending' then raise exception 'Esta solicitação já foi analisada.'; end if;
  if p_approve then
    update public.seller_requests
       set status = 'approved', rejection_reason = null, reviewed_at = now()
     where id = p_request_id;
    update public.profiles set role = 'seller'
     where id = v_req.user_id and role = 'client';
    perform public._notify_user(
      v_req.user_id, 'seller_request_approved', 'Você agora é vendedor!',
      'Sua solicitação foi aprovada. Bem-vindo à ZAYRON como vendedor.', '{}'::jsonb);
  else
    if btrim(coalesce(p_reason, '')) = '' then raise exception 'Informe o motivo da recusa.'; end if;
    update public.seller_requests
       set status = 'rejected', rejection_reason = p_reason, reviewed_at = now()
     where id = p_request_id;
    perform public._notify_user(
      v_req.user_id, 'seller_request_rejected', 'Solicitação de vendedor recusada',
      'Sua solicitação foi recusada. Motivo: ' || p_reason, '{}'::jsonb);
  end if;
end;
$function$;
revoke all on function public.review_seller_request(uuid, boolean, text) from public;
grant execute on function public.review_seller_request(uuid, boolean, text) to authenticated;

-- 5.2 Aprovar/recusar sugestão de categoria. Aprovar: cria a categoria
--     (name/slug do pedido) e marca o pedido approved. Recusar: marca
--     rejected. Nos dois casos avisa quem pediu.
create or replace function public.review_category_request(p_request_id uuid, p_approve boolean)
returns void
language plpgsql security definer set search_path = public
as $function$
declare v_req public.category_requests%rowtype;
begin
  if not coalesce(public.is_admin(), false) then raise exception 'Acesso restrito à Gestão.'; end if;
  select * into v_req from public.category_requests where id = p_request_id;
  if not found then raise exception 'Solicitação não encontrada.'; end if;
  if v_req.status <> 'pending' then raise exception 'Esta solicitação já foi analisada.'; end if;
  if p_approve then
    insert into public.categories (name, slug, active)
    values (v_req.name, v_req.slug, true)
    on conflict (slug) do nothing;
    update public.category_requests set status = 'approved' where id = p_request_id;
    perform public._notify_user(
      v_req.user_id, 'category_request_approved', 'Categoria aprovada',
      'Sua sugestão de categoria "' || v_req.name || '" foi aprovada e já está disponível.', '{}'::jsonb);
  else
    update public.category_requests set status = 'rejected' where id = p_request_id;
    perform public._notify_user(
      v_req.user_id, 'category_request_rejected', 'Solicitação de categoria recusada',
      'Sua sugestão de categoria "' || v_req.name || '" não foi aprovada.', '{}'::jsonb);
  end if;
end;
$function$;
revoke all on function public.review_category_request(uuid, boolean) from public;
grant execute on function public.review_category_request(uuid, boolean) to authenticated;

-- 5.3 Analisar correção de produto (moderação). Aprovar: volta a ficar
--     disponível (moderation_status='approved', active=true). Reprovar:
--     motivo obrigatório, produto suspenso com o motivo anotado.
create or replace function public.review_product_moderation(p_product_id uuid, p_approve boolean, p_reason text)
returns void
language plpgsql security definer set search_path = public
as $function$
declare v_prod public.products%rowtype;
begin
  if not coalesce(public.is_admin(), false) then raise exception 'Acesso restrito à Gestão.'; end if;
  select * into v_prod from public.products where id = p_product_id;
  if not found then raise exception 'Produto não encontrado.'; end if;
  if p_approve then
    update public.products
       set moderation_status = 'approved', moderation_note = null, active = true, updated_at = now()
     where id = p_product_id;
    perform public._notify_user(
      v_prod.seller_id, 'product_review_approved', 'Correção aprovada',
      'Seu produto "' || v_prod.name || '" foi aprovado e está disponível novamente.',
      jsonb_build_object('product_id', p_product_id));
  else
    if btrim(coalesce(p_reason, '')) = '' then raise exception 'Informe o motivo.'; end if;
    update public.products
       set moderation_status = 'suspended', moderation_note = p_reason, updated_at = now()
     where id = p_product_id;
    perform public._notify_user(
      v_prod.seller_id, 'product_review_rejected', 'Correção reprovada',
      'Sua correção do produto "' || v_prod.name || '" foi reprovada. Motivo: ' || p_reason,
      jsonb_build_object('product_id', p_product_id));
  end if;
end;
$function$;
revoke all on function public.review_product_moderation(uuid, boolean, text) from public;
grant execute on function public.review_product_moderation(uuid, boolean, text) to authenticated;

-- 5.4 Suspender produto (Gestão): motivo obrigatório, vendedor avisado.
create or replace function public.admin_suspend_product(p_product_id uuid, p_reason text)
returns void
language plpgsql security definer set search_path = public
as $function$
declare v_prod public.products%rowtype;
begin
  if not coalesce(public.is_admin(), false) then raise exception 'Acesso restrito à Gestão.'; end if;
  if btrim(coalesce(p_reason, '')) = '' then raise exception 'Informe o motivo.'; end if;
  select * into v_prod from public.products where id = p_product_id;
  if not found then raise exception 'Produto não encontrado.'; end if;
  update public.products
     set moderation_status = 'suspended', moderation_note = p_reason, updated_at = now()
   where id = p_product_id;
  perform public._notify_user(
    v_prod.seller_id, 'product_suspended', 'Produto suspenso',
    'Seu produto "' || v_prod.name || '" foi suspenso pela Gestão. Motivo: ' || p_reason,
    jsonb_build_object('product_id', p_product_id));
end;
$function$;
revoke all on function public.admin_suspend_product(uuid, text) from public;
grant execute on function public.admin_suspend_product(uuid, text) to authenticated;

-- 5.5 Reativar produto: volta a aprovado e ativo, vendedor avisado.
create or replace function public.admin_reactivate_product(p_product_id uuid)
returns void
language plpgsql security definer set search_path = public
as $function$
declare v_prod public.products%rowtype;
begin
  if not coalesce(public.is_admin(), false) then raise exception 'Acesso restrito à Gestão.'; end if;
  select * into v_prod from public.products where id = p_product_id;
  if not found then raise exception 'Produto não encontrado.'; end if;
  update public.products
     set moderation_status = 'approved', moderation_note = null, active = true, updated_at = now()
   where id = p_product_id;
  perform public._notify_user(
    v_prod.seller_id, 'product_reactivated', 'Produto reativado',
    'Seu produto "' || v_prod.name || '" foi reativado pela Gestão.',
    jsonb_build_object('product_id', p_product_id));
end;
$function$;
revoke all on function public.admin_reactivate_product(uuid) from public;
grant execute on function public.admin_reactivate_product(uuid) to authenticated;

-- 5.6 Destacar/remover destaque de produto na página inicial.
create or replace function public.admin_set_product_featured(p_product_id uuid, p_featured boolean)
returns void
language plpgsql security definer set search_path = public
as $function$
begin
  if not coalesce(public.is_admin(), false) then raise exception 'Acesso restrito à Gestão.'; end if;
  update public.products set featured = p_featured, updated_at = now() where id = p_product_id;
  if not found then raise exception 'Produto não encontrado.'; end if;
end;
$function$;
revoke all on function public.admin_set_product_featured(uuid, boolean) from public;
grant execute on function public.admin_set_product_featured(uuid, boolean) to authenticated;

-- 5.7 Excluir categoria. A interface avisa que só é permitido quando
--     nenhum produto a utiliza: aqui a trava é aplicada (erro se houver
--     produto na categoria, direta ou via product_categories).
create or replace function public.admin_delete_category(p_category_id uuid)
returns void
language plpgsql security definer set search_path = public
as $function$
begin
  if not coalesce(public.is_admin(), false) then raise exception 'Acesso restrito à Gestão.'; end if;
  if exists (select 1 from public.products where category_id = p_category_id)
     or exists (select 1 from public.product_categories where category_id = p_category_id) then
    raise exception 'Não é possível excluir: há produtos usando esta categoria.';
  end if;
  delete from public.categories where id = p_category_id;
  if not found then raise exception 'Categoria não encontrada.'; end if;
end;
$function$;
revoke all on function public.admin_delete_category(uuid) from public;
grant execute on function public.admin_delete_category(uuid) to authenticated;

-- 5.8 Listar usuários (Gestão). Colunas: as que o modal de detalhes e
--     a lista de usuários leem (nome, sobrenome, e-mail, WhatsApp,
--     nascimento, sexo, nível, status, cadastro).
create or replace function public.admin_list_users()
returns table(
  id uuid, name text, surname text, email text, whatsapp text,
  birth_date date, gender text, role text, status text, created_at timestamptz
)
language plpgsql stable security definer set search_path = public
as $function$
begin
  if not coalesce(public.is_admin(), false) then raise exception 'Acesso restrito à Gestão.'; end if;
  return query
  select p.id, p.name, p.surname, u.email, p.whatsapp, p.birth_date,
         p.gender, p.role::text, p.status::text, p.created_at
  from public.profiles p
  left join auth.users u on u.id = p.id
  order by p.created_at desc;
end;
$function$;
revoke all on function public.admin_list_users() from public;
grant execute on function public.admin_list_users() to authenticated;

-- 5.9 Excluir usuário. Apaga de auth.users (a cascata apaga o perfil e
--     os dados vinculados). Recusa excluir a si mesmo e outros admins.
--     [PREMISSA] Os objetos do Storage do usuário não são apagados.
create or replace function public.admin_delete_user(p_user_id uuid)
returns void
language plpgsql security definer set search_path = public
as $function$
declare v_role public.user_role;
begin
  if not coalesce(public.is_admin(), false) then raise exception 'Acesso restrito à Gestão.'; end if;
  if p_user_id = auth.uid() then raise exception 'Você não pode excluir a própria conta.'; end if;
  select role into v_role from public.profiles where id = p_user_id;
  if not found then raise exception 'Usuário não encontrado.'; end if;
  if v_role = 'admin' then raise exception 'Não é possível excluir outro administrador.'; end if;
  delete from auth.users where id = p_user_id;
  if not found then raise exception 'Usuário não encontrado.'; end if;
end;
$function$;
revoke all on function public.admin_delete_user(uuid) from public;
grant execute on function public.admin_delete_user(uuid) to authenticated;

-- 5.10 Ignorar denúncia: a denúncia vira 'ignored' e o comentário
--      permanece publicado.
create or replace function public.admin_ignore_comment_report(p_report_id uuid)
returns void
language plpgsql security definer set search_path = public
as $function$
begin
  if not coalesce(public.is_admin(), false) then raise exception 'Acesso restrito à Gestão.'; end if;
  update public.comment_reports set status = 'ignored' where id = p_report_id and status = 'pending';
  if not found then raise exception 'Esta denúncia já foi resolvida.'; end if;
end;
$function$;
revoke all on function public.admin_ignore_comment_report(uuid) from public;
grant execute on function public.admin_ignore_comment_report(uuid) to authenticated;

-- 5.11 Remover comentário denunciado: a denúncia vira 'resolved', o
--      comentário fica com status 'removed' e o autor é notificado.
--      [PREMISSA] 'removed' não aparece em nenhum outro lugar do app;
--      só 'approved' é exibido. A listagem de comentários já filtra
--      status='approved', então o removido some da tela.
create or replace function public.admin_remove_reported_comment(p_report_id uuid)
returns void
language plpgsql security definer set search_path = public
as $function$
declare v_rep public.comment_reports%rowtype;
begin
  if not coalesce(public.is_admin(), false) then raise exception 'Acesso restrito à Gestão.'; end if;
  select * into v_rep from public.comment_reports where id = p_report_id;
  if not found then raise exception 'Denúncia não encontrada.'; end if;
  if v_rep.status <> 'pending' then raise exception 'Esta denúncia já foi resolvida.'; end if;
  update public.comment_reports set status = 'resolved' where id = p_report_id;
  if v_rep.comment_id is not null then
    update public.comments set status = 'removed' where id = v_rep.comment_id;
  end if;
  perform public._notify_user(
    v_rep.comment_user_id, 'admin_user_message', 'Comentário removido',
    'Seu comentário foi removido pela Gestão após uma denúncia.',
    jsonb_build_object('product_id', v_rep.product_id));
end;
$function$;
revoke all on function public.admin_remove_reported_comment(uuid) from public;
grant execute on function public.admin_remove_reported_comment(uuid) to authenticated;

-- 5.12 Denunciar comentário. Devolve o id da denúncia. O app já barra
--      denunciar o próprio comentário e mostra "Você já denunciou este
--      comentário." quando a mensagem de erro contém 'já denunciou' —
--      por isso a mensagem de duplicata é exatamente essa.
create or replace function public.report_comment(p_comment_id uuid)
returns uuid
language plpgsql security definer set search_path = public
as $function$
declare
  v_comment public.comments%rowtype;
  v_report uuid;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  select * into v_comment from public.comments where id = p_comment_id;
  if not found then raise exception 'Comentário não encontrado.'; end if;
  if v_comment.user_id = auth.uid() then raise exception 'Você não pode denunciar o próprio comentário.'; end if;
  if exists (select 1 from public.comment_reports
             where comment_id = p_comment_id
               and reporter_user_id = auth.uid()
               and status = 'pending') then
    raise exception 'Você já denunciou este comentário.';
  end if;
  insert into public.comment_reports
    (comment_id, reporter_user_id, comment_user_id, product_id, comment_content, status)
  values (p_comment_id, auth.uid(), v_comment.user_id, v_comment.product_id, v_comment.content, 'pending')
  returning id into v_report;
  return v_report;
end;
$function$;
revoke all on function public.report_comment(uuid) from public;
grant execute on function public.report_comment(uuid) to authenticated;

-- 5.13 Notificação para um usuário (Gestão). Devolve o id da notificação.
create or replace function public.send_admin_user_notification(p_user_id uuid, p_title text, p_message text)
returns uuid
language plpgsql security definer set search_path = public
as $function$
declare v_id uuid;
begin
  if not coalesce(public.is_admin(), false) then raise exception 'Acesso restrito à Gestão.'; end if;
  if not exists (select 1 from public.profiles where id = p_user_id) then
    raise exception 'Usuário não encontrado.';
  end if;
  if btrim(coalesce(p_title, '')) = '' then raise exception 'Informe o título da notificação.'; end if;
  if btrim(coalesce(p_message, '')) = '' then raise exception 'Informe a mensagem da notificação.'; end if;
  v_id := public._notify_user(p_user_id, 'admin_user_message', p_title, p_message, '{}'::jsonb);
  return v_id;
end;
$function$;
revoke all on function public.send_admin_user_notification(uuid, text, text) from public;
grant execute on function public.send_admin_user_notification(uuid, text, text) to authenticated;

-- 5.14 Anúncio para todos os usuários. Devolve quantos receberam (o
--      app mostra "Anúncio enviado para N destinatário(s).").
create or replace function public.send_admin_announcement(p_title text, p_message text)
returns integer
language plpgsql security definer set search_path = public
as $function$
declare v_n integer;
begin
  if not coalesce(public.is_admin(), false) then raise exception 'Acesso restrito à Gestão.'; end if;
  if btrim(coalesce(p_title, '')) = '' then raise exception 'Informe o título do anúncio.'; end if;
  if btrim(coalesce(p_message, '')) = '' then raise exception 'Informe a mensagem do anúncio.'; end if;
  insert into public.notifications (user_id, type, title, message, data)
  select id, 'admin_announcement', p_title, p_message, '{}'::jsonb from public.profiles;
  get diagnostics v_n = row_count;
  return v_n;
end;
$function$;
revoke all on function public.send_admin_announcement(text, text) from public;
grant execute on function public.send_admin_announcement(text, text) to authenticated;

-- 5.15 Anúncio só para vendedores ativos. Devolve quantos receberam.
create or replace function public.send_admin_seller_announcement(p_title text, p_message text)
returns integer
language plpgsql security definer set search_path = public
as $function$
declare v_n integer;
begin
  if not coalesce(public.is_admin(), false) then raise exception 'Acesso restrito à Gestão.'; end if;
  if btrim(coalesce(p_title, '')) = '' then raise exception 'Informe o título do anúncio.'; end if;
  if btrim(coalesce(p_message, '')) = '' then raise exception 'Informe a mensagem do anúncio.'; end if;
  insert into public.notifications (user_id, type, title, message, data)
  select id, 'admin_seller_announcement', p_title, p_message, '{}'::jsonb
  from public.profiles where role = 'seller' and status = 'active';
  get diagnostics v_n = row_count;
  return v_n;
end;
$function$;
revoke all on function public.send_admin_seller_announcement(text, text) from public;
grant execute on function public.send_admin_seller_announcement(text, text) to authenticated;

-- 5.16 Limpar as próprias notificações (o app chama após confirmar).
create or replace function public.clear_my_notifications()
returns void
language sql security definer set search_path = public
as $function$
  delete from public.notifications where user_id = auth.uid();
$function$;
revoke all on function public.clear_my_notifications() from public;
grant execute on function public.clear_my_notifications() to authenticated;

-- 5.17 Baixar o estoque na compra pelo WhatsApp. O app chama com
--      p_items = [{product_id, quantity}] logo antes de abrir o wa.me.
--      Tudo numa transação só: se qualquer item falhar (sem estoque,
--      produto indisponível, produto próprio), nada é baixado.
--      Devolve (product_id, stock) dos produtos atualizados.
--      [PREMISSA] A baixa acontece na intenção de compra (antes do
--      WhatsApp abrir); se o cliente desistir, o estoque já foi baixado
--      — é o desenho original do app, mantido aqui.
create or replace function public.consume_stock_for_whatsapp(p_items jsonb)
returns table(product_id uuid, stock integer)
language plpgsql security definer set search_path = public
as $function$
declare
  v_item record;
  v_prod public.products%rowtype;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Nenhum item para atualizar o estoque.';
  end if;
  for v_item in
    select (elem->>'product_id')::uuid as pid,
           sum((elem->>'quantity')::integer) as qty
    from jsonb_array_elements(p_items) elem
    group by (elem->>'product_id')::uuid
  loop
    if v_item.pid is null or v_item.qty is null or v_item.qty <= 0 then
      raise exception 'Item inválido na sacola.';
    end if;
    select * into v_prod from public.products where id = v_item.pid for update;
    if not found then raise exception 'Produto não encontrado.'; end if;
    if v_prod.seller_id = auth.uid() then raise exception 'Você não pode comprar o próprio produto.'; end if;
    if not v_prod.active or v_prod.publication_status <> 'published' or v_prod.moderation_status <> 'approved' then
      raise exception 'Produto "%" indisponível para compra.', v_prod.name;
    end if;
    if v_prod.stock < v_item.qty then
      raise exception 'Estoque insuficiente para o produto "%".', v_prod.name;
    end if;
    update public.products
       set stock = stock - v_item.qty, updated_at = now()
     where id = v_item.pid;
  end loop;
  return query
  select p.id, p.stock
  from public.products p
  where p.id in (select (elem->>'product_id')::uuid from jsonb_array_elements(p_items) elem);
end;
$function$;
revoke all on function public.consume_stock_for_whatsapp(jsonb) from public;
grant execute on function public.consume_stock_for_whatsapp(jsonb) to authenticated;

-- ================================================================
-- SEÇÃO 6 — VERIFICAÇÃO (rodar no SQL Editor depois de aplicar)
-- ================================================================

-- 6.1 Lista as funções criadas/corrigidas por este arquivo, com a
--     assinatura. Esperado: 39 linhas (33 RPCs do app — 27 novas +
--     6 corrigidas — + 3 helpers redefinidos + 3 ajudas internas).
--     Conferir o total com 6.2.
select p.proname as function_name,
       pg_get_function_identity_arguments(p.oid) as arguments,
       pg_get_function_result(p.oid) as returns,
       case when p.prosecdef then 'SECURITY DEFINER' else 'invoker' end as security
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'public'
  and p.proname in (
    'is_admin', 'is_seller', 'is_seller_or_admin',
    '_display_name', '_notify_user', '_chat_list_base',
    'send_seller_chat_message', 'edit_seller_chat_message',
    'delete_seller_chat_message', 'list_seller_chat_messages',
    'get_seller_chat', 'get_seller_chat_section_counts',
    'list_seller_chats', 'list_support_chats',
    'create_user_support_chat', 'create_support_ticket_with_message',
    'get_support_chat_meta', 'claim_support_chat',
    'transfer_support_chat', 'list_support_agents',
    'create_management_chat', 'create_support_chat_for_user',
    'review_seller_request', 'review_category_request',
    'review_product_moderation', 'admin_suspend_product',
    'admin_reactivate_product', 'admin_set_product_featured',
    'admin_delete_category', 'admin_list_users', 'admin_delete_user',
    'admin_ignore_comment_report', 'admin_remove_reported_comment',
    'report_comment', 'send_admin_user_notification',
    'send_admin_announcement', 'send_admin_seller_announcement',
    'clear_my_notifications', 'consume_stock_for_whatsapp'
  )
order by p.proname;

-- 6.2 Contagem: tem que dar 39 (33 RPCs + 3 helpers + 3 ajudas).
select count(*) as created_functions
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'public'
  and p.proname in (
    'is_admin', 'is_seller', 'is_seller_or_admin',
    '_display_name', '_notify_user', '_chat_list_base',
    'send_seller_chat_message', 'edit_seller_chat_message',
    'delete_seller_chat_message', 'list_seller_chat_messages',
    'get_seller_chat', 'get_seller_chat_section_counts',
    'list_seller_chats', 'list_support_chats',
    'create_user_support_chat', 'create_support_ticket_with_message',
    'get_support_chat_meta', 'claim_support_chat',
    'transfer_support_chat', 'list_support_agents',
    'create_management_chat', 'create_support_chat_for_user',
    'review_seller_request', 'review_category_request',
    'review_product_moderation', 'admin_suspend_product',
    'admin_reactivate_product', 'admin_set_product_featured',
    'admin_delete_category', 'admin_list_users', 'admin_delete_user',
    'admin_ignore_comment_report', 'admin_remove_reported_comment',
    'report_comment', 'send_admin_user_notification',
    'send_admin_announcement', 'send_admin_seller_announcement',
    'clear_my_notifications', 'consume_stock_for_whatsapp'
  );

-- 6.3 Confere a renomeação da coluna do chat (tem que existir 'message'
--     e NÃO existir mais 'content' em seller_chat_messages).
select column_name
from information_schema.columns
where table_schema = 'public' and table_name = 'seller_chat_messages'
order by ordinal_position;

-- 6.4 Confere os índices anti-duplicata de pedidos pendentes.
select indexname, indexdef
from pg_indexes
where schemaname = 'public'
  and indexname in ('idx_seller_requests_one_pending', 'idx_category_requests_one_pending');

-- 6.5 Confere que nenhuma das funções ficou liberada para anon
--     (todos os resultados têm que ser false).
select 'create_user_support_chat' as function_name,
       has_function_privilege('anon', 'public.create_user_support_chat()', 'execute') as anon_can_execute
union all
select 'review_seller_request',
       has_function_privilege('anon', 'public.review_seller_request(uuid, boolean, text)', 'execute')
union all
select 'admin_delete_user',
       has_function_privilege('anon', 'public.admin_delete_user(uuid)', 'execute')
union all
select 'send_seller_chat_message',
       has_function_privilege('anon', 'public.send_seller_chat_message(uuid, text)', 'execute');

-- ================================================================
-- TESTES AO VIVO (comentados: precisam de sessão real no app)
-- Depois de aplicar, testar nesta ordem:
--   1. Cliente: Atendimento → "Iniciar Novo Chamado" → enviar a
--      primeira mensagem. Esperado: chamado criado, status EM_ESPERA,
--      mensagem aparece. (create_user_support_chat +
--      create_support_ticket_with_message)
--   2. Gestão: abrir o chamado na fila → "Atender". Esperado: status
--      EM_ANDAMENTO, gestor vira responsável. (claim_support_chat)
--   3. Gestão: aba Solicitações → aprovar o pedido de vendedor
--      pendente. Esperado: toast "Vendedor aprovado", usuário vira
--      seller e recebe a notificação. (review_seller_request)
--   4. Cliente: enviar mensagem num chat vendedor↔cliente. Esperado:
--      a mensagem aparece com texto (não em branco) e o outro lado
--      recebe a notificação. (send_seller_chat_message + rename)
--   5. Gestão: transferir um chamado para outro gestor; recusar um
--      pedido de vendedor com motivo; denunciar um comentário e
--      removê-lo pela Gestão; enviar anúncio para todos e só para
--      vendedores (conferir o contador de destinatários).
-- ================================================================
-- FIM — zayron_missing_rpcs.sql
-- ================================================================
