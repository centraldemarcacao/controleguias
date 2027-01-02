#!/usr/bin/env python3
"""
Gera supabase/instalacao_completa.sql: schema.sql + 02 … 07, na ordem certa, num único arquivo.
Cole esse arquivo inteiro no SQL Editor do Supabase (instalação nova OU atualização: é idempotente).

  python3 scripts/gerar_instalacao.py            grava o arquivo
  python3 scripts/gerar_instalacao.py --check    só confere se o arquivo está atualizado (usado no CI)
"""
import sys
from pathlib import Path

SQL = Path(__file__).resolve().parent.parent / "supabase"
ARQUIVOS = ["schema.sql", "02_guias.sql", "03_alertas_conciliacao.sql", "04_painel_gestor.sql", "05_lote_etiquetas.sql", "06_mfa.sql", "07_push_integracao.sql", "08_forms_lotes.sql", "09_convenios_sync.sql", "10_remessas.sql", "11_enxugar.sql", "12_link_planilha.sql", "13_pin_convite.sql", "14_perfis_tipo.sql", "15_nomes_titulo.sql", "16_email_opcional.sql", "17_etiqueta_medico.sql", "18_situacao_medicos.sql", "19_proprietario.sql", "20_protecao_dados.sql"]
SAIDA = SQL / "instalacao_completa.sql"


def montar() -> str:
    partes = ["-- =====================================================================\n"
              "-- INSTALAÇÃO COMPLETA (gerado por scripts/gerar_instalacao.py — não edite à mão)\n"
              f"-- Ordem: {' → '.join(ARQUIVOS)}\n"
              "-- =====================================================================\n"]
    for nome in ARQUIVOS:
        partes.append(f"\n-- >>>>>>>>>> {nome} >>>>>>>>>>\n{(SQL / nome).read_text(encoding='utf-8').rstrip()}\n")
    return "".join(partes)


if __name__ == "__main__":
    novo = montar()
    if "--check" in sys.argv:
        if not SAIDA.exists() or SAIDA.read_text(encoding="utf-8") != novo:
            print("ERRO: supabase/instalacao_completa.sql está desatualizado. Rode: python3 scripts/gerar_instalacao.py", file=sys.stderr)
            sys.exit(1)
        print("instalacao_completa.sql está atualizado.")
    else:
        SAIDA.write_text(novo, encoding="utf-8")
        print(f"gerado: {SAIDA} ({len(novo.splitlines())} linhas)")
