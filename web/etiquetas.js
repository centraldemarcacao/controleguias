/* Controle de Guias — página de etiquetas. Recebe os dados do sistema (postMessage, mesma origem), monta as folhas e abre a impressão. */
(() => {
  'use strict';
  const $ = (s) => document.querySelector(s);
  const W = 194, H = 267, GAP = 2, MAX_FOLHA = 40;   // área útil em mm (A4 menos margens e cabeçalho)
  let renderizado = false;

  // escolhe colunas/linhas para que todas as etiquetas da folha caibam e fiquem do maior tamanho possível
  function layout(k) {
    let melhor = null;
    for (let c = 1; c <= 5; c += 1) {
      const linhas = Math.ceil(k / c), w = (W - (c - 1) * GAP) / c, h = Math.min((H - (linhas - 1) * GAP) / linhas, 42);
      const nota = Math.min(w / 2.4, h);
      if (!melhor || nota > melhor.nota + 0.01) melhor = { c, linhas, w, h, nota };
    }
    return melhor;
  }
  const el = (tag, cls, txt) => { const e = document.createElement(tag); if (cls) e.className = cls; if (txt != null) e.textContent = txt; return e; };

  function folha(d, itens, n, total) {
    const f = el('section', 'folha'), cab = el('div', 'cab'), esq = el('div'), dir = el('div');
    const para = el('b', null, `Para: ${d.destinatario}`); esq.appendChild(para);
    esq.appendChild(document.createTextNode(`   ·   De: ${d.enviado_por}`));
    dir.textContent = `${d.quando}  ·  ${d.itens.length} guia(s)${total > 1 ? `  ·  folha ${n}/${total}` : ''}`;
    cab.append(esq, dir); f.appendChild(cab);
    const L = layout(itens.length), g = el('div', 'grade');
    g.style.setProperty('--cols', String(L.c)); g.style.setProperty('--h', L.h.toFixed(1) + 'mm');
    g.style.setProperty('--fn', Math.max(9, Math.min(20, L.h * 2.835 * 0.2)).toFixed(1) + 'pt');
    g.style.setProperty('--fs', Math.max(7, Math.min(11, L.h * 2.835 * 0.1)).toFixed(1) + 'pt');
    itens.forEach((i) => {
      const e = el('div', 'etq');
      e.append(el('div', 'nome', i.paciente), el('div', 'conv', `Convênio: ${i.convenio}`));
      const rod = el('div', 'rod'); rod.append(el('span', null, `Para: ${d.destinatario}`), el('span', null, `De: ${d.enviado_por}`), el('span', 'num', i.numero || ''));
      e.appendChild(rod); g.appendChild(e);
    });
    f.appendChild(g); return f;
  }

  function render(d) {
    if (renderizado || !d || !Array.isArray(d.itens) || !d.itens.length) return;
    renderizado = true;
    const folhas = $('#folhas'); folhas.textContent = '';
    const total = Math.ceil(d.itens.length / MAX_FOLHA);
    for (let n = 0; n < total; n += 1) folhas.appendChild(folha(d, d.itens.slice(n * MAX_FOLHA, (n + 1) * MAX_FOLHA), n + 1, total));
    $('#status').textContent = `${d.itens.length} etiqueta(s) para ${d.destinatario}, em ${total} folha(s) A4. Se a impressão não abrir, clique em Imprimir.`;
    $('#imprimir').disabled = false;
    document.title = `Etiquetas — ${d.destinatario}`;
    setTimeout(() => window.print(), 400);
  }

  window.addEventListener('message', (ev) => {
    if (ev.origin !== window.location.origin || ev.source !== window.opener) return;
    if (ev.data && ev.data.tipo === 'etiquetas') render(ev.data);
  });
  $('#imprimir').addEventListener('click', () => window.print());
  $('#fechar').addEventListener('click', () => window.close());
  if (window.opener) {
    window.opener.postMessage({ tipo: 'pronto' }, window.location.origin);
    setTimeout(() => { if (!renderizado) $('#status').textContent = 'Não recebi os dados. Feche esta aba e use "Reimprimir etiquetas" no sistema.'; }, 20000);
  } else {
    $('#status').textContent = 'Abra esta página pelo sistema (botão Enviar ou "Reimprimir etiquetas").';
  }
})();
