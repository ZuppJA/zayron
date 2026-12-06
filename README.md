# 🖤💛 ZAYRON — V1.0.0

Loja de variedades com posicionamento **moderno, imponente e luxuoso** — forte, confiável e sofisticada, sem se restringir a um único segmento.

Adaptação fiel do marketplace **Fios & Artes V4.41.0** (ZuppJA/loja-atelie): mesma arquitetura, mesmos fluxos e mesma estrutura de tabelas Supabase, com a identidade visual da ZAYRON e categorias gerais de variedades.

## Paleta

- Preto `#101010` — elegância e autoridade
- Dourado `#C6A04A` — luxo e valorização
- Grafite `#252525` — modernidade
- Champagne `#F2EBDD` — equilíbrio e sofisticação

Referência visual: vitrine preta e dourada, hero “GOLD & ELEGANCE”, cards de produto com bordas douradas sobre fundo preto.

## Funcionalidades (as mesmas do Fios & Artes)

- Catálogo com busca, categorias e destaques
- Cadastro/login com confirmação de e-mail (página de marca) e recuperação de senha
- Sacola (carrinho) para visitantes e logados, favoritos
- Área do vendedor: publicar/editar/duplicar produtos, fotos, estoque, preços e promoções
- Solicitação de acesso de vendedor e gestão (admin)
- Comentários em produtos, com denúncia e moderação
- Chat vendedor ↔ cliente, com permissões de editar/excluir mensagens (não lida + não respondida = Editar + Excluir; lida + não respondida = Excluir; lida + respondida = Sem opções)
- Central de Suporte e atendimento por seções, seguir vendedores, notificações
- Compra combinada pelo WhatsApp do vendedor
- Tema claro/escuro, PWA (manifest)

## Estrutura

- `index.html` — aplicativo completo (V1.0.0)
- `manifest.json` — PWA da ZAYRON (`/zayron/`)
- `zayron_schema.sql` — esquema completo do banco (16 tabelas + funções do chat + buckets)

## Infraestrutura

- Supabase: projeto `zayron` (org Eumesmo, sa-east-1) — https://zobbsxfsyioihqggyqbg.supabase.co
- Site: GitHub Pages — https://zuppja.github.io/zayron/ (habilitar Pages no repositório, branch `main`)

## Para colocar no ar

1. No Supabase, rode `zayron_schema.sql` no SQL Editor do projeto `zayron` (ele cria as 16 tabelas, as funções do chat e os buckets públicos `brand` e `product-images`).
2. Em Authentication → URL Configuration, configure Site URL `https://zuppja.github.io/zayron/` e o redirect para a mesma URL.
3. Copie a **Publishable key** (Project Settings → API) e cole em `index.html`, na constante `SUPABASE_ANON_KEY` (hoje está como `PREENCHER_ANON_KEY_ZAYRON`). Nunca use a `service_role` key no site.
4. Envie os ícones da marca para o bucket `brand` como `zayron-icon-192.png` e `zayron-icon-512.png` (o `index.html` e o `manifest.json` já apontam para eles).
5. Habilite o GitHub Pages neste repositório (branch `main`, pasta `/`).

## Versão atual — V1.0.0

Primeira versão da ZAYRON, adaptada do Fios & Artes V4.41.0: rebrand completo (nome, paleta preto/dourado/champagne, hero de luxo em pt-BR), categorias gerais de variedades, Supabase próprio (`zayron`) e chaves/URLs atualizadas. Funcionalidade preservada, incluindo a página de confirmação de e-mail e a correção do menu do chat da V4.40.4.
