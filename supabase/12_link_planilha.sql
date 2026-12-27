-- =====================================================================
-- CONTROLE DE GUIAS — migração 12: link da planilha
-- O e-mail da remessa traz o botão "Abrir planilha" e o site mostra o mesmo link em "Guias enviadas".
-- Parâmetro: url_planilha (endereço da planilha Google; altere no SQL Editor se trocar de planilha).
-- Idempotente.
-- =====================================================================

insert into public.parametros (chave, valor, descricao)
values ('url_planilha', 'https://docs.google.com/spreadsheets/d/1hNLm-qJ9GTw7uxKqc3LKznBM2vqHgdxLqDtrpzwgrB0/edit',
        'Endereço da planilha Google (botão no e-mail e link em Guias enviadas)')
on conflict (chave) do nothing;

-- Link para o site (central_guias, gestor, admin). Só aceita endereço https.
create or replace function public.planilha_link() returns text
language plpgsql stable security definer set search_path = public as $$
declare v text;
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  v := btrim(public._param('url_planilha', ''));
  return case when v ~ '^https://[^\s]+$' then v else null end;
end $$;

-- Reserva de jobs (igual à v11) + 'url_planilha' no e-mail da remessa.
create or replace function public._sync_reservar(p_limite int default 20) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r record; v_out jsonb := '[]'::jsonb; v_com_nomes boolean := public._param('email_com_nomes', 'true') = 'true';
        v_itens jsonb; rem public.remessas%rowtype; v_mail text; v_ids bigint[]; v_linhas jsonb;
begin
  update public.sync_fila set status = 'pendente' where status = 'enviando' and atualizado_em < now() - interval '3 minutes';

  -- e-mail da remessa: 1 por remessa, ao destinatário
  for r in select f.id, f.remessa_id from public.sync_fila f where f.status = 'pendente' and f.tipo = 'email_remessa'
            order by f.id limit 10 for update skip locked loop
    select * into rem from public.remessas where id = r.remessa_id;
    select coalesce(jsonb_agg(jsonb_build_object('paciente', case when v_com_nomes then g.patient_name else null end,
             'convenio', coalesce(cv.nome, g.payer_name, g.payer_type)) order by g.id), '[]'::jsonb)
      into v_itens from public.guides g left join public.convenios cv on cv.id = g.convenio_id
     where g.remessa_id = r.remessa_id and g.excluida_em is null;
    if jsonb_array_length(v_itens) = 0 then
      update public.sync_fila set status = 'cancelado', atualizado_em = now() where id = r.id; continue;
    end if;
    select coalesce(d.email, rem.destinatario_email) into v_mail from (select 1) z left join public.destinatarios d on d.id = rem.destinatario_id;
    v_out := v_out || jsonb_build_object('ids', jsonb_build_array(r.id), 'tipo', 'email_remessa', 'dados', jsonb_build_object(
        'destinatario', rem.destinatario_nome, 'destinatarios', case when coalesce(v_mail, '') = '' then '[]'::jsonb else jsonb_build_array(v_mail) end,
        'enviado_por', rem.enviado_por_nome, 'itens', v_itens, 'url', nullif(public._param('url_sistema', ''), ''), 'url_planilha', case when public._param('url_planilha', '') ~ '^https://[^\s]+$' then public._param('url_planilha', '') else null end,
        'gerado_em', to_char(now() at time zone public._fuso(), 'DD/MM/YYYY HH24:MI')));
    update public.sync_fila set status = 'enviando', tentativas = tentativas + 1, atualizado_em = now() where id = r.id;
  end loop;

  -- planilha: inclusões em UMA chamada (lote); exclusões uma a uma
  v_ids := '{}'; v_linhas := '[]'::jsonb;
  for r in select f.id, f.guide_id from public.sync_fila f where f.status = 'pendente' and f.tipo = 'planilha_criar'
            order by f.id limit greatest(1, least(coalesce(p_limite, 20), 50)) for update skip locked loop
    if exists (select 1 from public.guides where id = r.guide_id and excluida_em is not null) then
      update public.sync_fila set status = 'cancelado', atualizado_em = now() where id = r.id; continue;
    end if;
    v_ids := v_ids || r.id;
    v_linhas := v_linhas || (select jsonb_build_object('sync_id', g.sync_id, 'numero', g.guide_number, 'paciente', g.patient_name,
               'convenio', coalesce(cv.nome, g.payer_name, g.payer_type), 'destinatario', coalesce(rm.destinatario_nome, ''),
               'enviado_por', coalesce(rm.enviado_por_nome, g.current_holder_name, ''), 'remessa', coalesce(rm.id::text, ''),
               'criada_em', to_char(g.created_at at time zone public._fuso(), 'DD/MM/YYYY HH24:MI'))
          from public.guides g left join public.convenios cv on cv.id = g.convenio_id left join public.remessas rm on rm.id = g.remessa_id
         where g.id = r.guide_id);
  end loop;
  if array_length(v_ids, 1) > 0 then
    v_out := v_out || jsonb_build_object('ids', to_jsonb(v_ids), 'tipo', 'planilha_lote', 'dados', jsonb_build_object('linhas', v_linhas));
    update public.sync_fila set status = 'enviando', tentativas = tentativas + 1, atualizado_em = now() where id = any (v_ids);
  end if;
  for r in select f.id, f.sync_id from public.sync_fila f where f.status = 'pendente' and f.tipo = 'planilha_excluir'
            order by f.id limit 20 for update skip locked loop
    v_out := v_out || jsonb_build_object('ids', jsonb_build_array(r.id), 'tipo', 'planilha_excluir', 'dados', jsonb_build_object('sync_id', r.sync_id));
    update public.sync_fila set status = 'enviando', tentativas = tentativas + 1, atualizado_em = now() where id = r.id;
  end loop;

  return v_out;
end $$;

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 12 $$;
insert into public.schema_versao (versao, arquivo) values (12, '12_link_planilha.sql') on conflict (versao) do nothing;
select public._travar_permissoes();
