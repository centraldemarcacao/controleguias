#!/usr/bin/env bash
# Cria um banco descartável, aplica TODAS as migrações (duas vezes, para provar a idempotência) e roda os testes SQL.
# Uso: bash supabase/tests/run_local.sh [nome_do_banco]      (precisa de psql com permissão para criar bancos)
set -euo pipefail
cd "$(dirname "$0")/.."
DB=${1:-controle_guias_teste}
ARQ=(schema.sql 02_guias.sql 03_alertas_conciliacao.sql 04_painel_gestor.sql 05_lote_etiquetas.sql 06_mfa.sql 07_push_integracao.sql 08_forms_lotes.sql 09_convenios_sync.sql 10_remessas.sql 11_enxugar.sql 12_link_planilha.sql 13_pin_convite.sql 14_perfis_tipo.sql 15_nomes_titulo.sql 16_email_opcional.sql 17_etiqueta_medico.sql 18_situacao_medicos.sql 19_proprietario.sql 20_protecao_dados.sql)
psql -v ON_ERROR_STOP=1 -qc "drop database if exists $DB" postgres 2>/dev/null
psql -v ON_ERROR_STOP=1 -qc "create database $DB" postgres
psql -v ON_ERROR_STOP=1 -q -d "$DB" -f tests/00_stubs_supabase.sql >/dev/null
for rodada in 1 2; do
  for f in "${ARQ[@]}"; do psql -v ON_ERROR_STOP=1 -q -d "$DB" -f "$f" >/dev/null 2>&1 || { echo "FALHOU: $f (rodada $rodada)"; psql -v ON_ERROR_STOP=1 -q -d "$DB" -f "$f" 2>&1 | grep -i error | head -3; exit 1; }; done
done
echo "migrações aplicadas 2x sem erro (idempotentes)"
psql -v ON_ERROR_STOP=1 -q -d "$DB" -f tests/02_testes.sql 2>&1 | grep -E "NOTICE|ERROR|CONTEXT|FALHOU" | sed -E 's/^(psql:[^ ]* )?NOTICE:  //'
psql -v ON_ERROR_STOP=1 -q -d "$DB" -f verificar_instalacao.sql 2>&1 | grep -E "^(ok|FALHOU|ERRO)" || true
