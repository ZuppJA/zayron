-- zayron_ambiguous_columns_fix.sql
-- ZAYRON — corrige referências de coluna ambíguas ("column reference ... is ambiguous")
-- Data: 2026-12-06. Preparado por Muse; NÃO aplicado ainda.
--
-- CAUSA RAIZ (a mesma nos 4 casos): as funções usam RETURNS TABLE, e os nomes
-- das colunas de saída (OUT) passam a ser variáveis dentro do corpo da função
-- em PL/pgSQL. Quando uma consulta usa o mesmo nome sem qualificar (sem o
-- prefixo da tabela), o PostgreSQL não sabe se é a variável ou a coluna da
-- tabela e aborta com:  column reference "X" is ambiguous.
-- A correção é só qualificar a referência com o nome da tabela
-- (ex.: id -> seller_chats.id). Nenhuma assinatura, parâmetro, retorno ou
-- semântica muda: o resultado é o mesmo, só sem a ambiguidade.
--
-- Erros reportados ao vivo em 2026-12-06 ~21:31:
--   (1) Central de Suporte, ao enviar mensagem: column reference "id" is ambiguous
--       -> send_seller_chat_message (o app envia mensagens de suporte por ela).
--   (2) Compra pelo WhatsApp: column reference "stock" is ambiguous
--       -> consume_stock_for_whatsapp.
-- Achados da auditoria completa (mesma classe, ainda não tinham explodido):
--   (3) edit_seller_chat_message: id, sender_id, deleted_at ambíguos.
--   (4) delete_seller_chat_message: id, sender_id ambíguos.
--
-- Auditoria: todas as 54 funções efetivas dos 4 arquivos SQL do projeto foram
-- verificadas (schema, rls_roles, missing_rpcs, storage_fix): as demais não
-- têm referências ambíguas — usam referências qualificadas (alias.coluna) ou
-- nomes que não colidem com variáveis da função. Ver relatório da auditoria.
--
-- Aplicar: colar no SQL Editor do projeto zayron no Supabase e rodar.
-- CREATE OR REPLACE preserva os GRANTs existentes; não é preciso re-aplicar
-- os arquivos anteriores. Depois testar: enviar mensagem no suporte e
-- comprar pelo WhatsApp.

-- 1. send_seller_chat_message — ERRO (1) REPORTADO: enviar mensagem no suporte
--    'id' ambíguo: OUT param id (RETURNS TABLE) x seller_chats.id.
--    Corrigido: where id = p_chat_id -> where seller_chats.id = p_chat_id (2 ocorrências).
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
  select * into v_chat from public.seller_chats where seller_chats.id = p_chat_id;
  if not found then raise exception 'Conversa não encontrada.'; end if;
  if v_chat.status = 'closed' then raise exception 'Esta conversa está encerrada.'; end if;
  if not (public.is_chat_participant(p_chat_id)
          or v_chat.assigned_agent_id = auth.uid()
          or coalesce(public.is_admin(), false)) then
    raise exception 'not a participant';
  end if;
  insert into public.seller_chat_messages (chat_id, sender_id, message)
  values (p_chat_id, auth.uid(), v_text) returning * into v_msg;
  update public.seller_chats set updated_at = now(), last_message_at = now() where seller_chats.id = p_chat_id;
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

-- 2. edit_seller_chat_message — ACHADO DA AUDITORIA (editar mensagem do chat)
--    'id', 'sender_id' e 'deleted_at' ambíguos: OUT params x seller_chat_messages.*.
--    Corrigido: qualificadas as 3 no WHERE do UPDATE (SET continua igual: o alvo do SET não é referência).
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
   where seller_chat_messages.id = p_message_id and seller_chat_messages.sender_id = auth.uid() and seller_chat_messages.deleted_at is null
   returning * into v_msg;
  if not found then raise exception 'cannot edit this message'; end if;
  return query
  select v_msg.id, v_msg.chat_id, v_msg.sender_id, v_msg.message,
         v_msg.created_at, v_msg.updated_at, v_msg.edited_at, v_msg.deleted_at,
         public._display_name(v_msg.sender_id),
         (select pr.role::text from public.profiles pr where pr.id = v_msg.sender_id);
end;
$function$;

-- 3. delete_seller_chat_message — ACHADO DA AUDITORIA (excluir mensagem do chat)
--    'id' e 'sender_id' ambíguos: OUT params x seller_chat_messages.*.
--    Corrigido: qualificadas as 2 no WHERE do UPDATE.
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
   where seller_chat_messages.id = p_message_id and seller_chat_messages.sender_id = auth.uid()
   returning * into v_msg;
  if not found then raise exception 'cannot delete this message'; end if;
  return query
  select v_msg.id, v_msg.chat_id, v_msg.sender_id, v_msg.message,
         v_msg.created_at, v_msg.updated_at, v_msg.edited_at, v_msg.deleted_at,
         public._display_name(v_msg.sender_id),
         (select pr.role::text from public.profiles pr where pr.id = v_msg.sender_id);
end;
$function$;

-- 4. consume_stock_for_whatsapp — ERRO (2) REPORTADO: compra pelo WhatsApp
--    'stock' ambíguo: OUT param stock (RETURNS TABLE) x products.stock, no SET do UPDATE.
--    Corrigido: set stock = stock - ... -> set stock = products.stock - ... (só o lado direito; o alvo do SET não muda).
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
       set stock = products.stock - v_item.qty, updated_at = now()
     where id = v_item.pid;
  end loop;
  return query
  select p.id, p.stock
  from public.products p
  where p.id in (select (elem->>'product_id')::uuid from jsonb_array_elements(p_items) elem);
end;
$function$;
