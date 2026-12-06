-- ZAYRON — correção do erro "permission denied for table categories"
-- Causa: o zayron_schema.sql criava as políticas de RLS, mas não dava
-- GRANT nas tabelas. No Postgres/Supabase, a política sozinha não basta:
-- sem GRANT, o papel anon (visitante sem login) recebe "permission denied
-- for table categories" ao tentar ler o catálogo. Este script é idempotente:
-- pode ser executado de novo sem erro.
--
-- Leitura pública do catálogo; escrita só para autenticados (o RLS continua
-- limitando cada operação às suas políticas).

grant usage on schema public to anon, authenticated;

grant select on all tables in schema public to anon, authenticated;
grant insert, update, delete on all tables in schema public to authenticated;

grant usage, select on all sequences in schema public to anon, authenticated;
grant execute on all functions in schema public to anon, authenticated;

-- Garante as políticas de leitura pública do catálogo, caso algum trecho
-- do RLS não tenha sido aplicado na primeira execução do schema.
alter table public.categories enable row level security;
drop policy if exists "categories_read_all" on public.categories;
create policy "categories_read_all" on public.categories for select using (true);

alter table public.products enable row level security;
drop policy if exists "products_read_all" on public.products;
create policy "products_read_all" on public.products for select using (true);

alter table public.product_categories enable row level security;
drop policy if exists "product_categories_read_all" on public.product_categories;
create policy "product_categories_read_all" on public.product_categories for select using (true);

alter table public.product_images enable row level security;
drop policy if exists "product_images_read_all" on public.product_images;
create policy "product_images_read_all" on public.product_images for select using (true);

alter table public.comments enable row level security;
drop policy if exists "comments_read_all" on public.comments;
create policy "comments_read_all" on public.comments for select using (true);

alter table public.profiles enable row level security;
drop policy if exists "profiles_read_all" on public.profiles;
create policy "profiles_read_all" on public.profiles for select using (true);
