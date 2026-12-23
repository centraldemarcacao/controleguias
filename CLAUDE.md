# Controle de Guias — instruções para o Claude

Sistema de **custódia e rastreabilidade de guias físicas** (consulta e tratamento/quimioterapia) entre
**Central de Guias → Recepção → Quimioterapia/Tratamento** (+ Faturamento). Site estático (GitHub Pages) + Supabase.
Derivado do "Livro de Protocolo Eletrônico" (`protocolo-main`): mesma arquitetura, identidade sóbria (azul-marinho `#0d3b66`)
e infraestrutura. Plano **gratuito** do Supabase/GitHub: não adotar nada pago sem o dono pedir. Comunicação em **português do Brasil**.

## Regras de negócio (não quebrar)
- **Um único dono por guia a qualquer momento** (`current_sector_id` + `current_holder_name/user`).
- **Sem transferência silenciosa:** despachar → `em_transito` (quem despachou segue dono); só o setor de destino recebe e,
  ao receber, a custódia muda. Cada movimentação grava quem entregou, quem recebeu, origem, destino, hora e confirmação
  (PIN bcrypt e, opcionalmente, assinatura desenhada/digitada). Devolução = `return_request` + despacho marcado como retorno.
- **Quimio:** o ciclo fica em custódia da QUIMIO (`cycle_custody`) com `session_checkin`/`session_consume`; saldo zerado →
  `aguardando_retorno`; alertas se passar o SLA/turno sem baixa ou devolução.
- **Conciliação diária:** `extraviada_suspeita` + fila de fim de turno (`conciliacao_fila`, `turno_fechar`).
- `guide_movements`, `guide_signatures`, `auditoria`, `turno_fechamentos` são **append-only** (triggers); guias nunca sofrem DELETE.
  Cadeia de hash por guia (`guide_movements.prev_hash/hash`) e global (`auditoria`).
- **LGPD:** identificação só pelo **nome** (`patient_name`, `patient_search` normalizado); nunca CPF, matrícula ou diagnóstico
  (validado em `_validar_nome_paciente`). `anon` não lê nada; só perfis veem o nome. E-mails/push levam só o número da guia.
- **Forms:** destinatário externo (Thalita) só usa o Google Forms → Apps Script → Edge Function `forms-lote` (HMAC) → `_forms_ingerir_lote`
  (service_role). Parâmetros `forms_ativo`/`forms_destinatarios` só pelo SQL Editor. Ver `integracoes/google-forms/LEIAME.md`.

- **v9:** exclusão é LÓGICA (`guia_excluir`: apaga o nome, `excluida_em`, some da view); fila `sync_fila` NÃO guarda nome (payload montado em `_sync_reservar`);
  acessos só pelo dono (`_exigir_dono`). Convênio padrão SUS/Particular não se exclui. Edge Function `guia-sync` (verify_jwt ligado) usa Apps Script + Brevo.

- **v10:** fluxo principal = remessa (`remessa_enviar`): 1 guia por paciente (nome + convênio) ligadas a `remessas`/`destinatarios`; fila gera 1 e-mail (`email_remessa`) e 1 lote de planilha (`planilha_lote`); etiquetas são impressas no navegador (`etiquetas.html`, dados por `postMessage`, nada gravado). Google Forms não é mais necessário.

## Estrutura
- `web/` — PWA em HTML/CSS/JS puros (CSP estrita: **sem estilo/handler inline**, sem bibliotecas). `app.js` (núcleo, Operação
  Rápida, Quem está com o quê, Alertas), `painel.js` (Cadastro/Lote, Auditoria & Fechamento, Gestão), módulos reutilizados:
  `assinatura.js`, `qr.js`, `xlsx.js` (gerador), `avisos.js`, `tema.js`, `icones.js`. O frontend **só usa RPCs** (nunca lê tabela).
  Argumentos das RPCs têm prefixo `p_` (ex.: `guias_custodia({p_filtros})`).
- `supabase/` — `schema.sql`, `02_guias.sql` … `10_remessas.sql` (migrações **idempotentes**, nesta ordem),
  `verificar_instalacao.sql`, `instalacao_completa.sql` (**gerado**: `python3 scripts/gerar_instalacao.py`), `functions/enviar-push`, `functions/forms-lote`, `functions/guia-sync`.
- Toda escrita passa por RPC `SECURITY DEFINER`; `authenticated` não tem INSERT/UPDATE/DELETE em tabela. `_travar_permissoes()`
  roda no fim de cada migração (revoga tudo e reconcede só o permitido; helpers com `_` ficam fechados, exceto a allowlist).
- `scripts/` — `build_site.py` (gera `dist/`, injeta CSP/config, recusa chave `service_role`), `gerar_instalacao.py`,
  `backup_pg.sh`, `enviar_notificacoes.py`.
- `.github/workflows/` — `deploy.yml` (testes SQL + sintaxe JS → Pages), `backup.yml` (diário), `notificacoes.yml` (*/15 min, e-mail).
- `tests/e2e/` — Playwright + `mock_supabase.py` (Auth falso + proxy genérico de RPC sobre o Postgres real).

## Comandos
```bash
# Banco (PostgreSQL 15+ local, banco descartável): aplica as 10 migrações 2x e roda ~105 asserções. Termina com "TODOS OS TESTES PASSARAM".
bash supabase/tests/run_local.sh
python3 scripts/gerar_instalacao.py --check          # instalacao_completa.sql atualizado?
for f in web/*.js; do node --check "$f"; done        # sintaxe do JS

# E2E no navegador (precisa de psql, Playwright e Pillow)
bash tests/e2e/preparar_db.sh                        # cria o banco controle_guias_e2e
SUPABASE_URL=http://127.0.0.1:5057 SUPABASE_ANON_KEY=anon.test.key python3 scripts/build_site.py
python3 tests/e2e/run_e2e.py /tmp/e2e                # capturas de tela na pasta
```
Se o cluster local estiver parado: `pg_ctlcluster 16 main start`.

## Ao criar uma migração nova
- Idempotente (`if not exists`, `create or replace`, `drop ... if exists` antes de mudar assinatura).
- Termine com `select public._travar_permissoes();` e registre a versão em `schema_versao` / `_versao_esperada()`.
- Inclua o arquivo em `scripts/gerar_instalacao.py`, `supabase/tests/run_local.sh` (2x) e `tests/e2e/preparar_db.sh`;
  regenere `instalacao_completa.sql`; cubra com testes em `supabase/tests/02_testes.sql`.
- Alertas novos: acrescente em `_alertas_calculados` (o `_sync_alertas` resolve sozinho o que deixou de valer).

## Segurança (obrigatório)
1. Nunca altere o banco de produção sem confirmação explícita do usuário; antes, rode o backup.
2. Atualizar o banco = aplicar `supabase/instalacao_completa.sql` inteiro (idempotente, não apaga dados) e conferir
   `select public.versao_schema();` = `public._versao_esperada()`.
3. Ordem de publicação: primeiro o banco, depois o merge no `main` (publica o site).
4. Nada de credenciais no chat nem no repositório; `service_role` jamais vai ao site.
