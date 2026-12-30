#!/usr/bin/env python3
"""
Teste E2E no navegador (Playwright): site real (dist/) + mock_supabase.py + PostgreSQL real.
Pré-requisitos: dist/ gerado com SUPABASE_URL=http://127.0.0.1:5057 ; banco preparado (preparar_db.sh).
Uso: python3 run_e2e.py [pasta_de_saida]
Cobre: destinatários e convênios → remessa (e-mail, planilha, etiquetas só com "Para") → reimpressão → Guias enviadas (busca/filtros/exclusão)
→ sincronização → perfis sem acesso → celular, além de erros de console/CSP.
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

    # ---------- 1. Central: destinatário, convênios e remessa (fluxo simples) ----------
    login(page, "central"); ok("login Central")
    assert page.locator("#nav [data-aba=enviar]").count() == 1 and page.locator("#nav [data-aba=destinatarios]").count() == 1
    assert page.locator("#nav [data-aba=cadastro]").count() == 0 and page.locator("#nav [data-aba=gestao]").count() == 0
    assert page.locator("#aba-enviar").is_visible(), "a Central deve abrir direto em Enviar guias"
    # conta: alternar tema claro/escuro e trocar o PIN (4 dígitos, sequência aceita)
    page.click("#btn-menu"); page.locator("#c-pin").wait_for()
    rot = page.inner_text("#conta-corpo [data-tema-btn]").strip(); assert rot in ("Tema claro", "Tema escuro"), rot
    antes = page.evaluate("document.documentElement.dataset.tema || 'auto'")
    page.click("#conta-corpo [data-tema-btn]"); depois = page.evaluate("document.documentElement.dataset.tema")
    assert depois in ("claro", "escuro") and depois != antes, (antes, depois)
    assert page.inner_text("#conta-corpo [data-tema-btn]").strip() != rot, "o botão deve mostrar a ação oposta"
    page.screenshot(path=str(OUT / "00-conta.png")); page.click("#c-pin")
    assert page.get_attribute("#ac-novo", "maxlength") == "4" and page.get_attribute("#ac-novo2", "maxlength") == "4", "novo PIN: no máximo 4 dígitos"
    # digitando como uma pessoa: Enter no PIN atual vai ao próximo campo (não envia) e o aviso some ao digitar
    page.click("#ac-atual"); page.keyboard.type("1111"); page.keyboard.press("Enter")
    assert page.evaluate("document.activeElement.id") == "ac-novo" and page.locator("#acao-erro").is_hidden(), "Enter não deve enviar com campos vazios"
    page.keyboard.type("1234"); page.keyboard.press("Enter"); assert page.evaluate("document.activeElement.id") == "ac-novo2"
    page.click("#acao-ok"); page.locator("#acao-erro:not([hidden])").wait_for(); assert "Repita" in page.inner_text("#acao-erro") or "preencha" in page.inner_text("#acao-erro").lower()
    page.keyboard.type("1"); assert page.locator("#acao-erro").is_hidden(), "o aviso deve sumir ao voltar a digitar"
    page.fill("#ac-atual", "1111"); page.fill("#ac-novo", "12"); page.fill("#ac-novo2", "12"); page.click("#acao-ok")
    page.locator("#acao-erro:not([hidden])").wait_for(); assert "exatamente 4" in page.inner_text("#acao-erro")
    page.fill("#ac-novo", "1234"); page.fill("#ac-novo2", "1235"); page.click("#acao-ok")
    page.locator("#acao-erro:not([hidden])").wait_for(); assert "não são iguais" in page.inner_text("#acao-erro")
    page.fill("#ac-novo2", "1234"); confirmar(page)
    assert psql("select deve_trocar_pin from public.perfis where email = 'central@teste.local'") == "f"
    page.click("#btn-menu"); page.click("#c-pin"); page.fill("#ac-atual", "1234"); page.fill("#ac-novo", "1111"); page.fill("#ac-novo2", "1111"); confirmar(page)
    page.click("#btn-menu"); page.click("#conta-corpo [data-tema-btn]"); page.click("#conta-fechar")
    ok("Conta: tema claro/escuro alterna; PIN de 4 dígitos (1234 aceito) e confirmação do novo PIN")
    open("/tmp/e2e_sync.log", "w").close()
    # sem destinatário: o sistema avisa e leva ao cadastro
    page.locator("#en-sem-dest").wait_for(state="visible"); assert page.locator("#en-enviar").is_disabled()
    ok("Enviar guias avisa quando não há destinatário e bloqueia o envio")
    aba(page, "destinatarios"); page.locator("#ds-novo").wait_for(); page.click("#ds-novo")
    page.fill("#ac-nome", "Thalita Lima"); page.fill("#ac-email", "thalita@exemplo.org"); confirmar(page)
    page.wait_for_timeout(500); assert "Thalita Lima" in page.inner_text("#aba-destinatarios") and "thalita@exemplo.org" in page.inner_text("#aba-destinatarios")
    page.click("#ds-novo"); page.fill("#ac-nome", "Sem Email"); page.fill("#ac-email", "invalido"); page.click("#acao-ok")
    page.locator("#acao-erro:not([hidden])").wait_for(); assert "e-mail" in page.inner_text("#acao-erro").lower(); page.click("#acao-cancelar")
    ok("destinatário cadastrado com e-mail; e-mail inválido é recusado")
    # convênios: criar, desativar (some de Enviar guias) e excluir
    aba(page, "convenios"); page.locator("#cv-novo").wait_for(); page.click("#cv-novo"); page.fill("#ac-nome", "Plano E2E"); confirmar(page)
    page.wait_for_timeout(600); assert "Plano E2E" in page.inner_text("#aba-convenios")
    page.once("dialog", lambda d: d.accept())
    page.locator("#aba-convenios tr:has-text('Plano E2E') [data-at]").click(); page.wait_for_timeout(600)
    aba(page, "enviar"); page.wait_for_timeout(500); assert "Plano E2E" not in page.locator("#en-conv").inner_text(), "convênio desativado ainda aparece"
    aba(page, "convenios"); page.wait_for_timeout(300); page.once("dialog", lambda d: d.accept())
    page.locator("#aba-convenios tr:has-text('Plano E2E') [data-ex]").click(); page.wait_for_timeout(700)
    assert "Plano E2E" not in page.inner_text("#aba-convenios"); ok("CRUD de convênios (criar, desativar, excluir)")

    # remessa: 3 pacientes, cada um com o seu convênio
    aba(page, "enviar"); page.wait_for_timeout(400)
    assert page.locator("#en-sem-dest").is_hidden() and page.locator("#en-enviar").is_disabled()
    page.select_option("#en-dest", label="Thalita Lima")
    page.fill("#en-nome", "x"); page.click("#en-add button[type=submit]"); page.locator("#en-erro:not([hidden])").wait_for()
    page.fill("#en-nome", "  joão   DOS santos"); page.press("#en-nome", "Tab"); assert page.input_value("#en-nome") == "João dos Santos", page.input_value("#en-nome")
    page.fill("#en-nome", "RAUAN COSTA E SILVA"); page.locator("#en-conv").focus(); assert page.input_value("#en-nome") == "Rauan Costa e Silva"; page.fill("#en-nome", "")
    ok("nome do paciente vira Title Case pt-BR ao sair do campo")
    for nome, conv in [("Jurema Brito", "SUS"), ("Carolina Silvestre", "Particular"), ("Tadeu Silva", "SUS")]:
        if nome == "Jurema Brito": page.fill("#en-med", "dra. marcele  AUREA"); page.press("#en-med", "Tab"); page.fill("#en-data", "2026-12-30")
        else: page.fill("#en-med", ""); page.fill("#en-data", "")
        page.fill("#en-nome", nome); page.select_option("#en-conv", label=conv); page.press("#en-nome", "Enter"); page.wait_for_timeout(150)
    assert page.locator("#en-lista tbody tr").count() == 3 and "Enviar 3 guia(s) para Thalita Lima" in page.inner_text("#en-enviar")
    page.locator("#en-lista tr:has-text('Tadeu Silva') [data-rm]").click(); assert page.locator("#en-lista tbody tr").count() == 2
    page.fill("#en-nome", "Tadeu Silva"); page.select_option("#en-conv", label="Particular"); page.select_option("#en-tipo", label="Quimioterapia"); page.click("#en-add button[type=submit]")
    assert page.locator("#en-lista tbody tr").count() == 3
    page.screenshot(path=str(OUT / "01-enviar-lista.png")); ok("lista da remessa: adiciona um a um, cada paciente com o seu convênio; remove item")
    assert not page.locator("#en-etq").is_checked(), "etiquetas devem vir desmarcadas por padrão"
    n_abas = len(ctx.pages); page.click("#en-enviar"); page.locator("#en-pos:not([hidden])").wait_for(timeout=15000)
    assert len(ctx.pages) == n_abas, "o envio não pode abrir as etiquetas sozinho"
    assert psql("select count(*) from guides where guide_type='treatment'") == "1" and psql("select count(*) from guides where guide_type='consultation'") == "2"
    with ctx.expect_page() as pop:
        page.click("#en-imprimir")
    et = pop.value; et.on("pageerror", lambda e: problemas.append(f"pageerror etiquetas: {e}"))
    et.locator(".etq").first.wait_for(timeout=10000)
    assert et.locator(".etq").count() == 3 and et.locator(".folha").count() == 1, "as 3 etiquetas devem caber numa única folha"
    tx = et.inner_text("#folhas")
    for esperado in ("Jurema Brito", "Carolina Silvestre", "Tadeu Silva", "Para: Thalita Lima", "Guia de consulta · SUS", "Guia de consulta · Particular", "Guia de quimioterapia · Particular", "Dra. Marcele Aurea · Atendimento dia 30/12", "Entregue:", "Recebido:"):
        assert esperado in tx, (esperado, tx)
    assert "De:" not in tx and "Carla Central" not in tx, "a etiqueta deve mostrar só quem recebe"
    assert et.evaluate("(() => { const b = document.querySelector('.etq').getBoundingClientRect(); return Math.abs(b.width / 96 * 25.4 - 100) < 0.6 && Math.abs(b.height / 96 * 25.4 - 42) < 0.6; })()"), "etiqueta deve medir 100 x 42 mm"
    assert "opcional" not in tx.lower() and "opcional" not in page.inner_text("#en-add").lower(), "não deve aparecer a palavra opcional"
    assert et.evaluate("(() => { const g = document.querySelector('.grade'); return g.scrollHeight <= g.clientHeight + 1 && document.querySelector('.folha').scrollHeight <= document.querySelector('.folha').clientHeight + 1; })()"), "etiquetas estouram a folha"
    et.screenshot(path=str(OUT / "01b-etiquetas.png"), full_page=True); et.close()
    page.locator("#en-resultado.ok").wait_for(timeout=10000)
    resultado = page.inner_text("#en-resultado"); assert "E-mail enviado" in resultado and "Planilha atualizada" in resultado, resultado
    assert psql("select count(*) from guides where remessa_id is not null") == "3" and psql("select count(distinct convenio_id) from guides where remessa_id is not null") == "2"
    log = open("/tmp/e2e_sync.log").read()
    assert '"email_remessa"' in log and "thalita@exemplo.org" in log and "Carolina Silvestre" in log and "Carla Central" in log, log[:500]
    assert log.count('"planilha_lote"') == 1 and '"destinatario": "Thalita Lima"' in log and '"remessa": "' in log
    assert log.index('"email_remessa"') < log.index('"planilha_lote"'), "o e-mail deve sair antes da planilha"
    assert psql("select count(*) from sync_fila where status='enviado'") == "4" and psql("select count(*) from sync_fila where status<>'enviado'") == "0"
    assert page.locator("#en-lista tbody tr").count() == 0 and page.locator("#en-enviar").is_disabled(), "lista deve esvaziar após o envio"
    assert '"tipo": "Quimioterapia"' in open("/tmp/e2e_sync.log").read() or '"tipo":"Quimioterapia"' in open("/tmp/e2e_sync.log").read(), "planilha deve receber o tipo"
    ok("Enviar: e-mail ao destinatário, planilha em lote (com tipo), etiquetas só sob pedido, numa folha só com o destinatário, lista esvaziada")
    page.locator("#en-hist details summary").first.click()
    with ctx.expect_page() as pop2:
        page.click("#en-hist [data-reimp]")
    et2 = pop2.value; et2.locator(".etq").first.wait_for(timeout=10000); assert et2.locator(".etq").count() == 3; et2.close()
    ok("reimpressão das etiquetas pelo histórico de remessas")
    # ---------- 2. Guias enviadas: busca, filtros, exportação e exclusão ----------
    aba(page, "guias"); page.locator("#gv-corpo tr").first.wait_for()
    assert page.locator("#gv-corpo tr").count() == 3 and "3 guia(s)" in page.inner_text("#gv-total")
    page.fill("#gv-q", "carol"); page.click("#gv-form button[type=submit]"); page.wait_for_timeout(500)
    assert page.locator("#gv-corpo tr").count() == 1 and "Carolina Silvestre" in page.inner_text("#gv-corpo") and "Thalita Lima" in page.inner_text("#gv-corpo")
    page.click("#gv-limpar"); page.wait_for_timeout(500); page.select_option("#gv-conv", label="Particular"); page.click("#gv-form button[type=submit]"); page.wait_for_timeout(500)
    assert page.locator("#gv-corpo tr").count() == 2 and "Jurema" not in page.inner_text("#gv-corpo")
    page.screenshot(path=str(OUT / "02-guias-enviadas.png")); ok("Guias enviadas: busca por nome e filtro por convênio")
    # situação da guia, filtro por médico/data, repetir e cadastro de médicos
    page.click("#gv-limpar"); page.wait_for_timeout(500)
    page.fill("#gv-med", "marcele"); page.fill("#gv-de", "2026-12-30"); page.fill("#gv-ate", "2026-12-30"); page.click("#gv-form button[type=submit]"); page.wait_for_timeout(500)
    assert page.locator("#gv-corpo tr").count() == 1 and "Jurema Brito" in page.inner_text("#gv-corpo") and "Enviada" in page.inner_text("#gv-corpo"), page.inner_text("#gv-corpo")
    page.locator("#gv-corpo tr:has-text('Jurema') [data-sit]").click(); page.wait_for_timeout(700)
    assert "Entregue" in page.inner_text("#gv-corpo"); page.locator("#gv-corpo tr:has-text('Jurema') [data-sit]").click(); page.wait_for_timeout(700)
    assert "Recebida" in page.inner_text("#gv-corpo") and psql("select situacao from guides where patient_search like '%jurema%'") == "recebida"
    page.click("#gv-limpar"); page.wait_for_timeout(400); page.click("#gv-resumo [data-sit=recebida]"); page.wait_for_timeout(500)
    assert page.locator("#gv-corpo tr").count() == 1 and "Recebidas: 1" in page.inner_text("#gv-resumo")
    page.locator("#gv-corpo tr:has-text('Jurema') [data-rep]").click(); page.locator("#en-lista tbody tr").first.wait_for()
    assert page.locator("#en-lista tbody tr").count() == 1 and "Jurema Brito" in page.inner_text("#en-lista") and "Dra. Marcele Aurea" in page.inner_text("#en-lista")
    page.click("#en-lista [data-dup]"); assert page.locator("#en-lista tbody tr").count() == 2; page.click("#en-limpar")
    aba(page, "medicos"); page.locator("#aba-medicos table").wait_for(); assert "Dra. Marcele Aurea" in page.inner_text("#aba-medicos")
    ok("situação (entregue/recebida), filtros por médico/data, repetir guia e aba Médicos")
    aba(page, "guias"); page.wait_for_timeout(500)
    page.click("#gv-limpar"); page.wait_for_timeout(500)
    page.locator("#gv-corpo tr:has-text('Tadeu Silva') [data-ex]").click()
    page.fill("#ac-confirma", "talvez"); page.fill("#acao-pin", "1111"); page.click("#acao-ok")
    page.locator("#acao-erro:not([hidden])").wait_for(); assert "EXCLUIR" in page.inner_text("#acao-erro")
    page.screenshot(path=str(OUT / "06-excluir.png"))
    page.fill("#ac-confirma", "EXCLUIR"); page.fill("#acao-pin", "9999"); page.click("#acao-ok")
    page.locator("#acao-erro:not([hidden])").wait_for(); ok("exclusão exige a palavra EXCLUIR e o PIN correto")
    page.fill("#acao-pin", "1111"); page.click("#acao-ok"); page.locator("#toast:not([hidden])").wait_for(); page.wait_for_timeout(900)
    assert psql("select count(*) from guides where patient_search like '%tadeu%'") == "0", "nome deveria ter sido apagado"
    assert psql("select count(*) from guides where excluida_em is not null") == "1" and "planilha_excluir" in open("/tmp/e2e_sync.log").read()
    assert page.locator("#gv-corpo tr").count() == 2 and "Tadeu" not in page.inner_text("#aba-guias")
    ok("exclusão lógica: nome apagado, planilha notificada, tela sem a guia")

    # ---------- 3. Sincronização e acessos (a Central é a proprietária) ----------
    aba(page, "sync"); page.wait_for_timeout(600)
    assert "Tudo sincronizado" in page.inner_text("#aba-sync") and "Google Forms" not in page.inner_text("#aba-sync")
    page.screenshot(path=str(OUT / "03-sincronizacao.png")); ok("Sincronização em dia, sem resquícios do Forms")
    page.wait_for_selector("#nav [data-aba=acessos]"); aba(page, "acessos"); page.wait_for_timeout(500)
    assert "Carla Central" in page.inner_text("#aba-acessos") and "Proprietário original" in page.inner_text("#aba-acessos") and "Recepção" not in page.locator("#ac-novo").inner_text()
    page.click("#ac-novo"); assert page.locator("#ac-papel option").count() == 4; page.click("#acao-cancelar"); ok("Acessos visível ao proprietário (3 perfis + Proprietário oferecidos)")
    nomes = [page.locator("#nav button").nth(i).inner_text().strip() for i in range(page.locator("#nav button").count())]
    assert nomes == ["Enviar guias", "Guias enviadas", "Destinatários", "Médicos", "Convênios", "Sincronização", "Acessos"], nomes
    ok("menu enxuto: " + ", ".join(nomes))
    sair(page)

    # ---------- 4. Outros perfis ----------
    login(page, "gestor"); assert page.locator("#nav [data-aba=acessos]").count() == 0 and page.locator("#nav [data-aba=enviar]").count() == 0
    assert page.locator("#aba-guias").is_visible() and "Carolina Silvestre" in page.inner_text("#aba-guias"); assert page.locator("#nav [data-aba=convenios]").count() == 0 and page.locator("#nav [data-aba=sync]").count() == 0, "gestor não gerencia convênios nem sincronização"
    assert page.locator("#gv-corpo [data-ex]").count() == 0 and "Quimioterapia" in page.inner_text("#aba-guias") or "Consulta" in page.inner_text("#aba-guias")
    assert page.locator("#gv-corpo [data-ex]").count() == 0, "gestor não exclui guias"
    aba(page, "destinatarios"); page.wait_for_timeout(500); assert page.locator("#ds-novo").count() == 0, "gestor não cadastra destinatários"
    ok("Gestor só consulta: sem Enviar, Acessos, Convênios, Sincronização, exclusão e cadastro de destinatários"); sair(page)
    login(page, "admin"); nomes_adm = [page.locator("#nav button").nth(i).inner_text().strip() for i in range(page.locator("#nav button").count())]
    assert nomes_adm == ["Guias enviadas", "Destinatários", "Médicos", "Convênios", "Sincronização"], nomes_adm
    assert page.locator("#gv-corpo [data-ex]").count() == 0; ok("Administrador: consulta + cadastros e sincronização, sem envio nem exclusão"); sair(page)
    login(page, "recepcao"); page.wait_for_timeout(500)
    assert page.locator("#nav button").count() == 0 or page.locator("#sem-acesso").is_visible(); ok("Recepção não vê telas de envio (mensagem de perfil sem acesso)")

    # ---------- 4b. Link de acesso por e-mail: definir a senha e entrar ----------
    sair(page)
    page.goto(URL + "#acesso=e2e%3Aquimio%40teste.local&tipo=invite")
    page.locator("#view-senha").wait_for(state="visible"); assert "#acesso" not in page.url, "o código não pode ficar na barra de endereço"
    page.evaluate("document.querySelector('#form-senha').noValidate = true")   # o navegador já barra senha curta; aqui testa a checagem do próprio sistema
    page.fill("#senha-nova", "curta"); page.fill("#senha-nova2", "curta"); page.click("#senha-salvar")
    page.locator("#senha-erro:not([hidden])").wait_for(); assert "8 caracteres" in page.inner_text("#senha-erro")
    page.fill("#senha-nova", "SenhaNova#2027"); page.fill("#senha-nova2", "SenhaNova#2027"); page.click("#senha-salvar")
    page.locator("#view-app").wait_for(state="visible"); sair(page)
    page.fill("#login-email", "quimio@teste.local"); page.fill("#login-senha", "SenhaNova#2027"); page.click("#login-entrar"); page.locator("#view-app").wait_for(state="visible"); sair(page)
    page.goto(URL + "#acesso=e2e%3Ainexistente%40x.com&tipo=invite")
    page.locator("#login-erro:not([hidden])").wait_for(); assert "venceu" in page.inner_text("#login-erro")
    ok("link do e-mail: define a senha (mín. 8), entra com ela e recusa link inválido")

    # ---------- 5. Tema escuro / celular ----------
    login(page, "recepcao"); page.set_viewport_size({"width": 390, "height": 800})
    page.click("#btn-menu"); page.click("#dlg-conta [data-tema-btn]"); page.click("#dlg-conta [data-tema-btn]"); page.click("#conta-fechar"); sair(page)
    login(page, "central"); page.wait_for_timeout(500)
    assert page.evaluate("document.documentElement.scrollWidth <= window.innerWidth + 1"), "rolagem horizontal no celular (Enviar)"
    aba(page, "guias"); page.wait_for_timeout(500)
    assert page.evaluate("document.documentElement.scrollWidth <= window.innerWidth + 1"), "rolagem horizontal no celular (Guias enviadas)"
    page.screenshot(path=str(OUT / "05-celular.png")); ok("layout de celular sem rolagem horizontal")
    nav.close()

srv.terminate()
if problemas:
    print("\nPROBLEMAS:"); [print(" -", p) for p in problemas]; sys.exit(1)
print(f"\nE2E OK ({len(passos)} verificações). Capturas em {OUT}")
