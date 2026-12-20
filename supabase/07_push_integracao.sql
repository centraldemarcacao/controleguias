-- =====================================================================
-- 07 · AVISOS NO APARELHO (Web Push) E INTEGRAÇÃO POR E-MAIL
-- Rode DEPOIS de 06. Idempotente. Nenhum aviso leva dado do paciente.
--
-- PUSH: ative uma vez (SQL Editor):  select public.admin_preparar_push('https://<projeto>.supabase.co/functions/v1/enviar-push');
--       (publique antes a Edge Function: supabase functions deploy enviar-push --no-verify-jwt)
-- E-MAIL: select public.admin_definir_segredo_integracao('<segredo longo>'); e use o mesmo valor no secret
--       INTEGRACAO_SEGREDO do GitHub. A integração só consegue rodar a rotina de alertas e ler/marcar a fila.
-- =====================================================================
create table if not exists public.push_config (
  id            int primary key default 1 check (id = 1),
  url           text not null check (url ~ '^https://'),
  segredo       text not null check (length(segredo) >= 24),
  vapid_publica text check (vapid_publica is null or length(vapid_publica) between 80 and 100),
  vapid_privada text check (vapid_privada is null or length(vapid_privada) between 40 and 50),
  ativo         boolean not null default false,
  atualizado_em timestamptz not null default now()
);
create table if not exists public.push_inscricoes (
  id        bigint generated always as identity primary key,
  user_id   uuid not null references auth.users(id) on delete cascade,
  endpoint  text not null unique check (endpoint ~ '^https://' and length(endpoint) <= 700),
  p256dh    text not null check (length(p256dh) between 60 and 120),
  auth      text not null check (length(auth) between 16 and 40),
  agente    text check (length(agente) <= 160),
  criado_em timestamptz not null default now()
);
create table if not exists public.integracao_config (
  id           int primary key default 1 check (id = 1),
  segredo_hash text not null,
  atualizado_em timestamptz not null default now()
);
alter table public.push_config enable row level security;
alter table public.push_inscricoes enable row level security;
alter table public.integracao_config enable row level security;
revoke all on public.push_config, public.push_inscricoes, public.integracao_config from anon, authenticated;

-- ---- Web Push -------------------------------------------------------
create or replace function public.push_chave_publica() returns text
language sql stable security definer set search_path = public as $$
  select vapid_publica from public.push_config where ativo and public._uid() is not null $$;

