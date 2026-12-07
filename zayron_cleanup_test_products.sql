-- zayron_cleanup_test_products.sql
-- ZAYRON — remover SOMENTE os dois produtos de teste do vendedor de teste.
-- Data: 2026-12-06. Para rodar no SQL Editor do projeto zayron (papel postgres).
-- NÃO aplicar em ateliê-amigurumi.
--
-- Motivo: a exclusão pela interface estava quebrada (o "Excluir" usava o
-- confirm() nativo, dispensado silenciosamente no navegador de teste), e os
-- dois produtos de teste ficaram no banco:
--   * 'Produto teste upload — editado' (Publicado, R$ 12,00, estoque 2,
--     VISÍVEL no catálogo público)
--   * 'Produto teste novo' (Rascunho, R$ 25,00, estoque 3)
-- Quando a correção do index.html (modal de confirmação do app) estiver
-- publicada, a exclusão pela interface passa a funcionar e este script
-- deixa de ser necessário. Se este script já tiver rodado, rodar de novo
-- não faz nada (as consultas 1 e 4 retornam 0 linhas).
--
-- Segurança: o vendedor é resolvido pelo nome exato ('Oliver' / 'Teste').
-- Se não existir exatamente um perfil com esse nome, a subquery retorna
-- 0 linhas (nada é excluído) ou mais de uma (o Postgres aborta) — nunca
-- apaga produto de outro vendedor. Confira a consulta 1 antes de rodar
-- as exclusões.
-- As imagens das linhas de product_images são removidas em cascata pelo
-- DELETE do produto. Os arquivos no bucket "product-images" têm os
-- metadados removidos na etapa 2; a exclusão pela interface (confirmDeleteProduct)
-- remove os arquivos pela API do Storage, que é o caminho completo.

-- ---------------------------------------------------------------------------
-- 1. CONFERÊNCIA — o que será excluído (esperado: 2 linhas, vendedor Oliver)
-- ---------------------------------------------------------------------------
select p.id, p.name, p.price, p.stock, p.publication_status,
       pr.name as seller_name, pr.surname as seller_surname
from public.products p
join public.profiles pr on pr.id = p.seller_id
where p.name in ('Produto teste upload — editado', 'Produto teste novo')
  and p.seller_id = (select id from public.profiles where name = 'Oliver' and surname = 'Teste');

-- ---------------------------------------------------------------------------
-- 2. Remove os metadados dos arquivos de imagem desses produtos no Storage
--    (rodar ANTES do DELETE dos produtos, pois product_images some em cascata)
-- ---------------------------------------------------------------------------
delete from storage.objects
where bucket_id = 'product-images'
  and name in (
    select pi.storage_path
    from public.product_images pi
    where pi.product_id in (
      select p.id from public.products p
      where p.name in ('Produto teste upload — editado', 'Produto teste novo')
        and p.seller_id = (select id from public.profiles where name = 'Oliver' and surname = 'Teste')
    )
  );

-- ---------------------------------------------------------------------------
-- 3. Exclui os dois produtos (cascata: product_images, product_categories,
--    cart_items, favorites, comments ligados a eles)
-- ---------------------------------------------------------------------------
delete from public.products
where name in ('Produto teste upload — editado', 'Produto teste novo')
  and seller_id = (select id from public.profiles where name = 'Oliver' and surname = 'Teste');

-- ---------------------------------------------------------------------------
-- 4. CONFERÊNCIA FINAL — esperado: 0 linhas
-- ---------------------------------------------------------------------------
select p.id, p.name
from public.products p
where p.name in ('Produto teste upload — editado', 'Produto teste novo')
  and p.seller_id = (select id from public.profiles where name = 'Oliver' and surname = 'Teste');
