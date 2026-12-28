# Controle de Guias

Envio e rastreio simples de **guias físicas**: o Controle de Guias cadastra os pacientes (um a um, cada um com o seu convênio),
escolhe **quem recebe** e clica em **Enviar**. No mesmo clique: o destinatário recebe um **e-mail** com nomes e convênios, a
**planilha Google** é preenchida e as **etiquetas** abrem para imprimir numa única folha A4 (só com "Para: destinatário").
Site estático (GitHub Pages) + Supabase (Postgres, RPCs, Edge Function) + Google Sheets/Apps Script + Brevo. **Tudo no plano gratuito.**

## Telas
| Tela | Para quê |
|---|---|
| **Enviar guias** | Escolher o destinatário, adicionar pacientes e enviar; histórico com reimpressão de etiquetas |
| **Guias enviadas** | Buscar por nome, convênio e destinatário; exportar XLSX/CSV; excluir guia |
| **Destinatários** | Nome + e-mail de quem recebe |
| **Convênios** | Criar, editar, desativar, excluir (SUS e Particular são fixos) |
| **Sincronização** | Fila da planilha e do e-mail, com "Reprocessar" |
| **Acessos** | Só o proprietário: libera/desativa pessoas |

## Segurança e LGPD
- Identificação só pelo **nome** (sem CPF, matrícula ou diagnóstico; validado no banco). `anon` não lê nada.
- O front-end só chama RPCs `SECURITY DEFINER`; nenhuma tabela aceita escrita direta; `service_role` nunca vai ao site.
- Movimentações e auditoria são **append-only**, com cadeia de hash. Excluir guia é **lógico**: o nome é apagado e a guia some das telas e da planilha.
- PIN (bcrypt) para excluir; verificação em duas etapas (MFA) disponível; sessão expira por inatividade.
- E-mails e planilha usam assinatura HMAC; nenhum segredo fica no repositório.

## Implantação
Siga **`integracoes/planilha/GUIA_PASSO_A_PASSO.md`** (Apps Script, Brevo, segredos no Supabase, primeiro acesso).
Banco: aplicar `supabase/instalacao_completa.sql` inteiro (idempotente, não apaga dados) e conferir
`select public.versao_schema();` = `select public._versao_esperada();` (**13**). Verificação: `supabase/verificar_instalacao.sql` (tudo `ok`).

> A migração `11_enxugar.sql` remove do banco a custódia entre setores, alertas, conciliação, painéis, avisos push, Google Forms e a importação CSV.
> Os arquivos 02–10 continuam na cadeia só como histórico (a 11 desfaz o que não é mais usado); guias, movimentações e auditoria são preservadas.

## Testes
```bash
bash supabase/tests/run_local.sh                                   # migrações 2x + asserções SQL
node --experimental-strip-types supabase/functions/guia-sync/teste.mjs
for f in web/*.js; do node --check "$f"; done
bash tests/e2e/preparar_db.sh && SUPABASE_URL=http://127.0.0.1:5057 SUPABASE_ANON_KEY=anon.test.key python3 scripts/build_site.py && python3 tests/e2e/run_e2e.py /tmp/e2e
```
Convenções para quem for alterar o código: `CLAUDE.md`.
