-- Testes de regra de negócio e segurança (RLS, custódia, imutabilidade). Rodam sob o papel `authenticated`, como no Supabase.
\set ON_ERROR_STOP on
\set QUIET on
create schema if not exists t;

create or replace function t.como(p_email text, p_sql text, p_aal text default 'aal1') returns text language plpgsql as $$
declare v_res text; v_uid uuid;
begin
  select id into v_uid from auth.users where email = p_email;
  perform set_config('request.jwt.claim.sub', coalesce(v_uid::text, ''), true);
  perform set_config('request.jwt.claims', json_build_object('sub', v_uid, 'aal', p_aal)::text, true);
  execute 'set local role ' || case when p_email = 'anon' then 'anon' else 'authenticated' end;
  begin execute p_sql into v_res; exception when others then v_res := 'ERRO: ' || sqlerrm; end;
  reset role;
  return v_res;
end $$;
create or replace function t.afirma(p_nome text, p_ok boolean, p_detalhe text default '') returns void language plpgsql as $$
begin
  if p_ok then raise notice 'ok   - %', p_nome; else raise exception 'FALHOU - %  [%]', p_nome, p_detalhe; end if;
end $$;
-- chama uma RPC e devolve jsonb (levanta se vier erro)
create or replace function t.j(p_email text, p_call text) returns jsonb language plpgsql as $$
declare r text := t.como(p_email, 'select (' || p_call || ')::text');
begin
  if r like 'ERRO:%' then raise exception 'chamada falhou (% / %): %', p_email, p_call, r; end if;
  return r::jsonb;
end $$;
create or replace function t.e(p_email text, p_call text) returns text language sql as $$ select t.como(p_email, 'select (' || p_call || ')::text') $$;

insert into auth.users (email) values ('central@x'), ('fat@x'), ('recep@x'), ('recep2@x'), ('quimio@x'), ('quimio2@x'), ('gestor@x'), ('admin@x'), ('semperfil@x');
select public.admin_cadastrar_perfil('central@x', 'Carla Central', 'central_guias', 'CENTRAL', '1111');
select public.admin_cadastrar_perfil('fat@x', 'Fábio Faturamento', 'central_guias', 'FATURAMENTO', '1212');
select public.admin_cadastrar_perfil('recep@x', 'Rita Recepção', 'recepcao', 'RECEPCAO', '2222');
select public.admin_cadastrar_perfil('recep2@x', 'Rosa Recepção', 'recepcao', 'RECEPCAO', '2323');
select public.admin_cadastrar_perfil('quimio@x', 'Quirino Quimio', 'quimio', 'QUIMIO', '3333');
select public.admin_cadastrar_perfil('quimio2@x', 'Quitéria Quimio', 'quimio', 'QUIMIO', '3434');
select public.admin_cadastrar_perfil('gestor@x', 'Gil Gestor', 'gestor', null, '5555');
select public.admin_cadastrar_perfil('admin@x', 'Ada Admin', 'admin', null, '6666');

