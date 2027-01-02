#!/usr/bin/env bash
# Prova de restauração: decifra um backup, restaura num banco VAZIO e confere integridade e contagens.
# Uso:  BACKUP_PASSPHRASE=... RESTORE_DB_URL=postgresql://.../destino bash scripts/testar_restauracao.sh arquivo.dump.gpg
# Imprime "restauracao ok: guias=N movimentacoes=N auditoria=N" e sai com código != 0 em qualquer falha.
set -euo pipefail
arq="${1:?Informe o arquivo .dump.gpg}"
: "${BACKUP_PASSPHRASE:?Defina BACKUP_PASSPHRASE}"
: "${RESTORE_DB_URL:?Defina RESTORE_DB_URL (banco de destino VAZIO)}"
raiz="$(cd "$(dirname "$0")/.." && pwd)"
bruto="$(mktemp "${TMPDIR:-/tmp}/restauracao.XXXXXX")"
trap 'shred -u "$bruto" 2>/dev/null || rm -f "$bruto"' EXIT

gpg --batch --quiet --pinentry-mode loopback --passphrase-fd 3 --decrypt "$arq" 3<<<"$BACKUP_PASSPHRASE" > "$bruto"
# o banco de destino imita só o mínimo do Supabase (schema auth/extensions e papéis), como nos testes do projeto
psql "$RESTORE_DB_URL" -v ON_ERROR_STOP=1 -q -f "$raiz/supabase/tests/00_stubs_supabase.sql" >/dev/null
psql "$RESTORE_DB_URL" -v ON_ERROR_STOP=1 -qc "create extension if not exists pgcrypto with schema extensions" >/dev/null 2>&1
pr() { pg_restore --dbname="$RESTORE_DB_URL" --no-owner --no-privileges "$@"; }
pr --clean --if-exists --exit-on-error --section=pre-data "$bruto" 2>/tmp/restauracao_erros.txt || { echo "ERRO: falha na estrutura:" >&2; head -5 /tmp/restauracao_erros.txt >&2; exit 4; }
pr --exit-on-error --section=data "$bruto" 2>/tmp/restauracao_erros.txt || { echo "ERRO: falha nos dados:" >&2; head -5 /tmp/restauracao_erros.txt >&2; exit 4; }
# restrições, índices e gatilhos: as chaves para auth.users não podem ser criadas (os usuários ficam fora do backup, por segurança); qualquer outro erro reprova
pr --section=post-data "$bruto" 2>/tmp/restauracao_erros.txt || true
if grep -E "^pg_restore: error:" /tmp/restauracao_erros.txt | grep -vE "violates foreign key constraint" | grep -q .; then
  echo "ERRO: falha nas restrições/índices:" >&2; grep -E "^pg_restore: error:" /tmp/restauracao_erros.txt | grep -vE "violates foreign key constraint" | head -5 >&2; exit 4
fi

q() { psql "$RESTORE_DB_URL" -tAc "$1"; }
guias="$(q 'select count(*) from public.guides')"
movs="$(q 'select count(*) from public.guide_movements')"
aud="$(q 'select count(*) from public.auditoria')"
[ "$guias" -gt 0 ] || { echo "ERRO: a restauração não trouxe nenhuma guia." >&2; exit 5; }
ok="$(q "select (public._integridade() ->> 'ok')")"
[ "$ok" = "true" ] || { echo "ERRO: a conferência de integridade falhou no banco restaurado." >&2; exit 6; }
echo "restauracao ok: guias=$guias movimentacoes=$movs auditoria=$aud"
