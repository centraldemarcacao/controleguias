# Controle de Guias

Custódia e rastreabilidade de **guias físicas** (consulta e tratamento/quimioterapia) entre
**Central de Guias → Recepção → Quimioterapia/Tratamento** (+ Faturamento). Site estático (GitHub Pages) + Supabase,
no mesmo padrão do Livro de Protocolo Eletrônico. Veja `CLAUDE.md` para convenções e comandos.

---

## 1. O que mudou em relação ao `protocolo-main`

| Área | `protocolo-main` | Controle de Guias |
|---|---|---|
| Objeto | Correspondência/demanda judicial (Portaria → ADM → Setor) | Guia física com **custódia única** (Central → Recepção → Quimio/Faturamento) |
| Modelo | `protocolos`, `tramites`, `setores`… | `sectors`, `guides`, `guide_movements` (append-only, hash por guia), `guide_signatures`, `guide_alerts`, `turno_fechamentos` |
| Perfis | portaria, adm, super_setor, gestor | `central_guias`, `recepcao`, `quimio`, `gestor`, `admin` (RLS + RPC) |
| Transferência | Trâmite com etapas | **Despacho → em trânsito → recebimento** pelo setor de destino; sem transferência silenciosa; devolução como fluxo próprio |
| Quimio | — | Ciclo de sessões (`total/used/remaining`), validade, pagador SUS/convênio, check-in/baixa por sessão, custódia do ciclo na Quimio, saldo zerado → `aguardando_retorno` |
| Alertas | SLA de protocolo | `_alertas_calculados` (11 tipos: trânsito parado, SLA do setor, sessão sem baixa, ciclo parado, saldo zerado/baixo, vencimento, parada longa, extravio suspeito, fim de turno sem retorno) + `pg_cron` a cada 15 min, push e e-mail |
| Conciliação | — | Status `extraviada_suspeita`, fila de fim de turno (último recebedor, tempo parado), fechamento de turno, export XLSX/CSV |
| LGPD | Descrição do documento fora de avisos | **Identificação só pelo nome** (`patient_name`; sem matrícula/CPF/diagnóstico, validado no banco). Nome visível apenas a usuários com perfil; `anon` nunca lê. E-mails/push levam só número da guia. `guia_revelar_paciente` foi removida. |
| Painéis | Produtividade/SLA | Produtividade por setor/usuário, tempo médio de custódia (média/mediana/P90), gargalos, custódia por pessoa, "Quem está com o quê" com filtros |
| Frontend | Livro/fichas | Operação Rápida (busca por NOME (ou nº/QR), botões grandes, modal com PIN/assinatura), Cadastro/Lote (CSV e XLSX, etiqueta com QR), Auditoria & Fechamento |
| Removido | Fotos (Storage), backup de fotos, tipos de documento, delegação | — |
| Reaproveitado | `assinatura.js`, `qr.js`, `xlsx.js`, `avisos.js`, `tema.js`, `icones.js`, Edge Function `enviar-push`, MFA, PIN bcrypt, auditoria com hash, `build_site.py`, backup cifrado, `gerar_instalacao.py`, harness E2E |
| Visual | `#1f4e6e` | Azul-marinho `#0d3b66`, temas claro/escuro/automático |

**Extensões além da especificação (decisão consciente — revise):**
- Ações extras no histórico: `session_checkin`, `mark_found` (guia localizada) e `dispatch_cancel` (cancelar despacho); status extra `no_faturamento`.
- Tabelas de apoio: `guide_signatures`, `turno_fechamentos`, `push_config`, `push_inscricoes`, `integracao_config`.
- `central_guias` pode atuar na **Central ou no Faturamento** (setor definido no perfil). Gestor/admin são **somente leitura** na custódia
  (podem reportar extravio, revelar paciente com motivo e fechar turno).
- PIN é **obrigatório** em transferências por padrão (`pin_obrigatorio_transferencia`) e **opcional** em sessões; assinatura é opcional
  (`assinatura_obrigatoria`). Todos ajustáveis pelo admin em Gestão → Parâmetros.
