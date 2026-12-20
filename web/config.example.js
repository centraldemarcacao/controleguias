/* Configuração PÚBLICA do frontend.
 * No GitHub Pages este arquivo é GERADO no deploy (scripts/build_site.py) a partir das variáveis do repositório.
 * Para testar localmente: copie para config.js e preencha.
 * A chave "anon" é pública por desenho: quem protege os dados são o login e as políticas RLS do banco.
 * NUNCA coloque aqui a chave "service_role".
 */
window.APP_CONFIG = {
  SUPABASE_URL: 'https://SEU-PROJETO.supabase.co',
  SUPABASE_ANON_KEY: 'SUA_CHAVE_ANON_PUBLICA',
  UNIDADE: 'Nome da unidade',
  TIMEZONE: 'America/Fortaleza',
  IDLE_MINUTES: 30                 // usado só se o banco não responder; o valor real vem de "parametros" (inatividade_min)
};
