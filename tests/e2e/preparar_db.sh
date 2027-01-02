#!/usr/bin/env bash
# Cria o banco do teste E2E (stubs do Supabase + migrações + usuários de teste). Rode com acesso ao psql.
set -euo pipefail
cd "$(dirname "$0")/../../supabase"
DB=${1:-controle_guias_e2e}
psql -v ON_ERROR_STOP=1 -qc "drop database if exists $DB" postgres
psql -v ON_ERROR_STOP=1 -qc "create database $DB" postgres
psql -v ON_ERROR_STOP=1 -q -d "$DB" -f tests/00_stubs_supabase.sql
for f in schema.sql 02_guias.sql 03_alertas_conciliacao.sql 04_painel_gestor.sql 05_lote_etiquetas.sql 06_mfa.sql 07_push_integracao.sql 08_forms_lotes.sql 09_convenios_sync.sql 10_remessas.sql 11_enxugar.sql 12_link_planilha.sql 13_pin_convite.sql 14_perfis_tipo.sql 15_nomes_titulo.sql 16_email_opcional.sql 17_etiqueta_medico.sql 18_situacao_medicos.sql 19_proprietario.sql 20_protecao_dados.sql; do
  psql -v ON_ERROR_STOP=1 -q -d "$DB" -f "$f" >/dev/null 2>&1 || { echo "falhou: $f" >&2; exit 1; }
done
psql -v ON_ERROR_STOP=1 -q -d "$DB" >/dev/null <<'SQL'
insert into auth.users (email) values ('central@teste.local'),('recepcao@teste.local'),('quimio@teste.local'),('gestor@teste.local'),('admin@teste.local');
select public.admin_cadastrar_perfil('central@teste.local','Carla Central','central_guias','CENTRAL','1111');
select public.admin_cadastrar_perfil('recepcao@teste.local','Rita Recepção','recepcao','RECEPCAO','2222');
select public.admin_cadastrar_perfil('quimio@teste.local','Quênia Quimio','quimio','QUIMIO','3333');
select public.admin_cadastrar_perfil('gestor@teste.local','Gabriel Gestor','gestor',null,'4444');
select public.admin_cadastrar_perfil('admin@teste.local','Ada Admin','admin',null,'5555');
SQL
psql -v ON_ERROR_STOP=1 -q -d "$DB" -c "update auth.users set encrypted_password = extensions.crypt('Trocar@123', extensions.gen_salt('bf'))"
echo "banco $DB pronto"
