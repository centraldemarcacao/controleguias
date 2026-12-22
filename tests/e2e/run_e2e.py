#!/usr/bin/env python3
"""
Teste E2E no navegador (Playwright): site real (dist/) + mock_supabase.py + PostgreSQL real.
Pré-requisitos: dist/ gerado com SUPABASE_URL=http://127.0.0.1:5057 ; banco preparado (preparar_db.sh).
Uso: python3 run_e2e.py [pasta_de_saida]
Cobre: cadastro → despacho → recebimento (com assinatura) → sessão (check-in/baixa) → devolução → importação CSV
→ extravio → fechamento de turno → painéis do gestor, além de erros de console/CSP e PIN errado.
"""
import os, subprocess, sys, time
from pathlib import Path
from playwright.sync_api import expect, sync_playwright

AQUI = Path(__file__).resolve().parent
OUT = Path(sys.argv[1] if len(sys.argv) > 1 else "/tmp/e2e-cg"); OUT.mkdir(parents=True, exist_ok=True)
PORTA, DB = 5057, "controle_guias_e2e"
URL = f"http://127.0.0.1:{PORTA}/"
SENHA = "Trocar@123"
problemas, passos = [], []

srv = subprocess.Popen([sys.executable, str(AQUI / "mock_supabase.py"), str(PORTA), DB], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
time.sleep(1.5)


def psql(q):
    return subprocess.run(["psql", "-d", DB, "-tA", "-c", q], capture_output=True, text=True).stdout.strip()


def ok(msg): passos.append(msg); print("  ok  ", msg, flush=True)


def login(page, usuario):
    page.goto(URL)
    page.locator("#form-login").wait_for(state="visible")
    page.fill("#login-email", f"{usuario}@teste.local"); page.fill("#login-senha", SENHA)
    page.click("#login-entrar")
    page.locator("#view-app").wait_for(state="visible")
    page.wait_for_timeout(600)


def sair(page):
    page.click("#btn-menu"); page.click("#c-sair"); page.locator("#view-login").wait_for(state="visible")


def aba(page, nome):
    page.click(f"#nav [data-aba={nome}]"); page.wait_for_timeout(500)


def buscar(page, q):
    aba(page, "operacao"); page.fill("#op-q", q); page.press("#op-q", "Enter"); page.locator(".guia-foco").wait_for(state="visible")


def confirmar(page, pin=None, esperar_toast=True):
    page.locator("#dlg-acao").wait_for(state="visible")
    if pin is not None: page.fill("#acao-pin", pin)
    page.click("#acao-ok")
    if esperar_toast:
        page.locator("#toast:not([hidden])").wait_for(state="visible", timeout=8000)
        t = page.inner_text("#toast"); assert "erro" not in (page.get_attribute("#toast", "class") or ""), t
        page.wait_for_timeout(300); return t


def assinar(page):
    page.check("#ac-quer-assin"); page.click("#acao-assin .modo[data-modo=desenhada]")
    b = page.locator("#acao-assin canvas.quadro").bounding_box()
    page.mouse.move(b["x"] + 30, b["y"] + 60); page.mouse.down()
    for i in range(1, 12): page.mouse.move(b["x"] + 30 + i * 20, b["y"] + 60 - (i % 3) * 20)
    page.mouse.up()


import atexit
atexit.register(srv.terminate)
with sync_playwright() as pw:
    nav = pw.chromium.launch()
    ctx = nav.new_context(viewport={"width": 1280, "height": 900}, locale="pt-BR", timezone_id="America/Fortaleza")
    page = ctx.new_page()
    page.on("console", lambda m: problemas.append(f"console {m.type}: {m.text}") if m.type in ("error", "warning") and "Failed to load resource" not in m.text else None)
    page.on("response", lambda r: print("   HTTP", r.status, r.url, r.text()[:200]) if r.status >= 400 and "/rest/" in r.url else None)
    page.on("pageerror", lambda e: problemas.append(f"pageerror: {e}"))
    pass

    # ---------- 1. Central: cadastra guia de tratamento ----------
    login(page, "central"); ok("login Central")
    assert page.locator("#nav [data-aba=cadastro]").count() == 1 and page.locator("#nav [data-aba=gestao]").count() == 0
    aba(page, "cadastro")
    f = "#cd-form"
    open("/tmp/e2e_sync.log", "w").close()
    assert page.locator("#aba-cadastro [data-ico=imprimir], #aba-cadastro #cd-etq, #etiquetas").count() == 0, "não deve haver impressão na criação"
    assert page.locator(f"{f} input:visible").count() == 2 or page.locator(f"{f} input[name=num]:visible").count() == 0, "campos extras devem ficar recolhidos"
    page.fill(f"{f} [name=ref]", "Quitéria Xavier Weber"); page.select_option(f"{f} [name=conv]", label="SUS"); page.select_option(f"{f} [name=local]", "CENTRAL")
    page.click(f"{f} summary")
    page.fill(f"{f} [name=num]", "G-E2E-001"); page.select_option(f"{f} [name=tipo]", "treatment")
    page.fill(f"{f} [name=sess]", "2"); page.fill(f"{f} [name=val]", "2027-06-30"); page.fill(f"{f} [name=pin]", "1111")
    page.click(f"{f} button[type=submit]"); page.locator("#toast:has-text('e-mail enviado')").wait_for(timeout=10000)
    assert "G-E2E-001" in page.inner_text("#toast"), page.inner_text("#toast")
    pasta = psql("select folder_code from guides where guide_number='G-E2E-001'"); assert len(pasta) == 8
    assert psql("select convenio_id is not null from guides where guide_number='G-E2E-001'") == "t"
    log = open("/tmp/e2e_sync.log").read()
    assert "planilha_criar" in log and "Quitéria Xavier Weber" in log and "email_criar" in log, log[:400]
    assert psql("select count(*) from sync_fila where status='enviado'") == "2"
    ok(f"cadastro enxuto (nome + convênio + local) sem impressão; planilha e e-mail sincronizados (pasta {pasta})")
    # convênios: criar, desativar (some do cadastro) e excluir
    aba(page, "convenios"); page.locator("#cv-novo").wait_for(); page.click("#cv-novo"); page.fill("#ac-nome", "Plano E2E"); confirmar(page)
    page.wait_for_timeout(600); assert "Plano E2E" in page.inner_text("#aba-convenios")
    page.once("dialog", lambda d: d.accept())
    page.locator("#aba-convenios tr:has-text('Plano E2E') [data-at]").click(); page.wait_for_timeout(600)
    aba(page, "cadastro"); page.wait_for_timeout(500); assert "Plano E2E" not in page.locator("#cd-form [name=conv]").inner_text(), "convênio desativado ainda aparece"
    aba(page, "convenios"); page.wait_for_timeout(300); page.once("dialog", lambda d: d.accept())
    page.locator("#aba-convenios tr:has-text('Plano E2E') [data-ex]").click(); page.wait_for_timeout(700)
    assert "Plano E2E" not in page.inner_text("#aba-convenios"); ok("CRUD de convênios (criar, desativar, excluir)")
    aba(page, "cadastro")
    # LGPD: só o nome; nada de matrícula/CPF e nenhuma coluna patient_ref no cliente
    assert "patient_ref" not in page.content() and "patient_mask" not in page.content()
    ok("LGPD: matrícula completa não aparece na tela")

    # PIN errado não conclui
    buscar(page, pasta)          # busca pelo código da pasta (QR)
    page.click("[data-acao=despachar]"); page.select_option("#ac-destino", "QUIMIO"); page.fill("#acao-pin", "9999"); page.click("#acao-ok")
    page.locator("#acao-erro:not([hidden])").wait_for(); assert page.inner_text("#acao-erro").strip(), "sem mensagem de PIN"
    ok("PIN errado é recusado com mensagem")
    page.fill("#acao-pin", "1111"); page.click("#acao-ok"); page.locator("#toast:not([hidden])").wait_for(); page.wait_for_timeout(400)
    assert psql("select current_status from guides where guide_number='G-E2E-001'") == "em_transito"
    ok("despacho Central → Quimio (em trânsito, dono segue sendo a Central)")
    page.screenshot(path=str(OUT / "01-central-despachada.png"))
    sair(page)

    # ---------- 2. Quimio: recebe com assinatura, check-in e baixa ----------
    login(page, "quimio")
    assert page.locator("#op-pendentes .res").count() >= 1, "guia não aparece em 'chegando ao meu setor'"
    buscar(page, "G-E2E-001"); assert page.locator("[data-acao=receber]").count() == 1 and page.locator("[data-acao=despachar]").count() == 0
    page.click("[data-acao=receber]"); assinar(page); page.fill("#acao-assin .pin", "3333"); confirmar(page)
    assert psql("select current_status||'|'||current_holder_name from guides where guide_number='G-E2E-001'").startswith("em_tratamento|Quênia")
    assert psql("select count(*) from guide_signatures") == "1"
    ok("recebimento na Quimio com assinatura desenhada (custódia mudou)")
    page.screenshot(path=str(OUT / "02-quimio-guia.png"))
    buscar(page, "G-E2E-001"); page.click("[data-acao=sessao]"); confirmar(page, "")  # check-in (PIN opcional)
    buscar(page, "G-E2E-001"); assert "Dar baixa" in page.inner_text("[data-acao=sessao]")
    page.click("[data-acao=sessao]"); confirmar(page, "")
    assert psql("select used_sessions||'/'||total_sessions from guides where guide_number='G-E2E-001'") == "1/2"
    ok("sessão: check-in + baixa (saldo 1 de 2)")
    buscar(page, "G-E2E-001"); assert "1 de 2" in page.inner_text(".guia-foco")
    # reporta pendência
    page.click("[data-acao=reportar]"); page.select_option("#ac-tipo", "pendencia"); page.fill("#ac-notas", "Carimbo ilegível"); confirmar(page, "")
    ok("pendência reportada")
    buscar(page, "G-E2E-001"); page.click("[data-acao=devolver]"); page.fill("#acao-pin", "3333"); confirmar(page)
    assert psql("select current_status from guides where guide_number='G-E2E-001'") == "em_transito"
    ok("devolução para a Central (em trânsito)")
    aba(page, "alertas"); page.wait_for_timeout(500)
    sair(page)

    # ---------- 3. Central: recebe a devolução, auditoria por guia ----------
    login(page, "central")
    buscar(page, "G-E2E-001"); page.click("[data-acao=receber]"); page.fill("#acao-pin", "1111"); confirmar(page)
    assert psql("select current_status from guides where guide_number='G-E2E-001'") == "na_central"
    page.click("[data-acao=historico]"); page.locator("#dlg-detalhe .tl li").first.wait_for()
    n = page.locator("#dlg-detalhe .tl li").count(); assert n >= 7, n
    assert "íntegra" in page.inner_text("#dlg-detalhe"), "cadeia deveria estar íntegra"
    page.screenshot(path=str(OUT / "03-linha-do-tempo.png")); page.click("#det-fechar")
    ok(f"linha do tempo com {n} eventos e cadeia íntegra")

    # ---------- 4. Importação CSV (simulação → confirmação) ----------
    aba(page, "cadastro")
    csv = OUT / "lote.csv"
    csv.write_text("Número da guia;Paciente;Tipo;Pagador;Validade;Sessões\nG-E2E-010;Ana Alves;consulta;SUS;30/12/2027;\nG-E2E-011;Bruno Barros;tratamento;convenio;30/12/2027;4\nG-E2E-010;Ana Alves;consulta;SUS;;\nG-E2E-012;JPS 001234;consulta;SUS;;\n", encoding="utf-8")
    page.set_input_files("#cd-arq", str(csv)); page.locator("#cd-previa table").wait_for()
    txt = page.inner_text("#cd-previa"); assert "2 válida(s), 2 com erro" in txt, txt
    assert psql("select count(*) from guides where guide_number like 'G-E2E-01%'") == "0", "simulação gravou!"
    page.fill("#cd-imp-pin", "1111"); page.click("#cd-imp-ok"); page.locator("#toast:not([hidden])").wait_for(); page.wait_for_timeout(600)
    assert psql("select count(*) from guides where guide_number in ('G-E2E-010','G-E2E-011')") == "2"
    ok("importação CSV: simulação não grava; confirmação cria só as válidas")

    # ---------- 4b. Lote do Google Forms (Edge Function chama a RPC com service_role) ----------
    psql("select public._forms_ingerir_lote('forms-e2e-0001','Thalita','envio',array['Ana Alves','Bruno Barros','Fulano Sem Guia'])")
    aba(page, "sync"); page.wait_for_timeout(600); page.click("#aba-sync details.lote summary")
    t = page.inner_text("#aba-sync"); assert "Thalita" in t and "Ana Alves" in t and "sem guia" in t, t
    ok("aba Sincronização: lote da Thalita com nomes vinculados às guias")
    page.screenshot(path=str(OUT / "04-cadastro-lote.png"))

    # ---------- 5. Recepção: extravio e fechamento de turno ----------
    buscar(page, "G-E2E-010"); page.click("[data-acao=despachar]"); page.select_option("#ac-destino", "RECEPCAO"); confirmar(page, "1111")
    sair(page); login(page, "recepcao")
    buscar(page, "G-E2E-010"); page.click("[data-acao=receber]"); confirmar(page, "2222")
    page.click("[data-acao=reportar]"); page.select_option("#ac-tipo", "extravio"); page.fill("#ac-notas", "Não está na pasta"); confirmar(page, "")
    assert psql("select current_status from guides where guide_number='G-E2E-010'") == "extraviada_suspeita"
    ok("extravio reportado → extraviada_suspeita")
    aba(page, "fechamento"); page.locator("#fc-fila table").wait_for()
    page.select_option("#fc-fila tr[data-gid] [data-res]", "nao_localizada"); page.fill("#fc-pin", "2222"); page.click("#fc-fechar")
    page.locator("#toast:not([hidden])").wait_for(); page.wait_for_timeout(500)
    assert psql("select count(*) from turno_fechamentos") == "1"
    page.screenshot(path=str(OUT / "05-fechamento.png"))
    ok("fechamento de turno registrado")
    with page.expect_download() as d:
        aba(page, "fechamento")
        if page.locator("#fc-xlsx").count(): page.click("#fc-xlsx")
        else: page.click("#fc-csv")
    assert d.value.suggested_filename.endswith((".xlsx", ".csv")); ok("exportação da conciliação baixada (" + d.value.suggested_filename + ")")
    sair(page)

    # ---------- 6. Gestor: painéis ----------
    login(page, "gestor")
    assert page.locator("#nav [data-aba=operacao]").count() == 0
    aba(page, "painel"); page.locator("#q-corpo tr").first.wait_for()
    assert page.locator("#qk .kpi").count() == 6
    assert "EXTRAVIADA" in page.inner_text("#q-corpo")
    page.screenshot(path=str(OUT / "06-quem-esta-com-o-que.png"))
    page.select_option("#qf-tipo", "treatment"); page.click("#qf button[type=submit]"); page.wait_for_timeout(600)
    ok("painel 'Quem está com o quê' com filtros e KPIs")
    aba(page, "gestao"); page.locator("#gs-corpo table").first.wait_for(); page.wait_for_timeout(500)
    assert "Carla Central" in page.inner_text("#gs-corpo"), "produtividade por usuário ausente"
    page.screenshot(path=str(OUT / "07-gestao.png"))
    aba(page, "fechamento"); page.locator("#fc-aud table").wait_for()
    assert "Cadeia de auditoria íntegra" in page.inner_text("#fc-aud")
    ok("gestão (produtividade, custódia, gargalos) e auditoria global íntegra")
    sair(page)

    # ---------- 6b. Exclusão lógica + sincronização + acessos ----------
    login(page, "central")
    page.locator("#nav [data-aba=acessos]").wait_for(); aba(page, "acessos"); page.locator("#aba-acessos table").wait_for()
    assert "Carla Central" in page.inner_text("#aba-acessos"); ok("aba Acessos visível ao proprietário")
    aba(page, "cadastro"); open("/tmp/e2e_sync.log", "w").close()
    page.fill("#cd-form [name=ref]", "Zélia Zuma Teste"); page.select_option("#cd-form [name=conv]", label="Particular"); page.select_option("#cd-form [name=local]", "RECEPCAO")
    page.click("#cd-form button[type=submit]"); page.locator("#cd-recentes tr:has-text('Zélia Zuma Teste')").wait_for(timeout=8000)
    page.wait_for_timeout(800)
    assert psql("select current_status||'|'||(select code from sectors where id=current_sector_id) from guides where patient_name='Zélia Zuma Teste'") == "na_recepcao|RECEPCAO"
    log = open("/tmp/e2e_sync.log").read(); assert "Zélia Zuma Teste" in log and "Recepção" in log
    page.locator("#cd-recentes tr:has-text('Zélia Zuma Teste') [data-excluir]").click()
    page.locator("#dlg-acao").wait_for(state="visible"); page.fill("#ac-confirma", "excluir"); confirmar(page, "1111")
    page.wait_for_timeout(800)
    assert psql("select count(*) from guides where patient_search like '%zuma%'") == "0", "nome deveria ter sido apagado"
    assert psql("select count(*) from guides where excluida_em is not null") == "1"
    assert "planilha_excluir" in open("/tmp/e2e_sync.log").read()
    assert "Zélia Zuma Teste" not in page.inner_text("#cd-recentes") and psql("select count(*) from sync_fila where status in ('pendente','erro','enviando')") == "0"
    aba(page, "sync"); page.wait_for_timeout(600); assert "Tudo sincronizado" in page.inner_text("#aba-sync")
    page.screenshot(path=str(OUT / "06b-sincronizacao.png")); ok("exclusão lógica: nome apagado, planilha notificada, tela sem a guia")
    sair(page)
    login(page, "gestor"); assert page.locator("#nav [data-aba=acessos]").count() == 0; ok("Acessos oculto para quem não é o proprietário"); sair(page)

    # ---------- 7. Tema escuro / celular ----------
    login(page, "recepcao"); page.set_viewport_size({"width": 390, "height": 800})
    page.click("#btn-menu"); page.click("#dlg-conta [data-tema-btn]"); page.click("#dlg-conta [data-tema-btn]"); page.click("#conta-fechar"); aba(page, "operacao")
    assert page.evaluate("document.documentElement.scrollWidth <= window.innerWidth + 1"), "rolagem horizontal no celular"
    page.screenshot(path=str(OUT / "08-celular-escuro.png")); ok("layout de celular sem rolagem horizontal")
    nav.close()

srv.terminate()
if problemas:
    print("\nPROBLEMAS:"); [print(" -", p) for p in problemas]; sys.exit(1)
print(f"\nE2E OK ({len(passos)} verificações). Capturas em {OUT}")
