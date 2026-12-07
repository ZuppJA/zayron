-- zayron_storage_fix.sql
-- ZAYRON — endurecer as politicas de Storage (buckets "brand" e "product-images")
-- Data: 2026-12-06. Preparado por Muse; NAO aplicado ainda.
--
-- Problema (pendencia registrada ao endurecer os papeis em zayron_rls_roles.sql):
-- hoje qualquer usuario logado pode enviar, alterar ou apagar QUALQUER objeto
-- dos dois buckets ("brand_auth_write" e "product_images_auth_write" usam
-- apenas auth.uid() is not null). Um cliente poderia apagar a logo da loja
-- ou as fotos dos produtos de outro vendedor.
--
-- Como o site usa os buckets (verificado em index.html):
-- - "brand": so leitura pelo site (logo e icones). Nenhum upload pelo app.
-- - "product-images": unico upload do app, caminho "<sellerId>/<produto>-<uuid>.<ext>"
--   (index.html, linha ~2952: path = `${sellerId}/${pid}-${crypto.randomUUID()}.${ext}`),
--   em que sellerId e o id do perfil do vendedor (= auth.uid() dele). O fluxo de
--   duplicar produto usa storage copy(), que exige INSERT no destino.
--
-- Regra nova:
-- - "product-images": escrever/apagar so na propria pasta do vendedor
--   (primeiro segmento do caminho = auth.uid()), ou sendo admin (admin pode
--   cadastrar produto em nome de outro vendedor). Leitura publica mantida.
-- - "brand": escrever/apagar so admin. Leitura publica mantida.
--
-- Aplicar: colar no SQL Editor do projeto zayron no Supabase e rodar.
-- Depois testar: subir uma foto num produto como vendedor e confirmar que
-- carrega; e confirmar que um cliente nao consegue apagar a foto de outro.

-- ---------------------------------------------------------------------------
-- 1. Remover as politicas permissivas atuais
-- ---------------------------------------------------------------------------
drop policy if exists "brand_auth_write" on storage.objects;
drop policy if exists "product_images_auth_write" on storage.objects;

-- ---------------------------------------------------------------------------
-- 2. "product-images": escrita restrita a pasta do proprio vendedor ou admin
-- ---------------------------------------------------------------------------
create policy "product_images_owner_insert" on storage.objects
for insert to authenticated
with check (
  bucket_id = 'product-images'
  and (
    split_part(name, '/', 1) = auth.uid()::text
    or exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'admin')
  )
);

create policy "product_images_owner_update" on storage.objects
for update to authenticated
using (
  bucket_id = 'product-images'
  and (
    split_part(name, '/', 1) = auth.uid()::text
    or exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'admin')
  )
)
with check (
  bucket_id = 'product-images'
  and (
    split_part(name, '/', 1) = auth.uid()::text
    or exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'admin')
  )
);

create policy "product_images_owner_delete" on storage.objects
for delete to authenticated
using (
  bucket_id = 'product-images'
  and (
    split_part(name, '/', 1) = auth.uid()::text
    or exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'admin')
  )
);

-- ---------------------------------------------------------------------------
-- 3. "brand": escrita restrita a admin (o site so le deste bucket)
-- ---------------------------------------------------------------------------
create policy "brand_admin_insert" on storage.objects
for insert to authenticated
with check (
  bucket_id = 'brand'
  and exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'admin')
);

create policy "brand_admin_update" on storage.objects
for update to authenticated
using (
  bucket_id = 'brand'
  and exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'admin')
)
with check (
  bucket_id = 'brand'
  and exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'admin')
);

create policy "brand_admin_delete" on storage.objects
for delete to authenticated
using (
  bucket_id = 'brand'
  and exists (select 1 from public.profiles p where p.id = auth.uid() and p.role = 'admin')
);

-- ---------------------------------------------------------------------------
-- 4. Verificacao (rodar separado, apos aplicar)
-- ---------------------------------------------------------------------------
-- select policyname, cmd from pg_policies
--  where schemaname = 'storage' and tablename = 'objects'
--  order by policyname;
-- Esperado: brand_public_read e product_images_public_read (select, mantidas)
-- + 3 product_images_owner_* + 3 brand_admin_*; nenhuma *_auth_write restante.
-- E o site https://zuppja.github.io/zayron/ continua carregando logo e catalogo.