- Importação: lê CSV e XLSX no navegador (sem bibliotecas; XLSX usa `DecompressionStream`, presente nos navegadores atuais).

---

## 2. Ordem exata para rodar os SQLs no Supabase

No **SQL Editor** do projeto novo (plano gratuito), um arquivo por vez, **sempre nesta ordem** (todos idempotentes; repetir é seguro):

1. `supabase/schema.sql` — base, perfis, PIN, auditoria, `_uid()` com MFA
2. `supabase/02_guias.sql` — guias, movimentações, RPCs de custódia, LGPD
3. `supabase/03_alertas_conciliacao.sql` — alertas, conciliação, fechamento de turno, `pg_cron` (se disponível)
4. `supabase/04_painel_gestor.sql` — painéis do gestor e administração
5. `supabase/05_lote_etiquetas.sql` — importação em lote e etiquetas
6. `supabase/06_mfa.sql` — verificação em duas etapas
7. `supabase/07_push_integracao.sql` — avisos no aparelho e fila de e-mail
8. `supabase/08_forms_lotes.sql` — lotes recebidos do Google Forms (`_forms_ingerir_lote`, `lotes_listar`)

> Atalho: cole `supabase/instalacao_completa.sql` (é a concatenação 1→8, gerada por `python3 scripts/gerar_instalacao.py`).

Depois:

8. **Extensão `pg_cron`** (opcional, recomendada): Database → Extensions → habilite `pg_cron` e reaplique `03_alertas_conciliacao.sql` (agenda `controle-guias-alertas` a cada 15 min).
9. **Usuários:** crie cada um em Authentication → Users (e-mail + senha provisória) e rode no SQL Editor:
   ```sql
   select public.admin_cadastrar_perfil('email@hospital.br','Nome Completo','central_guias','CENTRAL','1234');
   -- papéis: central_guias | recepcao | quimio | gestor | admin   ·   setores: CENTRAL | RECEPCAO | QUIMIO | FATURAMENTO (gestor/admin: null)
   ```
   O PIN provisório é trocado no primeiro acesso.
10. **Avisos no celular (opcional):** publique `supabase/functions/enviar-push` e rode `select public.admin_preparar_push('https://<projeto>.supabase.co/functions/v1/enviar-push');`.
11. **E-mails (opcional):** `select public.admin_definir_segredo_integracao('<segredo longo>');` e cadastre `INTEGRACAO_SEGREDO` + `SMTP_*` nos segredos do GitHub.
12. **Conferência:** rode `supabase/verificar_instalacao.sql` (tudo `ok`; só aparece `AVISO` se o `pg_cron` não estiver ligado) e `select public.versao_schema(), public._versao_esperada();` (iguais a 7).

**Publicação do site:** em Settings → Secrets and variables → Actions → *Variables*, defina `SUPABASE_URL` e `SUPABASE_ANON_KEY` (chave **pública**; o build recusa `service_role`), opcionalmente `UNIDADE`, `TIMEZONE`, `IDLE_MINUTES`. Ative GitHub Pages (Source: GitHub Actions) e faça push no `main`. Backup: segredos `SUPABASE_DB_URL` e `BACKUP_PASSPHRASE` (≥16 caracteres) num repositório **privado**.

**Testes locais:** `bash supabase/tests/run_local.sh` (SQL), `python3 tests/e2e/run_e2e.py` (navegador) — veja `CLAUDE.md`.

---

## 3. Checklist do piloto de 7 dias

Participantes: **Central de Guias**, **Recepção**, **Quimioterapia**, um **gestor** e um responsável de TI. Escopo sugerido: 1 turno por dia, até ~30 guias ativas (inclua ao menos 5 guias de tratamento).

**Dia 0 — preparação (TI + gestor)**
- [ ] SQLs aplicados na ordem da seção 2 e `verificar_instalacao.sql` sem falhas
- [ ] Usuários criados (1–2 por setor) com PIN provisório; gestor com MFA ativado
- [ ] Site publicado; instalado como app nos celulares/PCs da Recepção e da Quimio
- [ ] Leitor de QR USB testado no campo de busca (ou câmera, se o navegador suportar)
- [ ] Impressora de etiquetas testada (90×50 mm) e SLAs revisados em Gestão → Parâmetros
- [ ] Backup executado e conferido (verde)

