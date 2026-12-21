-- =====================================================================
-- 05 · CADASTRO EM LOTE (CSV/XLSX) E DADOS DAS ETIQUETAS (QR da capa da pasta)
-- Rode DEPOIS de 04. Idempotente.
-- O QR leva só "CG:<código da pasta>" (8 caracteres aleatórios): sem nome, matrícula ou número da guia.
-- =====================================================================

create or replace function public._data_flex(p text) returns date
language plpgsql immutable as $$
declare v text := btrim(coalesce(p, ''));
begin
  if v = '' then return null; end if;
  if v ~ '^\d{4}-\d{2}-\d{2}$' then return v::date; end if;
  if v ~ '^\d{1,2}/\d{1,2}/\d{4}$' then return to_date(v, 'DD/MM/YYYY'); end if;
  raise exception 'Data "%" inválida (use AAAA-MM-DD ou DD/MM/AAAA).', v;
end $$;

-- linhas: [{"guide_number","patient_name","guide_type","payer_type","payer_name","valid_until","total_sessions"}]
-- p_simular = true: valida tudo e desfaz (sem PIN). Cada linha é independente: erro em uma não barra as outras.
create or replace function public.guia_importar(p_linhas jsonb, p_simular boolean default true, p_pin text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias']); c record; r jsonb; i int := 0; v_ok int := 0; v_err int := 0;
        v_saida jsonb := '[]'::jsonb; g public.guides%rowtype; v_tipo text; v_pag text; v_metodo text := 'sessao'; v_vistos text[] := '{}'; v_num text;
begin
  if public.meu_setor_codigo() <> 'CENTRAL' then raise exception 'Só a Central de Guias cadastra guias.'; end if;
  if p_linhas is null or jsonb_typeof(p_linhas) <> 'array' or jsonb_array_length(p_linhas) = 0 then raise exception 'Nenhuma linha para importar.'; end if;
  if jsonb_array_length(p_linhas) > 500 then raise exception 'Máximo de 500 guias por importação.'; end if;
  if not coalesce(p_simular, true) then
    select * into c from public._confirmar(a.user_id, p_pin, false);
    if c.erro is not null then return jsonb_build_object('ok', false, 'erro', c.erro); end if;
    v_metodo := c.metodo;
  end if;
  for r in select * from jsonb_array_elements(p_linhas) loop
    i := i + 1;
    begin
      v_num := upper(btrim(coalesce(r ->> 'guide_number', '')));
      if v_num <> '' and v_num = any (v_vistos) then raise exception 'Número % repetido no arquivo.', v_num; end if;
      v_vistos := v_vistos || v_num;
      v_tipo := case lower(btrim(coalesce(r ->> 'guide_type', '')))
                  when 'consulta' then 'consultation' when 'consultation' then 'consultation'
                  when 'tratamento' then 'treatment' when 'quimioterapia' then 'treatment' when 'quimio' then 'treatment' when 'treatment' then 'treatment'
                  else null end;
      v_pag := case lower(btrim(coalesce(r ->> 'payer_type', '')))
                 when 'sus' then 'SUS' when 'convenio' then 'convenio' when 'convênio' then 'convenio' when 'particular' then 'particular' else null end;
      g := public._criar_guia(a, r ->> 'guide_number', r ->> 'patient_name', v_tipo, v_pag, null, public._data_flex(r ->> 'valid_until'),
                              nullif(btrim(r ->> 'total_sessions'), '')::int, v_metodo, 'Importação em lote');
      if coalesce(p_simular, true) then raise exception using errcode = 'P0777', message = 'SIMULACAO'; end if;
      v_ok := v_ok + 1;
      v_saida := v_saida || jsonb_build_array(jsonb_build_object('linha', i, 'guide_number', g.guide_number, 'paciente', g.patient_name, 'ok', true, 'id', g.id, 'folder_code', g.folder_code));
    exception
      when sqlstate 'P0777' then
        v_ok := v_ok + 1;
        v_saida := v_saida || jsonb_build_array(jsonb_build_object('linha', i, 'guide_number', v_num, 'paciente', left(r ->> 'patient_name', 60), 'ok', true));
      when others then
        v_err := v_err + 1;
        v_saida := v_saida || jsonb_build_array(jsonb_build_object('linha', i, 'guide_number', v_num, 'paciente', left(r ->> 'patient_name', 60), 'ok', false,
                     'erro', case when sqlerrm like '%invalid input syntax%' then 'Valor numérico inválido.' else sqlerrm end));
    end;
  end loop;
  if not coalesce(p_simular, true) then
    perform public._auditar(a.user_id, a.nome, 'GUIAS_IMPORTADAS', null, jsonb_build_object('criadas', v_ok, 'com_erro', v_err));
  end if;
  return jsonb_build_object('ok', true, 'simulacao', coalesce(p_simular, true), 'validas', v_ok, 'com_erro', v_err, 'linhas', v_saida);
end $$;

-- dados para imprimir as etiquetas (QR da pasta)
create or replace function public.guia_etiquetas(p_ids bigint[]) returns jsonb
language plpgsql stable set search_path = public as $$
begin
  if public.meu_papel() not in ('central_guias', 'gestor', 'admin') then raise exception 'Seu perfil não imprime etiquetas.' using errcode = '42501'; end if;
  if p_ids is null or cardinality(p_ids) = 0 or cardinality(p_ids) > 300 then raise exception 'Selecione de 1 a 300 guias.'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', g.id, 'guide_number', g.guide_number, 'folder_code', g.folder_code,
      'qr', 'CG:' || g.folder_code, 'patient_name', g.patient_name, 'guide_type', g.guide_type, 'payer_type', g.payer_type,
      'valid_until', g.valid_until, 'total_sessions', g.total_sessions) order by g.id)
    from public.guides g where g.id = any (p_ids)), '[]'::jsonb);
end $$;

-- guias criadas hoje/recentes (para reimprimir etiquetas)
create or replace function public.guias_recentes(p_horas int default 24) returns jsonb
language plpgsql stable set search_path = public as $$
begin
  if public.meu_papel() not in ('central_guias', 'gestor', 'admin') then raise exception 'Acesso negado.' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(to_jsonb(x) order by x.id desc) from (
    select id, guide_number, folder_code, patient_name, guide_type, payer_type, valid_until, total_sessions, created_at
      from public.v_guias_custodia where created_at > now() - make_interval(hours => greatest(1, least(coalesce(p_horas, 24), 720))) limit 300) x), '[]'::jsonb);
end $$;

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 5 $$;
insert into public.schema_versao (versao, arquivo) values (5, '05_lote_etiquetas.sql') on conflict (versao) do nothing;
select public._travar_permissoes();
