/* Tema claro/escuro: Automático (segue o sistema), Claro ou Escuro. A escolha fica só neste navegador.
   Carregado no <head> para aplicar o tema antes da primeira pintura (sem "piscar"). */
(() => {
  'use strict';
  const CHAVE = 'tema', ORDEM = ['auto', 'claro', 'escuro'];
  const ler = () => { try { const v = localStorage.getItem(CHAVE); return ORDEM.includes(v) ? v : 'auto'; } catch (e) { return 'auto'; } };
  const gravar = (v) => { try { localStorage.setItem(CHAVE, v); } catch (e) { /* navegação privada: vale só nesta sessão */ } };
  const escuroAgora = (t) => t === 'escuro' || (t === 'auto' && window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches);

  function aplicar(t) {
    const raiz = document.documentElement;
    if (t === 'auto') delete raiz.dataset.tema; else raiz.dataset.tema = t;
    const meta = document.querySelector('meta[name="theme-color"]');
    if (meta) meta.setAttribute('content', escuroAgora(t) ? '#0e151d' : '#0d3b66');
    desenharBotoes();
  }
  // O botão mostra a AÇÃO: "Tema escuro" quando está claro e "Tema claro" quando está escuro.
  function desenharBotoes(raiz) {
    const esc = escuroAgora(atual), rot = esc ? 'Tema claro' : 'Tema escuro';
    (raiz || document).querySelectorAll('[data-tema-btn]').forEach((b) => {
      b.innerHTML = (window.ico ? window.ico(esc ? 'sol' : 'lua') : '') + '<span>' + rot + '</span>';
      b.setAttribute('aria-label', `Mudar para ${rot.toLowerCase()}`);
    });
  }
  let atual = ler();
  aplicar(atual);
  document.addEventListener('DOMContentLoaded', () => {
    aplicar(atual);
    // delegação: vale também para botões criados depois (diálogo "Minha conta")
    document.addEventListener('click', (ev) => {
      const b = ev.target.closest && ev.target.closest('[data-tema-btn]'); if (!b) return;
      ev.stopPropagation(); atual = escuroAgora(atual) ? 'claro' : 'escuro'; gravar(atual); aplicar(atual);
    });
    if (window.matchMedia) window.matchMedia('(prefers-color-scheme: dark)').addEventListener('change', () => { if (atual === 'auto') aplicar('auto'); });
  });
  window.__tema = { atual: () => atual, desenhar: desenharBotoes };
})();