**Dia 1 — Central de Guias:** cadastrar as guias do dia (individual e 1 lote CSV); colar etiqueta/QR na capa de cada pasta; despachar para Recepção/Quimio; conferir que nenhuma guia sai sem despacho no sistema.
**Dia 2 — Recepção:** receber todas as guias despachadas (PIN, assinatura em ao menos algumas); despachar para atendimento/Quimio; testar **devolução à Central**; registrar uma pendência de teste.
**Dia 3 — Quimioterapia:** receber ciclos; fazer **check-in e baixa de sessão** em todo atendimento; observar o destaque de saldo baixo/zerado; devolver um ciclo zerado à Central.
**Dia 4 — Alertas e SLA:** deixar de propósito uma guia em trânsito e uma sessão sem baixa até estourar o prazo; confirmar que o alerta aparece (sino, push/e-mail) e some sozinho após a correção.
**Dia 5 — Conciliação:** fechar o turno em cada setor (fila de pendentes, último recebedor, tempo parado); simular **extravio** (marcar "não localizada") e depois "Guia localizada"; exportar XLSX/CSV.
**Dia 6 — Auditoria e gestão:** abrir a linha do tempo de 3 guias e conferir "cadeia íntegra"; revisar produtividade, tempo médio de custódia e gargalos; revisar a trilha global.
**Dia 7 — Fechamento do piloto:** comparar guias físicas × sistema (inventário completo); coletar tempo por operação (meta: 2 cliques / <20 s); listar dificuldades; decidir parâmetros finais (PIN obrigatório? assinatura? SLAs?).

**Critérios de sucesso:** 100% das guias físicas localizadas conforme o sistema; nenhuma transferência fora do sistema; zero dado pessoal além do nome nas telas e nenhum nome em e-mails/push; alertas relevantes (poucos falsos positivos); equipes dispostas a continuar.
**Se algo falhar:** não improvise no banco de produção; anote guia/hora/usuário, exporte o relatório de movimentações e acione a TI (restauração: backup cifrado `gpg -d … | pg_restore`).


## Refatoração LGPD / Google Forms (v8)
Detalhes, configuração, checklist e rollback: **`integracoes/google-forms/LEIAME.md`**.
Resumo: busca e controle pelo **nome**; Thalita acessa **apenas o Google Forms**; Forms → Apps Script (HMAC-SHA256) → Edge Function `forms-lote` → RPC `_forms_ingerir_lote` (só `service_role`).


## v9 — convênios, cadastro enxuto, exclusão e sincronização
Cadastro só com **nome + convênio + localização**; **excluir guia** (lógica, apaga o nome); **CRUD de convênios**; **Acessos** (proprietário);
**sincronização imediata** com a planilha Google (Apps Script) e **e-mail formal** ao setor (Brevo grátis), com status e "Reprocessar".
Implantação e checklist: **`integracoes/google-forms/GUIA_DEPLOY_GRATUITO.md`**.

## v10 — fluxo simples: Enviar guias (remessa)
1. **Destinatários:** cadastre nome + e-mail de quem recebe as guias (aba *Destinatários*).
2. **Enviar guias:** escolha o destinatário, adicione os pacientes **um por um** (nome + convênio de cada um) e clique em **Enviar**.
3. No mesmo clique: **e-mail** ao destinatário com nomes e convênios; **planilha** Google preenchida (uma linha por guia, com destinatário e remetente);
   **etiquetas** abertas para imprimir em **uma folha A4** (cada etiqueta com *Para* e *De*). *Últimas remessas* permite reimprimir e excluir guias.
- Não precisa de Google Form. O Apps Script só recebe as linhas da planilha (`Planilha.gs`); o e-mail sai pelo Brevo (gratuito).
- As guias entram na Central (custódia continua disponível em *Operação Rápida*). Migração: `10_remessas.sql`.
