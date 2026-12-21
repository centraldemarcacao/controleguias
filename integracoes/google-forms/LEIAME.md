# Integração Google Forms → Controle de Guias (v8)

## Arquitetura e fronteira de acesso
```
Thalita ──(só o Form)──> Google Form ──> Planilha de respostas (só o DONO)
                                              │ onFormSubmit (Apps Script)
                                              ▼  POST + HMAC-SHA256 (timestamp, nonce)
                         Edge Function forms-lote (verify_jwt=false, valida assinatura)
                                              ▼  service_role (só no servidor)
                         RPC _forms_ingerir_lote  →  forms_lotes / forms_lote_itens (+ auditoria sem nomes)
```
- Thalita **nunca** recebe acesso ao Supabase, ao painel web ou a qualquer chave. A chave `anon` não tem permissão em nenhuma tabela.
- Só o dono (perfil `central_guias`/`gestor`/`admin`, com MFA) vê os lotes na aba **Lotes (Forms)**.
- O lote é um **registro de entrega**; não muda a custódia das guias.

## Configuração
1. **Banco:** cole `supabase/instalacao_completa.sql` no SQL Editor (idempotente). Confira `select public.versao_schema();` = 8.
2. **Destinatária:** `select public._param('forms_destinatarios');` → `Thalita`. Para alterar (apenas SQL Editor):
   `update public.parametros set valor='Thalita,Outra' where chave='forms_destinatarios';` (confira o nome da tabela de parâmetros em `schema.sql`).
   Desligar: `... valor='false' where chave='forms_ativo'`.
3. **Edge Function:** publique `supabase/functions/forms-lote/index.ts` com **verify_jwt desativado**.
4. **Segredo:** gere um valor aleatório longo (ex.: `openssl rand -hex 32`) e cadastre `FORMS_HMAC_SECRET` em *Edge Functions → Secrets* no painel do Supabase. **Não cole no chat nem no repositório.**
5. **Formulário** (conta do dono): pergunta de parágrafo **"Nomes dos pacientes"** (um por linha), pergunta opcional **"Destinatário"** (padrão Thalita). Em *Configurações*: restringir respostas a quem tem o link e é da lista/organização, **não coletar e-mails** além do necessário. Compartilhe o Form com a Thalita como *respondente* (nunca editora).
6. **Planilha de respostas:** criada pelo dono; **não compartilhe** com ninguém. Extensões → Apps Script → cole `Code.gs`. Em *Propriedades do script* crie `FORMS_HMAC_SECRET` (mesmo valor) e `FUNCTION_URL` = `https://<ref>.supabase.co/functions/v1/forms-lote`.
7. Execute `instalarGatilho()` uma vez (autorize) e depois `testeLoteValidacao()`.

## Checklist de teste ponta a ponta (lote de 3 → Thalita)
1. Cadastre no sistema as guias de Jurema Brito, Carolina Silvestre e Tadeu Silva (aba Cadastro).
2. No Form, envie os 3 nomes (um por linha), destinatário Thalita.
3. Em segundos a planilha mostra `Status integração = OK — gravados 3 | vinculadas 3 | sem guia 0`.
4. Aba **Lotes (Forms)**: lote "Thalita · envio 3/3" com as guias vinculadas.
5. Reenvie a mesma resposta (ou rode o teste duas vezes com a mesma chave): `duplicado` e nenhum lote novo (idempotência).
6. Envie "Jurema Brito, Jurema Brito, 12345": 1 gravado, 2 recusados (repetido/inválido), sem eco do texto.
7. Destinatário "Outra Pessoa" → HTTP 403; assinatura/timestamp alterados → 401.
8. Auditoria: eventos `LOTE_FORMS`/`GUIA_LOTE_FORMS` sem nomes.

## Rollback
- Desligar já: `forms_ativo='false'` (Edge Function passa a responder 503) e/ou remover o gatilho do Apps Script.
- Revogar o segredo: trocar `FORMS_HMAC_SECRET` nos dois lados.
- Reverter para o modelo antigo exige restaurar o backup anterior à v8 (colunas `patient_ref/mask` foram removidas por LGPD; a migração recusa converter se já houver guias antigas — migre manualmente). As tabelas `forms_*` são append-only; não há DELETE.

## Pendências quando o GitHub voltar
- Conferir/ativar `deploy.yml` (Pages) e os Secrets/Variables (`SUPABASE_URL`, `SUPABASE_ANON_KEY`, `SUPABASE_DB_URL`).
- Fazer push dos commits locais e rodar `atualizar_banco.yml` (ou manter o SQL Editor).
- Se usar CLI/Actions para a função: `supabase functions deploy forms-lote --no-verify-jwt`.