do $$
declare j jsonb; r text;
begin
  -- ============ 1. convênios ============
  declare v_conv bigint; v_conv2 bigint;
  begin
    j := t.j('central@x', 'public.convenios_listar(true)');
    perform t.afirma('SUS e Particular já vêm cadastrados', j::text like '%"SUS"%' and j::text like '%"Particular"%', j::text);
    j := t.j('central@x', $q$public.convenio_salvar(null, 'Unimed Teste')$q$);
    v_conv := (j -> 'convenio' ->> 'id')::bigint;
    perform t.afirma('cria convênio', (j ->> 'ok') = 'true', j::text);
    r := t.e('central@x', $q$public.convenio_salvar(null, 'unimed  teste')$q$);
    perform t.afirma('convênio duplicado (sem acento/caixa) é recusado', r like 'ERRO:%Já existe%', r);
    r := t.e('recep@x', $q$public.convenio_salvar(null, 'Outro')$q$);
    perform t.afirma('recepção não gerencia convênios', r like 'ERRO:%Seu perfil%', r);
    j := t.j('central@x', format('public.convenio_salvar(%s, ''Unimed Nacional'', true)', v_conv));
    perform t.afirma('edita convênio', (j -> 'convenio' ->> 'nome') = 'Unimed Nacional', j::text);
    j := t.j('central@x', $q$public.convenio_salvar(null, 'Convênio Vazio')$q$);
    v_conv2 := (j -> 'convenio' ->> 'id')::bigint;
    j := t.j('central@x', format('public.convenio_salvar(%s, ''Convênio Vazio'', false)', v_conv2));
    r := t.e('central@x', 'public.remessa_enviar(1, ''[]''::jsonb)');
    j := t.j('central@x', format('public.convenio_excluir(%s)', v_conv2));
    perform t.afirma('convênio sem uso é excluído', (j ->> 'ok') = 'true', j::text);
    r := t.e('central@x', 'public.convenio_excluir(1)');
    perform t.afirma('convênio padrão não é excluído', r like 'ERRO:%padrão%', r);
  end;

  -- ============ 2. LGPD e esquema enxuto ============
  perform t.afirma('tabelas legadas removidas', not exists (select 1 from pg_tables where schemaname = 'public'
    and tablename in ('forms_lotes', 'forms_lote_itens', 'guide_alerts', 'turno_fechamentos', 'push_config', 'push_inscricoes', 'integracao_config', 'guide_signatures')));
  perform t.afirma('funções legadas removidas', not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public'
    and p.proname in ('guia_registrar', 'guia_criar', 'guia_despachar', 'guia_receber', 'guias_custodia', 'guia_importar', 'alertas_listar', 'turno_fechar', 'painel_resumo', '_forms_ingerir_lote', 'push_registrar')));
  perform t.afirma('nenhum job de e-mail por setor', not exists (select 1 from public.sync_fila where tipo::text = 'email_criar'));
  r := t.e('central@x', 'public.guia_despachar(1, ''RECEPCAO'')');
  perform t.afirma('RPC de custódia não existe mais', r like 'ERRO:%' and r like '%does not exist%', r);
  perform t.afirma('parâmetros do Forms removidos', not exists (select 1 from public.parametros where chave like 'forms_%'));
  perform t.afirma('url do sistema preenchida', (select valor from public.parametros where chave = 'url_sistema') like 'https://%');
  perform t.afirma('anon não lê guias', not has_table_privilege('anon', 'public.guides', 'select'));
  perform t.afirma('cliente não escreve direto', not has_table_privilege('authenticated', 'public.guides', 'update') and not has_table_privilege('authenticated', 'public.guide_movements', 'insert'));

  -- ============ 3. remessas, sincronização, exclusão e acessos ============
  declare v_dest bigint; v_sus bigint; v_part bigint; v_rem bigint; v_conv2 bigint; v_gid bigint; v_res jsonb; v_msg2 text;
  begin
    select id into v_sus from public.convenios where nome_norm = 'sus';
    select id into v_part from public.convenios where nome_norm = 'particular';
    select id into v_conv2 from public.convenios where nome_norm = 'unimed nacional';
    update public.sync_fila set status = 'cancelado' where status in ('pendente', 'enviando', 'erro');
    r := t.e('recep@x', $q$public.destinatario_salvar(null, 'Thalita', 'thalita@exemplo.org')$q$);
    perform t.afirma('recepção não cadastra destinatário', r like 'ERRO:%Seu perfil%', r);
    r := t.e('central@x', $q$public.destinatario_salvar(null, 'Thalita', 'sem-arroba')$q$);
    perform t.afirma('e-mail inválido é recusado', r like 'ERRO:%e-mail válido%', r);
    j := t.j('central@x', $q$public.destinatario_salvar(null, 'Thalita Lima', 'Thalita@Exemplo.org')$q$);
    v_dest := (j -> 'destinatario' ->> 'id')::bigint;
    perform t.afirma('cria destinatário (e-mail normalizado)', (j ->> 'ok') = 'true' and (j -> 'destinatario' ->> 'email') = 'thalita@exemplo.org', j::text);
    r := t.e('central@x', $q$public.destinatario_salvar(null, 'thalita  lima', 'outro@exemplo.org')$q$);
    perform t.afirma('destinatário duplicado é recusado', r like 'ERRO:%Já existe%', r);

    r := t.e('recep@x', format('public.remessa_enviar(%s, %L::jsonb)', v_dest, '[{"nome":"Ana Souza","convenio_id":' || v_sus || '}]'));
    perform t.afirma('só a Central envia remessa', r like 'ERRO:%Seu perfil%', r);
    r := t.e('central@x', format('public.remessa_enviar(%s, %L::jsonb)', v_dest, '[]'));
    perform t.afirma('remessa vazia é recusada', r like 'ERRO:%pelo menos um paciente%', r);
    r := t.e('central@x', format('public.remessa_enviar(%s, %L::jsonb)', v_dest, '[{"nome":"Ana Souza","convenio_id":null}]'));
    perform t.afirma('cada paciente precisa de convênio', r like 'ERRO:%Escolha o convênio de "Ana Souza"%', r);
    r := t.e('central@x', format('public.remessa_enviar(%s, %L::jsonb)', v_dest, '[{"nome":"Ana Souza","convenio_id":' || v_sus || '},{"nome":"Rua 12345","convenio_id":' || v_sus || '}]'));
    perform t.afirma('nome inválido recusa a remessa inteira', r like 'ERRO:%' and not exists (select 1 from public.guides where patient_name = 'Ana Souza'), r);
    perform t.afirma('remessa recusada não grava nada', (select count(*) from public.remessas) = 0);

    j := t.j('central@x', format('public.remessa_enviar(%s, %L::jsonb)', v_dest,
         '[{"nome":"Jurema Brito","convenio_id":' || v_sus || '},{"nome":"Carolina Silvestre","convenio_id":' || v_conv2 || '},{"nome":"Tadeu Silva","convenio_id":' || v_part || ',"tipo":"quimioterapia"}]'));
    v_rem := (j -> 'remessa' ->> 'id')::bigint;
    perform t.afirma('envia a remessa com 3 pacientes', (j ->> 'ok') = 'true' and jsonb_array_length(j -> 'itens') = 3 and (j -> 'remessa' ->> 'destinatario') = 'Thalita Lima', left(j::text, 300));
    perform t.afirma('cada guia tem o seu convênio', (select count(distinct convenio_id) from public.guides where remessa_id = v_rem) = 3);
    perform t.afirma('fila: 1 e-mail + 3 linhas de planilha, sem nome',
      (select count(*) from public.sync_fila where remessa_id = v_rem and tipo = 'email_remessa' and status = 'pendente') = 1
      and (select count(*) from public.sync_fila f join public.guides g on g.id = f.guide_id where g.remessa_id = v_rem and f.tipo = 'planilha_criar') = 3
      and not exists (select 1 from public.sync_fila f where f::text ilike '%jurema%'));
    v_res := public._sync_reservar(20);
    perform t.afirma('e-mail vai ao destinatário, com nomes e convênios',
      v_res::text like '%"email_remessa"%' and v_res::text like '%thalita@exemplo.org%' and v_res::text like '%Jurema Brito%' and v_res::text like '%Carolina Silvestre%'
      and v_res::text like '%Tadeu Silva%' and v_res::text like '%Unimed Nacional%' and v_res::text like '%"enviado_por"%', left(v_res::text, 500));
    perform t.afirma('tipo da guia: Quimioterapia gravada e enviada à planilha e ao e-mail',
      (select guide_type from public.guides where patient_name = 'Tadeu Silva') = 'treatment' and (select guide_type from public.guides where patient_name = 'Jurema Brito') = 'consultation'
      and v_res::text like '%"tipo": "Quimioterapia"%' and v_res::text like '%"tipo": "Consulta"%', left(v_res::text, 600));
    perform t.afirma('tipo de guia inválido recusa a remessa', t.e('central@x', format('public.remessa_enviar(%s, %L::jsonb)', v_dest, '[{"nome":"Ana Souza","convenio_id":' || v_sus || ',"tipo":"exame"}]')) like 'ERRO:%Tipo de guia%');
    perform t.afirma('e-mail da remessa leva o link da planilha', v_res::text like '%"url_planilha": "https://docs.google.com/spreadsheets/%');
    perform t.afirma('planilha_link devolve o endereço https', t.e('central@x', 'public.planilha_link()') like 'https://docs.google.com/spreadsheets/%');
    perform t.afirma('recepção não lê o link da planilha', t.e('recep@x', 'public.planilha_link()') like 'ERRO:%Seu perfil%');
    perform t.afirma('e-mail é o primeiro job (envio rápido)', (v_res::jsonb -> 0 ->> 'tipo') = 'email_remessa');
    perform t.afirma('planilha em um único lote com destinatário e remetente',
      v_res::text like '%"planilha_lote"%' and (select count(*) from jsonb_array_elements(v_res::jsonb) x where x ->> 'tipo' = 'planilha_lote') = 1
      and v_res::text like '%"destinatario": "Thalita Lima"%' and v_res::text like '%"remessa": "' || v_rem || '"%', left(v_res::text, 500));
    perform t.afirma('e-mail da remessa não vai ao setor', v_res::text not like '%recep@x%');
    perform public._sync_marcar((select array_agg(id) from public.sync_fila where remessa_id = v_rem), true);
    perform public._sync_marcar((select array_agg(f.id) from public.sync_fila f join public.guides g on g.id = f.guide_id where g.remessa_id = v_rem), true);
    j := t.j('central@x', 'public.sync_status()');
    perform t.afirma('status lista o e-mail da remessa pelo destinatário', j::text like '%Thalita Lima%' and j::text not like '%Jurema%', left(j::text, 300));

    j := t.j('central@x', 'public.remessas_recentes()');
    perform t.afirma('histórico traz os itens para reimprimir etiquetas', jsonb_array_length(j -> 0 -> 'itens') = 3 and (j -> 0 ->> 'destinatario') = 'Thalita Lima', left(j::text, 300));
    r := t.e('recep@x', 'public.remessas_recentes()');
    perform t.afirma('recepção não vê remessas', r like 'ERRO:%Seu perfil%', r);
    j := t.j('central@x', format('public.guias_enviadas(%L::jsonb)', '{"q":"tadeu"}'));
    perform t.afirma('guia da remessa é localizável pelo nome', (j ->> 'total') = '1' and j::text like '%Tadeu Silva%' and j::text like '%Particular%' and j::text like '%Thalita Lima%', left(j::text, 300));
    j := t.j('central@x', format('public.guias_enviadas(%L::jsonb)', format('{"convenio_id":%s}', v_conv2)));
    perform t.afirma('filtra por convênio', (j ->> 'total') = '1' and j::text like '%Carolina Silvestre%' and j::text not like '%Tadeu%', left(j::text, 300));
    j := t.j('gestor@x', format('public.guias_enviadas(%L::jsonb)', format('{"destinatario_id":%s}', v_dest)));
    perform t.afirma('gestor filtra por destinatário', (j ->> 'total') = '3', left(j::text, 300));
    perform t.afirma('guias enviadas informa o tipo', (t.j('central@x', 'public.guias_enviadas()'))::text like '%"tipo": "Quimioterapia"%');
    perform t.afirma('gestor só consulta: não altera convênio, destinatário, sincronização nem exclui guia',
      t.e('gestor@x', $q$public.convenio_salvar(null, 'Gestor Tenta')$q$) like 'ERRO:%Seu perfil%'
      and t.e('gestor@x', $q$public.destinatario_salvar(null, 'Gestor Tenta', 'g@exemplo.org')$q$) like 'ERRO:%Seu perfil%'
      and t.e('gestor@x', 'public.sync_status()') like 'ERRO:%Seu perfil%'
      and t.e('gestor@x', format('public.guia_excluir(%s, ''5555'')', (select id from public.guides where patient_name = 'Tadeu Silva'))) like 'ERRO:%Seu perfil%');
    perform t.afirma('administrador gerencia cadastros e sincronização, mas não envia nem exclui guia',
      (t.j('admin@x', $q$public.convenio_salvar(null, 'Admin Convenio')$q$) ->> 'ok') = 'true'
      and t.e('admin@x', 'public.sync_status()') not like 'ERRO:%'
      and t.e('admin@x', format('public.remessa_enviar(%s, %L::jsonb)', v_dest, '[{"nome":"Ana Souza","convenio_id":' || v_sus || '}]')) like 'ERRO:%Seu perfil%'
      and t.e('admin@x', format('public.guia_excluir(%s, ''6666'')', (select id from public.guides where patient_name = 'Tadeu Silva'))) like 'ERRO:%Seu perfil%');
    r := t.e('recep@x', 'public.guias_enviadas()');
    perform t.afirma('recepção não consulta guias enviadas', r like 'ERRO:%Seu perfil%', r);
    r := t.como('anon', 'select public.guias_enviadas()');
    perform t.afirma('anon não consulta guias enviadas', r like 'ERRO:%permission denied%', r);

    -- excluir uma guia da remessa: some do histórico e do e-mail pendente de reenvio
    j := t.j('central@x', 'public.remessas_recentes()');
    v_gid := (j -> 0 -> 'itens' -> 0 ->> 'guide_id')::bigint;
    j := t.j('central@x', format('public.guia_excluir(%s, ''1111'')', v_gid));
    perform t.afirma('exclui guia de uma remessa', (j ->> 'ok') = 'true', j::text);
    j := t.j('central@x', 'public.remessas_recentes()');
    perform t.afirma('guia excluída sai do histórico (nome apagado)', jsonb_array_length(j -> 0 -> 'itens') = 2 and j::text not like '%excluído%', left(j::text, 300));
    perform public.sync_reprocessar();
    update public.sync_fila set status = 'pendente' where remessa_id = v_rem;
    v_res := public._sync_reservar(20);
    perform t.afirma('reenvio do e-mail não inclui a guia excluída', v_res::text like '%"email_remessa"%' and v_res::text not like '%Jurema%' and v_res::text like '%Tadeu%', left(v_res::text, 400));

    -- destinatário: desativar, excluir
    j := t.j('central@x', format('public.destinatario_salvar(%s, %L, %L, false)', v_dest, 'Thalita Lima', 'thalita@exemplo.org'));
    r := t.e('central@x', format('public.remessa_enviar(%s, %L::jsonb)', v_dest, '[{"nome":"Ana Souza","convenio_id":' || v_sus || '}]'));
    perform t.afirma('destinatário desativado não recebe remessa', r like 'ERRO:%desativado%', r);
    r := t.e('central@x', format('public.destinatario_excluir(%s)', v_dest));
    perform t.afirma('destinatário com remessa só se desativa', r like 'ERRO:%Desative%', r);
    j := t.j('central@x', $q$public.destinatario_salvar(null, 'Provisório', 'prov@exemplo.org')$q$);
    j := t.j('central@x', format('public.destinatario_excluir(%s)', (j -> 'destinatario' ->> 'id')));
    perform t.afirma('destinatário sem remessa é excluído', (j ->> 'ok') = 'true', j::text);
    perform t.afirma('auditoria da remessa sem nomes', exists (select 1 from public.auditoria where acao = 'REMESSA_ENVIADA')
                     and not exists (select 1 from public.auditoria where acao in ('REMESSA_ENVIADA', 'DESTINATARIO_CRIADO') and detalhes::text ilike '%jurema%'));
    r := t.como('central@x', 'select count(*) from public.remessas');
    perform t.afirma('cliente não lê remessas nem destinatários direto', r like 'ERRO:%permission denied%'
                     and t.como('central@x', 'select count(*) from public.destinatarios') like 'ERRO:%permission denied%');
    perform t.afirma('anon não usa remessas', t.como('anon', 'select public.remessa_enviar(1, ''[]''::jsonb)') like 'ERRO:%permission denied%');
  
    -- exclusão lógica: PIN, nome apagado, planilha, imutabilidade
    j := t.j('central@x', format('public.guias_enviadas(%L::jsonb)', '{"q":"carolina"}'));
    v_gid := (j -> 'itens' -> 0 ->> 'id')::bigint;
    r := t.e('recep@x', format('public.guia_excluir(%s, ''2222'')', v_gid));
    perform t.afirma('recepção não exclui guia', r like 'ERRO:%Seu perfil%', r);
    j := t.j('central@x', format('public.guia_excluir(%s, ''0000'')', v_gid));
    perform t.afirma('exclusão exige PIN correto', (j ->> 'ok') = 'false', j::text);
    j := t.j('central@x', format('public.guia_excluir(%s, ''1111'')', v_gid));
    perform t.afirma('exclui a guia', (j ->> 'ok') = 'true', j::text);
    perform t.afirma('nome apagado do banco', (select patient_name from public.guides where id = v_gid) = '[excluído #' || v_gid || ']'
                     and not exists (select 1 from public.guides where patient_search like '%carolina%'));
    j := t.j('central@x', format('public.guias_enviadas(%L::jsonb)', '{"q":"carolina"}'));
    perform t.afirma('guia excluída some da consulta', (j ->> 'total') = '0', left(j::text, 200));
    perform t.afirma('exclusão enfileira remoção na planilha', exists (select 1 from public.sync_fila where guide_id = v_gid and tipo = 'planilha_excluir' and status = 'pendente'));
    v_res := public._sync_reservar(20);
    perform t.afirma('payload da exclusão só leva o vínculo', v_res::text like '%planilha_excluir%' and v_res::text not like '%Carolina%', left(v_res::text, 300));
    perform t.afirma('auditoria da exclusão sem nome', exists (select 1 from public.auditoria where acao = 'GUIA_EXCLUIDA') and not exists (select 1 from public.auditoria where detalhes::text ilike '%carolina%'));
    r := t.e('central@x', format('public.guia_excluir(%s, ''1111'')', v_gid));
    perform t.afirma('não exclui duas vezes', r like 'ERRO:%já foi excluída%', r);
    begin update public.guides set patient_name = 'Volta Atras' where id = v_gid; v_msg2 := 'sem erro'; exception when others then v_msg2 := sqlerrm; end;
    perform t.afirma('guia excluída é imutável', v_msg2 like '%excluída%', v_msg2);

    -- imutabilidade e cadeias de hash
    begin update public.guide_movements set notes = 'adulterada'; v_msg2 := 'permitiu'; exception when others then v_msg2 := sqlerrm; end;
    perform t.afirma('UPDATE em movimentação é bloqueado', v_msg2 like 'Registro imutável%', v_msg2);
    begin delete from public.guide_movements; v_msg2 := 'permitiu'; exception when others then v_msg2 := sqlerrm; end;
    perform t.afirma('DELETE de movimentação é bloqueado', v_msg2 like 'Registro imutável%', v_msg2);
    begin delete from public.guides where id = v_gid; v_msg2 := 'permitiu'; exception when others then v_msg2 := sqlerrm; end;
    perform t.afirma('DELETE físico de guia é bloqueado', v_msg2 like 'Registro imutável%', v_msg2);
    begin update public.auditoria set acao = 'x'; v_msg2 := 'permitiu'; exception when others then v_msg2 := sqlerrm; end;
    perform t.afirma('auditoria é imutável', v_msg2 like 'Registro imutável%', v_msg2);
    perform t.afirma('cadeia de hash da guia íntegra', public._verificar_cadeia_guia(v_gid));
    perform t.afirma('auditoria global íntegra', (t.j('gestor@x', 'public.auditoria_verificar()') ->> 'ok') = 'true', t.e('gestor@x', 'public.auditoria_verificar()'));
    r := t.e('recep@x', 'public.auditoria_verificar()');
    perform t.afirma('recepção não verifica auditoria', r like 'ERRO:%', r);

    -- acessos (só o dono = perfil mais antigo)
    j := t.j('central@x', 'public.acessos_listar()');
    perform t.afirma('dono lista os acessos', jsonb_array_length(j) >= 8, left(j::text, 200));
    r := t.e('gestor@x', 'public.acessos_listar()');
    perform t.afirma('gestor não gerencia acessos', r like 'ERRO:%proprietário%', r);
    r := t.e('recep@x', $q$public.acesso_salvar('recep@x', 'X', 'admin', null, '7391')$q$);
    perform t.afirma('recepção não se promove', r like 'ERRO:%proprietário%', r);
    j := t.j('central@x', $q$public.acesso_ativar('recep2@x', false)$q$);
    perform t.afirma('dono desativa um acesso', (j ->> 'ok') = 'true' and (select not ativo from public.perfis where email = 'recep2@x'));
    perform t.j('central@x', $q$public.acesso_ativar('recep2@x', true)$q$);
    r := t.e('central@x', $q$public.acesso_ativar('central@x', false)$q$);
    perform t.afirma('dono não desativa a si mesmo', r like 'ERRO:%próprio acesso%', r);
    r := t.como('central@x', 'select public._sync_reservar(1)');
    perform t.afirma('reserva da fila é só do service_role', r like 'ERRO:%permission denied%', r);
    perform t.afirma('cliente não lê a fila direto', t.como('central@x', 'select count(*) from public.sync_fila') like 'ERRO:%permission denied%');
    perform t.afirma('recepção não vê a fila de sincronização', t.e('recep@x', 'public.sync_status()') like 'ERRO:%Seu perfil%');
    perform t.afirma('anon não executa RPCs', t.como('anon', 'select public.sync_status()') like 'ERRO:%permission denied%');
  end;

  -- PIN: 4 dígitos, sequência aceita, outros tamanhos recusados; PIN inicial obriga a troca
  declare r text; j jsonb; v_txt text;
  begin
    r := t.e('recep2@x', $q$public.trocar_pin('9999', '12345')$q$);
    perform t.afirma('PIN novo com 5 dígitos é recusado', r like 'ERRO:%exatamente 4%', r);
    r := t.e('recep2@x', $q$public.trocar_pin('9999', '123')$q$);
    perform t.afirma('PIN novo com 3 dígitos é recusado', r like 'ERRO:%exatamente 4%', r);
    j := t.j('central@x', $q$public.trocar_pin('1111', '1234')$q$);
    perform t.afirma('PIN sequencial de 4 dígitos é aceito', (j ->> 'ok') = 'true', j::text);
    j := t.j('central@x', $q$public.trocar_pin('1234', '0000')$q$);
    perform t.afirma('PIN com dígitos repetidos também é aceito', (j ->> 'ok') = 'true', j::text);
    r := t.e('central@x', $q$public.acesso_salvar('semperfil@x', 'Sem Perfil', 'gestor', null, '123456')$q$);
    perform t.afirma('PIN inicial de 6 dígitos é recusado', r like 'ERRO:%exatamente 4%', r);
    j := t.j('central@x', $q$public.acesso_salvar('semperfil@x', 'Sem Perfil', 'gestor', null, '4321')$q$);
    perform t.afirma('acesso liberado exige trocar o PIN inicial', (j ->> 'ok') = 'true' and (select deve_trocar_pin from public.perfis where email = 'semperfil@x'));
    perform t.afirma('acesso_salvar só aceita Controle de Guias, Gestor e Administrador', t.e('central@x', $q$public.acesso_salvar('semperfil@x', 'X', 'recepcao', 'RECEPCAO', '4321')$q$) like 'ERRO:%Perfil inválido%');
    perform t.afirma('nomes em Title Case pt-BR', public._titulo_ptbr('  rauan   COSTA ') = 'Rauan Costa' and public._titulo_ptbr('MARIA DA SILVA E SOUSA') = 'Maria da Silva e Sousa'
      and public._titulo_ptbr('de oliveira') = 'De Oliveira' and public._titulo_ptbr('ana-maria dos SANTOS') = 'Ana-Maria dos Santos' and public._titulo_ptbr('josé d''ávila') = 'José D''ávila' and public._titulo_ptbr('') = '',
      public._titulo_ptbr('josé d''ávila'));
    perform t.afirma('destinatário e paciente são gravados em Title Case', (t.j('central@x', $q$public.destinatario_salvar(null, 'maria DA  silva', 'maria.silva@exemplo.org')$q$) -> 'destinatario' ->> 'nome') = 'Maria da Silva'
      and public._validar_nome_paciente('  joão   DOS santos ') = 'João dos Santos');
    j := t.j('central@x', $q$public.destinatario_salvar(null, 'setor sem email', '')$q$);
    perform t.afirma('destinatário pode ser salvo sem e-mail', (j ->> 'ok') = 'true' and (j -> 'destinatario' ->> 'email') is null and (j -> 'destinatario' ->> 'nome') = 'Setor Sem Email', left(j::text, 200));
    perform t.afirma('e-mail informado continua validado', t.e('central@x', $q$public.destinatario_salvar(null, 'Outro Setor', 'abc')$q$) like 'ERRO:%e-mail válido%');
    j := t.j('central@x', format('public.remessa_enviar(%s, %L::jsonb)', (j -> 'destinatario' ->> 'id')::bigint, '[{"nome":"paciente sem mail","convenio_id":' || (select id from public.convenios where nome = 'SUS') || '}]'));
    v_txt := (public._sync_reservar(20))::text;
    perform t.afirma('remessa sem e-mail: planilha segue, e-mail é cancelado sem erro',
      coalesce((select status from public.sync_fila where remessa_id = (j -> 'remessa' ->> 'id')::bigint and tipo = 'email_remessa'), 'cancelado') = 'cancelado'
      and v_txt like '%Paciente Sem Mail%' and v_txt not like '%email_remessa%', left(v_txt, 300));
    j := t.j('central@x', format('public.remessa_enviar(%s, %L::jsonb)', (select id from public.destinatarios where email is null limit 1), '[{"nome":"ana lima","convenio_id":' || (select id from public.convenios where nome = 'SUS') || ',"medico":"dra. marcele  AUREA","data_atendimento":"2026-12-30"},{"nome":"bia souza","convenio_id":' || (select id from public.convenios where nome = 'SUS') || '}]'));
    perform t.afirma('guia guarda médico (Title Case) e data; sem eles fica nulo',
      (j -> 'itens' -> 0 ->> 'medico') = 'Dra. Marcele Aurea' and (j -> 'itens' -> 0 ->> 'data_atendimento') = '2026-12-30'
      and (j -> 'itens' -> 1 ->> 'medico') is null and (j -> 'itens' -> 1 ->> 'data_atendimento') is null
      and (select medico from public.guides where patient_name = 'Ana Lima') = 'Dra. Marcele Aurea', left(j::text, 300));
    perform t.afirma('remessas_recentes devolve médico e data', (t.j('central@x', 'public.remessas_recentes(5)')::text) like '%Dra. Marcele Aurea%');
    -- v18: médicos, situação da guia, filtros
    perform t.afirma('médico digitado na remessa entra no cadastro', (select count(*) from public.medicos where nome = 'Dra. Marcele Aurea') = 1
      and (t.j('central@x', 'public.medicos_listar(true)')::text) like '%Dra. Marcele Aurea%');
    j := t.j('central@x', $q$public.medico_salvar(null, 'dr. joão   DA silva', true)$q$);
    perform t.afirma('medico_salvar em Title Case', (j -> 'medico' ->> 'nome') = 'Dr. João da Silva', left(j::text, 200));
    perform t.afirma('médico duplicado é recusado', t.e('central@x', $q$public.medico_salvar(null, 'DR. JOAO DA SILVA', true)$q$) like 'ERRO:%Já existe%');
    perform t.afirma('gestor não cadastra médico', t.e('gestor@x', $q$public.medico_salvar(null, 'Dra. Teste', true)$q$) like 'ERRO:%');
    perform t.afirma('médico pode ser excluído', (t.j('central@x', format('public.medico_excluir(%s)', (j -> 'medico' ->> 'id')::bigint)) ->> 'ok') = 'true');
    j := t.j('central@x', $q$public.guias_enviadas('{"medico":"marcele"}'::jsonb)$q$);
    perform t.afirma('filtro por médico', (j ->> 'total')::int = 1 and (j -> 'itens' -> 0 ->> 'paciente') = 'Ana Lima' and (j -> 'itens' -> 0 ->> 'situacao') = 'enviada', left(j::text, 300));
    perform t.afirma('filtro por data do atendimento',
      (t.j('central@x', $q$public.guias_enviadas('{"atend_de":"2026-12-30","atend_ate":"2026-12-30"}'::jsonb)$q$) ->> 'total')::int = 1
      and (t.j('central@x', $q$public.guias_enviadas('{"atend_de":"2026-12-31"}'::jsonb)$q$) ->> 'total')::int = 0);
    perform t.afirma('marcar guia como recebida',
      (t.j('central@x', format('public.guia_situacao(%L::bigint[], %L)', '{' || (select id from public.guides where patient_name = 'Ana Lima') || '}', 'recebida')) ->> 'atualizadas')::int = 1
      and (t.j('central@x', $q$public.guias_enviadas('{"situacao":"recebida"}'::jsonb)$q$) ->> 'total')::int = 1
      and (t.j('central@x', $q$public.guias_enviadas('{}'::jsonb)$q$) -> 'resumo' ->> 'recebida')::int = 1);
    perform t.afirma('gestor não altera situação', t.e('gestor@x', format('public.guia_situacao(%L::bigint[], %L)', '{1}', 'entregue')) like 'ERRO:%');
    perform t.afirma('situação inválida é recusada', t.e('central@x', format('public.guia_situacao(%L::bigint[], %L)', '{1}', 'xis')) like 'ERRO:%Situação inválida%');
    -- v19: proprietário adicional
    perform t.j('central@x', $q$public.acesso_salvar('fat@x', 'Fátima Fat', 'central_guias', null, '4321')$q$);
    perform t.afirma('sem ser proprietário não gerencia acessos', t.e('fat@x', 'public.acessos_listar()') like 'ERRO:%proprietário%');
    perform t.afirma('proprietário concede acesso total', (t.j('central@x', $q$public.acesso_proprietario('fat@x', true)$q$) ->> 'ok') = 'true');
    perform t.afirma('co-proprietário gerencia acessos', jsonb_array_length(t.j('fat@x', 'public.acessos_listar()')) >= 8);
    perform t.afirma('co-proprietário não concede proprietário', t.e('fat@x', $q$public.acesso_proprietario('gestor@x', true)$q$) like 'ERRO:%original%');
    perform t.afirma('co-proprietário não desativa o original', t.e('fat@x', $q$public.acesso_ativar('central@x', false)$q$) like 'ERRO:%original%');
    perform t.afirma('co-proprietário não altera o original', t.e('fat@x', $q$public.acesso_salvar('central@x', 'X', 'gestor', null, '4321')$q$) like 'ERRO:%original%');
    perform t.afirma('proprietário só para Controle de Guias', t.e('central@x', $q$public.acesso_proprietario('gestor@x', true)$q$) like 'ERRO:%Controle de Guias%');
    perform t.j('central@x', $q$public.acesso_salvar('fat@x', 'Fátima Fat', 'gestor', null, '4321')$q$);
    perform t.afirma('mudar o perfil retira o proprietário', not (select proprietario from public.perfis where email = 'fat@x') and t.e('fat@x', 'public.acessos_listar()') like 'ERRO:%');
    -- v20: proteção dos dados
    j := t.j('central@x', 'public.verificar_integridade()');
    perform t.afirma('integridade confere', (j ->> 'ok') = 'true' and (j ->> 'cadeias_quebradas') = '0', left(j::text, 300));
    j := t.j('central@x', 'public.saude_sistema()');
    perform t.afirma('sem backup registrado gera alerta de erro', (j -> 'alertas' -> 0 ->> 'codigo') = 'backup' and (j -> 'alertas' -> 0 ->> 'nivel') = 'erro', left(j::text, 300));
    perform public._backup_registrar('backup', true, 1000, 'teste');
    perform public._backup_registrar('restauracao', true, null, 'teste');
    j := t.j('central@x', 'public.saude_sistema()');
    perform t.afirma('backup recente tira o alerta', not (j::text like '%"codigo": "backup"%') and not (j::text like '%"codigo": "restauracao"%') and (j ->> 'horas_desde_backup')::numeric < 1, left(j::text, 300));
    perform t.afirma('gestor não vê saúde do sistema', t.e('gestor@x', 'public.saude_sistema()') like 'ERRO:%');
    perform t.afirma('setor "Controle de Guias" renomeado', (select name from public.sectors where code = 'CENTRAL') = 'Controle de Guias');
    j := t.j('central@x', 'public.acesso_convite_info()');
    perform t.afirma('dados do convite só para o proprietário', (j ->> 'convidado_por') = 'Carla Central'
      and t.e('recep@x', 'public.acesso_convite_info()') like 'ERRO:%proprietário%');
  end;

  perform t.afirma('instalação na versão esperada', public.versao_schema() = public._versao_esperada() and public._versao_esperada() = 20);
  raise notice 'TODOS OS TESTES PASSARAM';
end $$;
