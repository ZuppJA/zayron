# ZAYRON

Loja de variedades com identidade visual premium. Este repositório contém a versão publicada do site ZAYRON.

## Estrutura do projeto

- `index.html` — aplicação web principal.
- `manifest.json` — configurações do aplicativo web instalável (PWA).

Mantenha na raiz do repositório os arquivos necessários à publicação pelo GitHub Pages. Documentos de auditoria, cópias de segurança e scripts SQL de manutenção devem ficar fora da raiz pública, salvo quando houver uma necessidade específica de versionamento.

## Publicação

O site é publicado pelo GitHub Pages a partir da branch `main`, diretório `/ (root)`.

Endereço: https://zuppja.github.io/zayron/

Para publicar uma atualização, substitua os arquivos correspondentes na raiz do repositório e registre a alteração no histórico de versões abaixo.

## Histórico de versões

### 07/12/2026 — Revisão técnica e segurança

- Atualização do frontend para consultar `public_profiles` na vitrine de vendedores e na identificação de autores de comentários.
- Ajustes de integração com o Supabase para compatibilidade com a separação entre dados públicos e privados dos perfis.
- Revisões de segurança RLS, permissões de execução de funções, validações de RPC e índices foram aplicadas diretamente ao projeto Supabase conectado.
- Migrações aplicadas no Supabase: `zayron_public_profiles_privacy`, `zayron_rls_roles_hardening`, `zayron_rpc_guardrails`, `zayron_function_execute_hardening`, `zayron_performance_indexes` e `zayron_legacy_frontend_seller_compat`.
- A política `zayron_legacy_frontend_seller_compat` é temporária e deverá ser removida do Supabase após a publicação e validação da nova versão do frontend.
- A proteção contra senhas vazadas ainda precisa ser habilitada manualmente em Supabase → Authentication → Password Security.

### Próximas versões

Adicione uma nova seção no início deste histórico para cada publicação, com data, número ou nome da versão e um resumo objetivo das alterações.

Formato sugerido:

```text
### DD/MM/AAAA — Versão X.Y.Z
- Funcionalidade adicionada ou alterada.
- Correção realizada.
- Alteração de banco de dados (se aplicável, indicando se foi aplicada no Supabase).
```

## Observações de segurança

- Nunca publique chaves `service_role`, secret keys, tokens, senhas ou credenciais.
- A chave pública utilizada no frontend não substitui as políticas RLS e as validações do banco.
- Scripts SQL operacionais e relatórios técnicos não fazem parte deste pacote mínimo de publicação. Não execute novamente as migrações já aplicadas sem avaliar o estado atual do banco.
