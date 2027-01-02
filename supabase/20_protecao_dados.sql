-- =====================================================================
-- 20 — Proteção dos dados: registro de backups/restaurações, conferência de integridade e alertas de saúde.
-- =====================================================================
create table if not exists public.backup_log (
  id      bigint generated always as identity primary key,
  em      timestamptz not null default now(),
  origem  text not null check (origem in ('backup', 'restauracao')),
  ok      boolean not null,
  bytes   bigint,
  detalhe text
);
alter table public.backup_log enable row level security;
revoke all on public.backup_log from anon, authenticated;

-- chamada pelos workflows do GitHub (conexão direta ao banco); nunca pelo site
create or replace function public._backup_registrar(p_origem text, p_ok boolean, p_bytes bigint default null, p_detalhe text default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  insert into public.backup_log (origem, ok, bytes, detalhe) values (p_origem, p_ok, p_bytes, left(p_detalhe, 500));
  delete from public.backup_log where em < now() - interval '400 days';
end $$;

-- confere as cadeias de hash (movimentações de cada guia e trilha de auditoria)
create or replace function public._integridade() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_guias int; v_movs int; v_quebradas int; v_aud jsonb;
begin
  select count(*) into v_guias from public.guides;
  select count(*) into v_movs from public.guide_movements;
  select count(*) into v_quebradas from public.guides g where not public._verificar_cadeia_guia(g.id);
  v_aud := public._auditoria_conferir();
  return jsonb_build_object('ok', v_quebradas = 0 and coalesce((v_aud ->> 'ok')::boolean, false), 'guias', v_guias, 'movimentacoes', v_movs,
    'cadeias_quebradas', v_quebradas, 'auditoria', v_aud, 'verificado_em', now());
end $$;

create or replace function public.verificar_integridade() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  return public._integridade();
end $$;

-- alertas de saúde para a faixa no topo do sistema (só quem gerencia)
create or replace function public.saude_sistema() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_bk timestamptz; v_rs timestamptz; v_erros int; v_atraso int; v_al jsonb := '[]'::jsonb; v_h numeric;
begin
  perform public._exigir_perfil(array['central_guias', 'admin']);
  select max(em) into v_bk from public.backup_log where origem = 'backup' and ok;
  select max(em) into v_rs from public.backup_log where origem = 'restauracao' and ok;
  select count(*) into v_erros from public.sync_fila where status = 'erro';
  select count(*) into v_atraso from public.sync_fila where status in ('pendente', 'enviando') and criado_em < now() - interval '2 hours';
  v_h := case when v_bk is null then null else round(extract(epoch from now() - v_bk) / 3600, 1) end;
  if v_bk is null then v_al := v_al || jsonb_build_object('nivel', 'erro', 'codigo', 'backup', 'texto', 'Nenhum backup do banco foi registrado. Configure os segredos do backup no GitHub.');
  elsif v_h > 48 then v_al := v_al || jsonb_build_object('nivel', 'erro', 'codigo', 'backup', 'texto', format('O último backup do banco tem mais de %s horas. Verifique a rotina de backup no GitHub.', floor(v_h)));
  end if;
  if v_bk is not null and (v_rs is null or v_rs < now() - interval '40 days') then
    v_al := v_al || jsonb_build_object('nivel', 'aviso', 'codigo', 'restauracao', 'texto', 'O teste de restauração do backup não rodou nos últimos 40 dias.');
  end if;
  if v_erros > 0 then v_al := v_al || jsonb_build_object('nivel', 'erro', 'codigo', 'fila', 'texto', format('%s item(ns) da sincronização com erro (planilha ou e-mail). Veja a aba Sincronização.', v_erros)); end if;
  if v_atraso > 0 then v_al := v_al || jsonb_build_object('nivel', 'aviso', 'codigo', 'fila_atraso', 'texto', format('%s item(ns) da sincronização parado(s) há mais de 2 horas.', v_atraso)); end if;
  return jsonb_build_object('ultimo_backup', v_bk, 'horas_desde_backup', v_h, 'ultima_restauracao', v_rs, 'alertas', v_al);
end $$;

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 20 $$;
insert into public.schema_versao (versao, arquivo) values (20, '20_protecao_dados.sql') on conflict (versao) do nothing;
select public._travar_permissoes();