create or replace function public.push_registrar(p_endpoint text, p_p256dh text, p_auth text, p_agente text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil();
begin
  if not exists (select 1 from public.push_config where ativo) then raise exception 'Os avisos no aparelho ainda não foram ativados pelo administrador.'; end if;
  if p_endpoint is null or p_endpoint !~ '^https://' or length(p_endpoint) > 700 then raise exception 'Aparelho inválido para receber avisos.'; end if;
  insert into public.push_inscricoes (user_id, endpoint, p256dh, auth, agente) values (a.user_id, p_endpoint, p_p256dh, p_auth, left(p_agente, 160))
  on conflict (endpoint) do update set user_id = excluded.user_id, p256dh = excluded.p256dh, auth = excluded.auth, agente = excluded.agente, criado_em = now();
  delete from public.push_inscricoes where user_id = a.user_id and id not in
    (select id from public.push_inscricoes where user_id = a.user_id order by criado_em desc, id desc limit 5);
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.push_remover(p_endpoint text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil();
begin
  delete from public.push_inscricoes where user_id = a.user_id and endpoint = p_endpoint;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public._enviar_push(p_emails text[], p_titulo text, p_corpo text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare c public.push_config%rowtype; v_subs jsonb;
begin
  select * into c from public.push_config where id = 1 and ativo;
  if not found or p_emails is null then return; end if;
  select jsonb_agg(jsonb_build_object('endpoint', i.endpoint, 'keys', jsonb_build_object('p256dh', i.p256dh, 'auth', i.auth))) into v_subs
    from public.push_inscricoes i join public.perfis p on p.user_id = i.user_id
   where p.ativo and lower(p.email) = any (select lower(e) from unnest(p_emails) e);
  if v_subs is null then return; end if;
  execute 'select net.http_post(url := $1, body := $2, headers := $3)' using c.url,
    jsonb_build_object('subs', v_subs, 'payload', jsonb_build_object('title', left(p_titulo, 120), 'body', left(p_corpo, 200), 'url', './')),
    jsonb_build_object('x-push-secret', c.segredo, 'content-type', 'application/json');
exception when others then null;   -- aviso é conveniência: nunca derruba a rotina
end $$;

create or replace function public.push_config_servico() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('segredo', c.segredo, 'vapid_publica', c.vapid_publica, 'vapid_privada', c.vapid_privada,
                            'assunto', 'mailto:' || coalesce((select p.email from public.perfis p where p.papel = 'admin' and p.ativo and p.email is not null limit 1), 'avisos@example.org'))
    from public.push_config c where c.id = 1 $$;

create or replace function public.push_salvar_chaves(p_publica text, p_privada text) returns text
language plpgsql security definer set search_path = public as $$
begin
  if coalesce(length(p_publica), 0) not between 80 and 100 or coalesce(length(p_privada), 0) not between 40 and 50 then raise exception 'Chaves VAPID inválidas.'; end if;
  update public.push_config set vapid_publica = p_publica, vapid_privada = p_privada, ativo = true, atualizado_em = now() where id = 1 and vapid_privada is null;
  if not found then return 'IGNORADO: as chaves já existem.'; end if;
  perform public._auditar(null, 'Sistema', 'PUSH_CHAVES_GERADAS', null, '{}'::jsonb);
  return 'OK';
end $$;

create or replace function public.admin_preparar_push(p_url text) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare v_segredo text := encode(gen_random_bytes(24), 'hex'); v_insc int;
begin
  if p_url is null or p_url !~ '^https://[^ ]+/functions/v1/[a-z0-9_-]+$' then
    return 'ERRO: informe o endereço da função, ex.: https://xxxx.supabase.co/functions/v1/enviar-push';
  end if;
  if not exists (select 1 from pg_extension where extname = 'pg_net') then return 'ERRO: ative a extensão pg_net (Database > Extensions) e rode de novo.'; end if;
  insert into public.push_config (id, url, segredo, vapid_publica, vapid_privada, ativo, atualizado_em) values (1, p_url, v_segredo, null, null, false, now())
  on conflict (id) do update set url = excluded.url, segredo = excluded.segredo, vapid_publica = null, vapid_privada = null, ativo = false, atualizado_em = now();
  delete from public.push_inscricoes; get diagnostics v_insc = row_count;
  perform public._auditar(null, 'Sistema', 'PUSH_PREPARADO', null, jsonb_build_object('url', p_url, 'inscricoes_removidas', v_insc));
  execute 'select net.http_post(url := $1, body := $2, headers := $3)' using p_url, jsonb_build_object('acao', 'gerar_chaves'),
    jsonb_build_object('x-push-secret', v_segredo, 'content-type', 'application/json');
  return 'OK: pedido enviado. Confira em alguns segundos: select ativo, vapid_publica is not null from public.push_config;';
end $$;

-- ---- Integração por e-mail (GitHub Actions / SMTP) ------------------
create or replace function public.admin_definir_segredo_integracao(p_segredo text) returns text
language plpgsql security definer set search_path = public, extensions as $$
begin
  if p_segredo is null or length(p_segredo) < 24 then raise exception 'O segredo deve ter pelo menos 24 caracteres.'; end if;
  insert into public.integracao_config (id, segredo_hash) values (1, crypt(p_segredo, gen_salt('bf', 8)))
  on conflict (id) do update set segredo_hash = excluded.segredo_hash, atualizado_em = now();
  perform public._auditar(null, 'admin (SQL Editor)', 'INTEGRACAO_SEGREDO_DEFINIDO', null, '{}'::jsonb);
  return 'OK';
end $$;

create or replace function public._segredo_ok(p_segredo text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare v text;
begin
  select segredo_hash into v from public.integracao_config where id = 1;
  if v is null or p_segredo is null or v <> crypt(p_segredo, v) then
    perform pg_sleep(1);
    raise exception 'Segredo da integração inválido.' using errcode = '28000';
  end if;
end $$;

create or replace function public.integracao_verificar(p_segredo text) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform public._segredo_ok(p_segredo);
  return public._rotina_guias();
end $$;

-- fila de e-mails: alertas "atenção/crítico" abertos ainda não enviados (3 tentativas); destinatários = setor responsável + gestores
create or replace function public.integracao_fila(p_segredo text, p_limite int default 30) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform public._segredo_ok(p_segredo);
  update public.guide_alerts set email_status = 'nao_aplica' where email_status = 'pendente' and (resolved_at is not null or severity = 'info');
  return coalesce((select jsonb_agg(x) from (
    select a.id, case a.severity when 'critico' then '[CRÍTICO] ' else '' end || 'Controle de Guias: ' ||
             case a.kind when 'transito_parado' then 'guia em trânsito sem recebimento' when 'sla_estourado' then 'guia parada acima do prazo'
               when 'sessao_sem_baixa' then 'sessão sem baixa' when 'saldo_zerado' then 'saldo de sessões zerado' when 'guia_vencida' then 'guia vencida'
               when 'validade_proxima' then 'guia perto de vencer' when 'parada_longa' then 'guia parada fora da Central'
               when 'extraviada_suspeita' then 'guia extraviada (suspeita)' when 'fim_turno_sem_retorno' then 'guia sem retorno no fim do turno'
               when 'ciclo_parado' then 'ciclo de quimioterapia sem sessão' when 'pendencia_manual' then 'pendência informada' else 'pendência' end as assunto,
           a.message || E'\n\nAbra o Controle de Guias para tratar. Este aviso não contém dados do paciente.' as corpo,
           (select coalesce(array_agg(distinct p.email), '{}') from public.perfis p
             where p.ativo and p.email is not null and (p.sector_id = a.sector_id or p.papel = 'gestor')) as destinatarios
      from public.guide_alerts a
     where a.email_status in ('pendente', 'erro') and a.email_tentativas < 3 and a.resolved_at is null and a.severity in ('atencao', 'critico')
     order by a.id limit greatest(1, least(coalesce(p_limite, 30), 100))) x
    where cardinality(x.destinatarios) > 0), '[]'::jsonb);
end $$;

create or replace function public.integracao_marcar(p_segredo text, p_id bigint, p_ok boolean, p_erro text default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform public._segredo_ok(p_segredo);
  update public.guide_alerts set email_status = case when p_ok then 'enviado' else 'erro' end, email_tentativas = email_tentativas + case when p_ok then 0 else 1 end,
         email_erro = case when p_ok then null else left(p_erro, 200) end where id = p_id;
end $$;

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 7 $$;
insert into public.schema_versao (versao, arquivo) values (7, '07_push_integracao.sql') on conflict (versao) do nothing;
select public._travar_permissoes();
