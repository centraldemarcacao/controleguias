/* Controle de Guias — abas Convênios, Sincronização e Acessos. Usa o núcleo exposto em window.CG (app.js). */
(() => {
  'use strict';
  const { $, esc, rpc, acao, toast, fmtDH, PAPEL, pill, abrirAcao, estado: E, registrarAba } = window.CG;
  
  /* ================= ABA Convênios ================= */
  const convenios = (() => {
    const raiz = () => $('#aba-convenios');
    const pode = () => ['central_guias', 'admin'].includes(E.perfil.papel);
    async function carregar() {
      const el = raiz();
      if (!el.innerHTML) el.innerHTML = '<div class="card"><div class="esqueleto" aria-busy="true"></div></div>';
      try {
        const l = await window.CG.convenios(true);
        el.innerHTML = `<div class="card"><div class="linha"><h2 class="fixo" data-ico="tabela">Convênios</h2>${pode() ? '<button class="btn fixo" id="cv-novo" data-ico="mais">Novo convênio</button>' : ''}</div>
          <p class="dica">Os convênios ativos aparecem no cadastro da guia e nos filtros. Convênio com guias vinculadas não pode ser excluído: desative-o.</p>
          ${l.length ? `<div class="tabela-wrap"><table><thead><tr><th>Convênio</th><th>Situação</th><th>Guias</th><th></th></tr></thead><tbody>${l.map((c) => `<tr><td><b>${esc(c.nome)}</b></td><td>${c.ativo ? pill('ativo', 'ok') : pill('desativado', 'av')}</td><td>${c.em_uso}</td>
            <td class="acoes-linha">${pode() ? `<button class="btn mini sec" data-ed="${c.id}" data-ico="editar">Editar</button><button class="btn mini sec" data-at="${c.id}">${c.ativo ? 'Desativar' : 'Ativar'}</button><button class="btn mini sec perigo-txt" data-ex="${c.id}" data-ico="lixeira">Excluir</button>` : ''}</td></tr>`).join('')}</tbody></table></div>`
            : '<div class="vazio"><span data-ico="tabela"></span><p>Nenhum convênio cadastrado.</p></div>'}</div>`;
        const por = (id) => l.find((c) => c.id === Number(id));
        const nov = $('#cv-novo'); if (nov) nov.onclick = () => formulario(null);
        el.onclick = async (ev) => {
          const b = ev.target.closest('button'); if (!b) return;
          try {
            if (b.dataset.ed) formulario(por(b.dataset.ed));
            else if (b.dataset.at) { const c = por(b.dataset.at); await acao('convenio_salvar', { p_id: c.id, p_nome: c.nome, p_ativo: !c.ativo }); toast(c.ativo ? 'Convênio desativado.' : 'Convênio ativado.'); await carregar(); }
            else if (b.dataset.ex) { const c = por(b.dataset.ex); if (confirm(`Excluir o convênio "${c.nome}"? Esta ação não pode ser desfeita.`)) { await acao('convenio_excluir', { p_id: c.id }); toast('Convênio excluído.'); await carregar(); } }
          } catch (e) { toast(e.message, true); }
        };
      } catch (e) { el.innerHTML = `<div class="card"><p class="msg er">${esc(e.message)}</p></div>`; }
    }
    function formulario(c) {
      abrirAcao({ titulo: c ? 'Editar convênio' : 'Novo convênio', resumo: '', pin: null, rotuloOk: 'Salvar',
        campos: [{ id: 'nome', rotulo: 'Nome do convênio', tipo: 'texto', obrigatorio: true, valor: c ? c.nome : '' }],
        enviar: async ({ vals }) => { await acao('convenio_salvar', { p_id: c ? c.id : null, p_nome: vals.nome, p_ativo: c ? c.ativo : true }); return c ? 'Convênio atualizado.' : 'Convênio criado.'; },
        depois: carregar });
    }
    return { carregar };
  })();


  /* ================= ABA Sincronização (planilha Google e e-mail) ================= */
  const TIPO_SYNC = { planilha_criar: 'Planilha — incluir guia', planilha_excluir: 'Planilha — remover guia', email_remessa: 'E-mail ao destinatário' };
  const ST_SYNC = { pendente: ['aguardando', 'av'], enviando: ['enviando', 'av'], enviado: ['enviado', 'ok'], erro: ['erro', 'er'], cancelado: ['cancelado', ''] };
  const sync = (() => {
    const raiz = () => $('#aba-sync');
    async function carregar() {
      const el = raiz();
      if (!el.innerHTML) el.innerHTML = '<div class="card"><div class="esqueleto" aria-busy="true"></div></div>';
      try {
        const st = await rpc('sync_status', { p_limite: 40 });
        el.innerHTML = `<div class="card"><div class="linha"><h2 class="fixo" data-ico="nuvem">Sincronização com a planilha e o e-mail</h2>
          <button class="btn fixo" id="sy-agora" data-ico="gerar">Sincronizar agora</button>${st.com_erro ? '<button class="btn sec fixo" id="sy-reproc" data-ico="gerar">Reprocessar os com erro</button>' : ''}</div>
          <p class="msg ${st.com_erro ? 'er' : st.pendentes ? 'av' : 'ok'}">${st.com_erro ? `<b>${st.com_erro}</b> envio(s) com erro.` : st.pendentes ? `<b>${st.pendentes}</b> envio(s) aguardando.` : 'Tudo sincronizado.'}</p>
          ${st.itens.length ? `<div class="tabela-wrap"><table><thead><tr><th>Quando</th><th>Guia</th><th>O que</th><th>Situação</th><th></th></tr></thead><tbody>${st.itens.map((i) => { const [t, c] = ST_SYNC[i.status];
            return `<tr class="${i.status === 'erro' ? 'linha-er' : ''}"><td>${fmtDH(i.atualizado_em)}</td><td>${i.remessa_id ? `Remessa ${i.remessa_id}<br><small>${esc(i.destinatario || '')}</small>` : esc(i.guide_number || '(excluída)')}</td><td>${esc(TIPO_SYNC[i.tipo])}</td><td>${pill(t, c)}${i.erro ? `<br><small>${esc(i.erro)}</small>` : ''}</td>
            <td>${i.status === 'erro' ? `<button class="btn mini sec" data-rp="${i.id}">Reprocessar</button>` : ''}</td></tr>`; }).join('')}</tbody></table></div>` : '<div class="vazio"><span data-ico="nuvem"></span><p>Nenhum envio ainda. Envie guias para ver a sincronização aqui.</p></div>'}</div>`;
        el.insertAdjacentHTML('beforeend', `<div class="card"><h2 data-ico="escudo">Proteção dos dados</h2><p class="dica" id="sy-bk">Carregando…</p>
          <div class="linha"><button class="btn sec fixo" id="sy-integ" data-ico="escudo">Conferir integridade dos dados</button></div><p class="msg" id="sy-integ-res" hidden></p></div>`);
        rpc('saude_sistema').then((h) => { $('#sy-bk').textContent = h.ultimo_backup ? `Último backup do banco: ${fmtDH(h.ultimo_backup)}.${h.ultima_restauracao ? ` Último teste de restauração: ${fmtDH(h.ultima_restauracao)}.` : ' Teste de restauração ainda não registrado.'}` : 'Nenhum backup registrado ainda. Configure os segredos do backup no GitHub.'; if (window.CG.atualizarSaude) window.CG.atualizarSaude(); }).catch(() => { $('#sy-bk').textContent = ''; });
        $('#sy-integ').onclick = async (ev) => {
          const b = ev.currentTarget, r = $('#sy-integ-res'); b.disabled = true; r.hidden = true;
          try { const x = await rpc('verificar_integridade'); r.className = `msg ${x.ok ? 'ok' : 'er'}`; r.textContent = x.ok ? `Tudo certo: ${x.guias} guia(s), ${x.movimentacoes} movimentação(ões) e ${x.auditoria.registros} registro(s) de auditoria conferidos, sem nenhuma alteração indevida.` : `ATENÇÃO: foram encontradas alterações indevidas (${x.cadeias_quebradas} guia(s) com histórico alterado${x.auditoria.ok ? '' : ' e auditoria inconsistente'}). Restaure o backup e procure o suporte.`; r.hidden = false; }
          catch (e) { toast(e.message, true); }
          b.disabled = false;
        };
        const rodar = async (b, f) => { b.disabled = true; try { await f(); } catch (e) { toast(e.message, true); } await carregar(); };
        $('#sy-agora').onclick = (ev) => rodar(ev.currentTarget, async () => { const r = await window.CG.sincronizar(); toast(r.texto, !r.ok); });
        const rp = $('#sy-reproc'); if (rp) rp.onclick = (ev) => rodar(ev.currentTarget, async () => { await acao('sync_reprocessar', {}); const r = await window.CG.sincronizar(); toast(r.texto, !r.ok); });
        el.onclick = (ev) => { const b = ev.target.closest('[data-rp]'); if (b) rodar(b, async () => { await acao('sync_reprocessar', { p_id: Number(b.dataset.rp) }); const r = await window.CG.sincronizar(); toast(r.texto, !r.ok); }); };
      } catch (e) { el.innerHTML = `<div class="card"><p class="msg er">${esc(e.message)}</p></div>`; }
    }
    return { carregar };
  })();


  /* ================= ABA Acessos (somente o proprietário) ================= */
  const acessos = (() => {
    const raiz = () => $('#aba-acessos');
    let souDono = false;
    const PAPEIS_BASE = [['central_guias', 'Controle de Guias — envia, exclui e gerencia tudo'], ['admin', 'Administrador — consulta e gerencia cadastros e sincronização'], ['gestor', 'Gestor — somente consulta']];
    const PAPEIS = () => (souDono ? [...PAPEIS_BASE, ['proprietario', 'Proprietário — acesso total, igual ao meu (inclui gerenciar acessos)']] : PAPEIS_BASE);
    async function carregar() {
      const el = raiz();
      if (!el.innerHTML) el.innerHTML = '<div class="card"><div class="esqueleto" aria-busy="true"></div></div>';
      try {
        const l = await rpc('acessos_listar');
        souDono = l.some((p) => p.dono_original && String(p.email).toLowerCase() === String(E.perfil.email || '').toLowerCase());
        el.innerHTML = `<div class="card"><div class="linha"><h2 class="fixo" data-ico="usuariomais">Acessos ao sistema</h2><button class="btn fixo" id="ac-novo" data-ico="mais">Liberar novo acesso</button></div>
          <p class="dica">Só os proprietários veem esta tela. Para liberar: o sistema envia o convite por e-mail, a pessoa define a senha pelo link e, no primeiro acesso, troca o PIN inicial que você informou. Para quem esqueceu a senha ou perdeu o link, use "Reenviar link".</p>
          <ul class="dica lista-perfis"><li><b>Controle de Guias</b>: envia guias, imprime etiquetas, exclui guias e gerencia destinatários, convênios e sincronização.</li><li><b>Administrador</b>: consulta as guias e gerencia destinatários, convênios e sincronização; não envia nem exclui guias.</li><li><b>Gestor</b>: somente consulta e exporta as guias enviadas.</li><li><b>Proprietário</b>: igual ao Controle de Guias, mais gerenciar os acessos. Só o proprietário original concede ou retira.</li></ul>
          <div class="tabela-wrap"><table><thead><tr><th>Nome</th><th>E-mail</th><th>Perfil</th><th>Situação</th><th></th></tr></thead><tbody>${l.map((p) => `<tr><td><b>${esc(p.nome)}</b></td><td>${esc(p.email)}</td><td>${esc(PAPEL[p.papel] || p.papel)}${p.dono_original ? ' · <b>Proprietário original</b>' : p.proprietario ? ' · <b>Proprietário</b>' : ''}</td>
            <td>${p.ativo ? pill('ativo', 'ok') : pill('desativado', 'av')}</td><td class="acoes-linha">${String(p.email).toLowerCase() === String(E.perfil.email || '').toLowerCase() ? '<small>você</small>' : (p.dono_original ? '' : `<button class="btn mini sec" data-at="${esc(p.email)}" data-v="${p.ativo ? 0 : 1}">${p.ativo ? 'Desativar' : 'Reativar'}</button>`) + (souDono && !p.dono_original && p.ativo && p.papel === 'central_guias' ? ` <button class="btn mini sec" data-pr="${esc(p.email)}" data-v="${p.proprietario ? 0 : 1}">${p.proprietario ? 'Retirar proprietário' : 'Tornar proprietário'}</button>` : '')}${p.ativo ? ` <button class="btn mini sec" data-rl="${esc(p.email)}" data-nome="${esc(p.nome)}" data-papel="${esc(p.papel)}">Reenviar link</button>` : ''}</td></tr>`).join('')}</tbody></table></div></div>`;
        $('#ac-novo').onclick = formulario;
        el.onclick = async (ev) => { const rl = ev.target.closest('[data-rl]');
          if (rl) { if (!confirm(`Enviar um novo link de acesso para ${rl.dataset.rl}?`)) return; rl.disabled = true;
            try { await window.CG.fn('guia-sync', { acao: 'convidar', email: rl.dataset.rl, nome: rl.dataset.nome, papel: rl.dataset.papel }); toast('Link enviado por e-mail.'); } catch (e) { toast(e.message, true); } finally { rl.disabled = false; } return; }
          const pr = ev.target.closest('[data-pr]');
          if (pr) { const dar = pr.dataset.v === '1'; if (!confirm(dar ? `Dar a ${pr.dataset.pr} o mesmo acesso que o seu (inclui gerenciar acessos)?` : `Retirar o acesso de proprietário de ${pr.dataset.pr}?`)) return;
            try { await acao('acesso_proprietario', { p_email: pr.dataset.pr, p_sim: dar }); toast('Acesso atualizado.'); await carregar(); } catch (e) { toast(e.message, true); } return; }
          const b = ev.target.closest('[data-at]'); if (!b) return;
          if (b.dataset.v === '0' && !confirm(`Desativar o acesso de ${b.dataset.at}?`)) return;
          try { await acao('acesso_ativar', { p_email: b.dataset.at, p_ativo: b.dataset.v === '1' }); toast('Acesso atualizado.'); await carregar(); } catch (e) { toast(e.message, true); } };
      } catch (e) { el.innerHTML = `<div class="card"><p class="msg er">${esc(e.message)}</p></div>`; }
    }
    function formulario() {
      abrirAcao({ titulo: 'Liberar novo acesso', resumo: 'O e-mail de convite sai pelo sistema, com os dados de acesso e o link para a pessoa definir a senha. Se ela já tem login, escolha "Não" e só preencha o perfil. O PIN inicial você informa pessoalmente.', pin: null, rotuloOk: 'Salvar',
        campos: [{ id: 'email', rotulo: 'E-mail', tipo: 'texto', obrigatorio: true }, { id: 'nome', rotulo: 'Nome', tipo: 'texto', nomePessoa: true, obrigatorio: true },
          { id: 'papel', rotulo: 'Perfil de acesso', tipo: 'select', opcoes: PAPEIS(), obrigatorio: true },
          { id: 'convite', rotulo: 'Enviar convite por e-mail agora?', tipo: 'select', opcoes: [['sim', 'Sim, enviar convite'], ['nao', 'Não, a pessoa já tem login']], obrigatorio: true },
          { id: 'pin', rotulo: 'PIN inicial (4 dígitos; a pessoa troca no primeiro acesso)', tipo: 'texto', obrigatorio: true }],
        enviar: async ({ vals }) => {
          const email = vals.email.toLowerCase(), prop = vals.papel === 'proprietario', papel = prop ? 'central_guias' : vals.papel;
          if (vals.convite === 'sim') await window.CG.fn('guia-sync', { acao: 'convidar', email, nome: vals.nome, papel });
          try { await acao('acesso_salvar', { p_email: email, p_nome: vals.nome, p_papel: papel, p_setor: null, p_pin: vals.pin }); if (prop) await acao('acesso_proprietario', { p_email: email, p_sim: true }); }
          catch (e) { if (vals.convite === 'sim') return 'Convite enviado. Quando a pessoa definir a senha, volte aqui e salve o perfil (convite = "Não")' + (prop ? ', depois use "Tornar proprietário".' : '.'); throw e; }
          return vals.convite === 'sim' ? 'Convite enviado e perfil cadastrado.' : 'Perfil cadastrado.';
        }, depois: carregar });
    }
    return { carregar };
  })();
  registrarAba('convenios', 'Convênios', 'tabela', ['central_guias', 'admin'], convenios);
  registrarAba('sync', 'Sincronização', 'nuvem', ['central_guias', 'admin'], sync);
  registrarAba('acessos', 'Acessos', 'usuariomais', window.CG.TODOS, acessos);
})();
