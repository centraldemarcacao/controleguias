/* Controle de Guias — service worker mínimo (sem cache e sem avisos: nenhum dado de paciente fica no aparelho). */
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', (ev) => ev.waitUntil(self.clients.claim()));
