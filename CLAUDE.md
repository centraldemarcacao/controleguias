# Controle de Guias — instruções para o Claude

Sistema **simples de envio de guias físicas**: o Controle de Guias cadastra pacientes (nome + convênio, um por um), escolhe o
destinatário (com e-mail) e envia: e-mail imediato, planilha Google preenchida e etiquetas opcionais (só "Para: destinatário"); cada guia é Consulta ou Quimioterapia (abas da planilha).
Site estático (GitHub Pages) + Supabase. Identidade sóbria (azul-marinho `#0d3b66`). Plano **gratuito** do Supabase/GitHub:
não adotar nada pago sem o dono pedir. Comunicação em **português do Brasil**.

## Regras de negócio (não quebrar)
- Fluxo único = **remessa** (`remessa_enviar`): 1 guia por paciente (nome + convênio) ligada a `remessas`/`destinatarios`; só `central_guias`.
  A fila gera 1 e-mail (`email_remessa`) e 1 lote de planilha (`planilha_lote`); etiquetas são impressas no navegador (`etiquetas.html`,
  dados por `postMessage`, nada gravado) e mostram **apenas o destinatário**.
- **Exclusão é LÓGICA** (`guia_excluir`: apaga o nome, `excluida_em`, some das telas e da planilha; exige PIN + digitar EXCLUIR). Irreversível.
- `guide_movements` e `auditoria` são **append-only** (triggers); guias nunca sofrem DELETE. Cadeia de hash por guia e global (`auditoria`).
- **LGPD:** identificação só pelo **nome** (`patient_name`, `patient_search`); nunca CPF, matrícula ou diagnóstico (`_validar_nome_paciente`).
  `anon` não lê nada. A fila `sync_fila` NÃO guarda nome (payload montado em `_sync_reservar`). E-mails respeitam `email_com_nomes`.
- Acessos (`acessos_*`) só pelo proprietário (`_exigir_dono`). Convênio padrão SUS/Particular não se exclui.
- Removido na v11: custódia entre setores, alertas, conciliação, painéis, push, Google Forms, importação CSV (não recriar sem o dono pedir).

## Estrutura
- `web/` — PWA em HTML/CSS/JS puros (CSP estrita: **sem estilo/handler inline**, sem bibliotecas). `app.js` (login/MFA/PIN/diálogo de ação/exclusão),
  `envio.js` (Enviar guias, Guias enviadas, Destinatários), `admin.js` (Convênios, Sincronização, Acessos), `xlsx.js`, `tema.js`, `icones.js`,
  `etiquetas.*`. O frontend **só usa RPCs** (argumentos com prefixo `p_`).
- `supabase/` — `schema.sql`, `02_guias.sql` … `18_situacao_medicos.sql` (migrações **idempotentes**, nesta ordem), `verificar_instalacao.sql`,
  `instalacao_completa.sql` (**gerado**: `python3 scripts/gerar_instalacao.py`), `functions/guia-sync` (e-mail Brevo + Apps Script, verify_jwt ligado).
- Toda escrita passa por RPC `SECURITY DEFINER`; `authenticated` não tem INSERT/UPDATE/DELETE. `_travar_permissoes()` roda no fim de cada migração.
- `integracoes/planilha/` — `Planilha.gs` (Apps Script) e o guia passo a passo.
- `scripts/` — `build_site.py` (gera `dist/`, injeta CSP/config, recusa `service_role`), `gerar_instalacao.py`, `backup_pg.sh`.
- `.github/workflows/` — `deploy.yml` (testes SQL + sintaxe JS → Pages), `backup.yml`, `atualizar_banco.yml`.
- `tests/e2e/` — Playwright + `mock_supabase.py` (Auth falso + proxy de RPC sobre o Postgres real).

## Comandos
```bash
bash supabase/tests/run_local.sh                     # migrações 2x + asserções; termina com "TODOS OS TESTES PASSARAM"
python3 scripts/gerar_instalacao.py --check          # instalacao_completa.sql atualizado?
for f in web/*.js; do node --check "$f"; done
node --experimental-strip-types supabase/functions/guia-sync/teste.mjs
bash tests/e2e/preparar_db.sh                        # recria o banco do E2E (rode antes de cada execução)
SUPABASE_URL=http://127.0.0.1:5057 SUPABASE_ANON_KEY=anon.test.key python3 scripts/build_site.py
python3 tests/e2e/run_e2e.py /tmp/e2e
```
Se o cluster local estiver parado: `pg_ctlcluster 16 main start` (aguarde ~8 s).

## Ao criar uma migração nova
- Idempotente; termine com `select public._travar_permissoes();`, registre a versão em `schema_versao` / `_versao_esperada()`.
- Inclua o arquivo em `scripts/gerar_instalacao.py`, `supabase/tests/run_local.sh`, `tests/e2e/preparar_db.sh`; regenere `instalacao_completa.sql`; teste em `supabase/tests/02_testes.sql`.

## Segurança (obrigatório)
1. Nunca altere o banco de produção sem confirmação explícita do usuário; antes, backup.
2. Atualizar o banco = aplicar `supabase/instalacao_completa.sql` (ou a migração nova) e conferir `versao_schema()` = `_versao_esperada()`.
3. Ordem de publicação: primeiro o banco, depois o push no `main` (publica o site).
4. Nada de credenciais no chat nem no repositório; `service_role` jamais vai ao site.
