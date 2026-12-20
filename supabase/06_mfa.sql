-- =====================================================================
-- 06 · VERIFICAÇÃO EM DUAS ETAPAS (TOTP) — gestor/admin
-- Rode DEPOIS de 05. Idempotente. Com fator verificado e sessão aal1, public._uid() devolve NULL e nada funciona
-- até o código do aplicativo autenticador ser informado (aal2). Parâmetro mfa_gestor_obrigatorio exige o fator de gestor/admin.
-- =====================================================================
create or replace function public.mfa_estado() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_aal text; v_tem boolean; v_gestor boolean; v_exige boolean;
begin
  if v_uid is null then raise exception 'Sessão inválida.' using errcode = '28000'; end if;
  begin v_aal := coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'aal', 'aal1');
  exception when others then v_aal := 'aal1'; end;
  v_tem := exists (select 1 from auth.mfa_factors where user_id = v_uid and status::text = 'verified');
  v_gestor := exists (select 1 from public.perfis where user_id = v_uid and ativo and papel in ('gestor', 'admin'));
  v_exige := v_gestor and coalesce((select valor = 'true' from public.parametros where chave = 'mfa_gestor_obrigatorio'), false);
  return jsonb_build_object('aal', v_aal, 'tem_fator', v_tem, 'exigido', v_exige, 'gestor', v_gestor);
end $$;

create or replace function public.mfa_registrar_evento(p_evento text) returns void
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := public._uid(); v_nome text; v_tem boolean;
begin
  if v_uid is null then raise exception 'Sessão inválida.' using errcode = '28000'; end if;
  select nome into v_nome from public.perfis where user_id = v_uid and ativo;
  if v_nome is null then raise exception 'Usuário sem perfil ativo.'; end if;
  v_tem := exists (select 1 from auth.mfa_factors where user_id = v_uid and status::text = 'verified');
  if p_evento = 'MFA_ATIVADO' and v_tem then perform public._auditar(v_uid, v_nome, 'MFA_ATIVADO', null, '{}'::jsonb);
  elsif p_evento = 'MFA_DESATIVADO' and not v_tem then perform public._auditar(v_uid, v_nome, 'MFA_DESATIVADO', null, '{}'::jsonb);
  else raise exception 'Evento não confere com a situação atual da verificação em duas etapas.'; end if;
end $$;

create or replace function public.painel_mfa_usuarios() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._exigir_perfil(array['gestor', 'admin']);
  return coalesce((select jsonb_agg(jsonb_build_object('user_id', p.user_id, 'nome', p.nome, 'papel', p.papel,
      'tem_fator', exists (select 1 from auth.mfa_factors f where f.user_id = p.user_id and f.status::text = 'verified')) order by p.nome)
    from public.perfis p where p.ativo), '[]'::jsonb);
end $$;

-- quem perdeu o aparelho: remove o fator (a pessoa cadastra de novo). Exige motivo e fica na auditoria.
create or replace function public.painel_resetar_mfa(p_user uuid, p_motivo text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['gestor', 'admin']); v_nome text;
begin
  if length(btrim(coalesce(p_motivo, ''))) < 5 then raise exception 'Informe o motivo (mínimo 5 caracteres).'; end if;
  select nome into v_nome from public.perfis where user_id = p_user;
  if v_nome is null then raise exception 'Usuário não encontrado.'; end if;
  delete from auth.mfa_factors where user_id = p_user;
  perform public._auditar(a.user_id, a.nome, 'MFA_REDEFINIDO', null, jsonb_build_object('usuario', v_nome, 'motivo', btrim(p_motivo)));
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.admin_resetar_mfa(p_email text) returns text
language plpgsql security definer set search_path = public as $$
declare v_uid uuid;
begin
  select id into v_uid from auth.users where lower(email) = lower(btrim(p_email));
  if v_uid is null then raise exception 'Usuário não encontrado.'; end if;
  delete from auth.mfa_factors where user_id = v_uid;
  perform public._auditar(null, 'admin (SQL Editor)', 'MFA_REDEFINIDO', null, jsonb_build_object('email', lower(btrim(p_email))));
  return 'OK';
end $$;

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 6 $$;
insert into public.schema_versao (versao, arquivo) values (6, '06_mfa.sql') on conflict (versao) do nothing;
select public._travar_permissoes();
