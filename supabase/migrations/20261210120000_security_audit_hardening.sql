-- Correções da auditoria de segurança de 2026-12-10 (relatório da skill
-- security-audit, run-1). Uma migration só, em blocos independentes, cada um
-- com o achado que fecha. Tudo é idempotente: pode rodar de novo sem efeito.
--
-- Escopo: só objetos deste app no schema public (report_schedules,
-- report_schedule_runs, dashboard_shares, audit_log, user_roles e funções) e
-- a policy de LEITURA de public.aws_sns. Nada em auth.*, storage ou outras
-- tabelas é alterado. Nenhum dado é apagado.
--
-- ⚠️ MUDANÇA DE COMPORTAMENTO (bloco 2): ter uma conta no Supabase Auth deixa
-- de bastar para ler dados. É preciso uma linha em public.user_roles
-- (viewer ou manager). Todas as contas que existem hoje recebem 'viewer'
-- aqui (quem já é manager continua manager), então ninguém perde acesso
-- agora — mas uma conta nova precisa que alguém lhe dê um papel:
--   insert into public.user_roles (user_id, role) values ('<uuid>', 'viewer');
-- Depois de aplicar, revise a lista: select u.email, r.role from auth.users u
-- join public.user_roles r on r.user_id = u.id; — uma conta criada por
-- sign-up público antes desta migration também recebeu 'viewer'.


-- ---------------------------------------------------------------------------
-- 1. report_schedules / report_schedule_runs: nenhum acesso para anon.
--
-- Achados F-9976f47a8b e H-004: a SQL portátil (20260730120000) criava
-- policies FOR ALL/SELECT TO anon, e a SQL de "lock" só as removia pelo nome.
-- A anon key vai em todo link compartilhado, então "anon" = qualquer pessoa
-- com um link. Remove TODA policy dessas tabelas que inclua anon (ou public,
-- que vale para anon), qualquer que seja o nome, e revoga os grants.
-- ---------------------------------------------------------------------------
do $$
declare
  p record;
begin
  for p in
    select tablename, policyname
    from pg_policies
    where schemaname = 'public'
      and tablename in ('report_schedules', 'report_schedule_runs')
      and (roles && array['anon', 'public']::name[])
  loop
    execute format('drop policy %I on public.%I', p.policyname, p.tablename);
  end loop;
end
$$;

revoke all on public.report_schedules from anon;
revoke all on public.report_schedule_runs from anon;


-- ---------------------------------------------------------------------------
-- 2. Leitura só para membros (linha em user_roles), não para qualquer JWT.
--
-- Achados X-e8a88c9f6f, X-bb4c11f58d e o do lifecycle sobre tokens de
-- usuários removidos: as policies de leitura usavam USING (true) para todo
-- `authenticated`, e current_user_role() devolve 'viewer' para quem NÃO tem
-- linha em user_roles. Com o sign-up público ligado (padrão de projeto novo),
-- qualquer pessoa criava uma conta e lia eventos, agendamentos, execuções e
-- o audit log. Também: user_roles tem ON DELETE CASCADE, então um usuário
-- apagado perde o acesso na hora, mesmo com um JWT ainda não expirado.
--
-- current_user_role() NÃO muda (o frontend e as policies de escrita dependem
-- dela); a checagem de membro é uma função nova.
-- ---------------------------------------------------------------------------
create or replace function public.is_member()
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select exists (select 1 from public.user_roles where user_id = auth.uid());
$$;

revoke all on function public.is_member() from public;
revoke execute on function public.is_member() from anon;
grant execute on function public.is_member() to authenticated;

comment on function public.is_member() is
  'True quando o usuario autenticado tem linha em user_roles (viewer ou manager). SECURITY DEFINER porque user_roles nao tem policy. Usada pelas policies de leitura.';

-- Preserva o acesso de hoje: toda conta existente sem papel vira viewer.
insert into public.user_roles (user_id, role)
select id, 'viewer' from auth.users
on conflict (user_id) do nothing;

-- `(select ...)` em vez da chamada direta: o Postgres avalia uma vez por
-- consulta (initplan), não uma vez por linha — importa em aws_sns.
drop policy if exists "Authenticated can view report schedules" on public.report_schedules;
drop policy if exists "Members can view report schedules" on public.report_schedules;
create policy "Members can view report schedules"
  on public.report_schedules
  for select
  to authenticated
  using ((select public.is_member()));

drop policy if exists "Authenticated can read report schedule runs" on public.report_schedule_runs;
drop policy if exists "Members can read report schedule runs" on public.report_schedule_runs;
create policy "Members can read report schedule runs"
  on public.report_schedule_runs
  for select
  to authenticated
  using ((select public.is_member()));

drop policy if exists "Authenticated can view dashboard shares" on public.dashboard_shares;
drop policy if exists "Members can view dashboard shares" on public.dashboard_shares;
create policy "Members can view dashboard shares"
  on public.dashboard_shares
  for select
  to authenticated
  using ((select public.is_member()));

drop policy if exists "Authenticated can view audit log" on public.audit_log;
drop policy if exists "Members can view audit log" on public.audit_log;
create policy "Members can view audit log"
  on public.audit_log
  for select
  to authenticated
  using ((select public.is_member()));

-- aws_sns não é criada por este repositório (vem da ingestão do SES) e pode
-- não existir num projeto de visitante. Só a LEITURA muda: troca toda policy
-- de SELECT para authenticated/public pela de membro. A ingestão usa a
-- service role, que ignora RLS, e não é afetada. Uma policy FOR ALL que dê
-- leitura a authenticated não é removida (pode ser a escrita de alguém):
-- só vira um aviso no log da migration.
do $$
declare
  p record;
begin
  if to_regclass('public.aws_sns') is null then
    raise notice 'public.aws_sns nao existe neste projeto: bloco ignorado';
    return;
  end if;

  for p in
    select policyname, cmd
    from pg_policies
    where schemaname = 'public'
      and tablename = 'aws_sns'
      and (roles && array['authenticated', 'public']::name[])
      and cmd in ('SELECT', 'ALL')
      and policyname <> 'Members can read aws_sns'
  loop
    if p.cmd = 'SELECT' then
      execute format('drop policy %I on public.aws_sns', p.policyname);
    else
      raise warning 'aws_sns: a policy FOR ALL "%" ainda da leitura a qualquer authenticated; revise-a a mao', p.policyname;
    end if;
  end loop;

  drop policy if exists "Members can read aws_sns" on public.aws_sns;
  create policy "Members can read aws_sns"
    on public.aws_sns
    for select
    to authenticated
    using ((select public.is_member()));
end
$$;


-- ---------------------------------------------------------------------------
-- 3. Agendamentos param quando o criador sai ou deixa de ser manager.
--
-- Achados do lifecycle (3 variantes): um agendamento criado por um manager
-- continuava mandando relatórios de aws_sns pelo cron (service role) depois
-- que ele era removido ou rebaixado. report_schedules não registrava o
-- criador; passa a registrar, como dashboard_shares já faz.
-- Agendamentos antigos ficam com created_by nulo e não são afetados.
-- Agendamentos criados pela API admin (service role) também ficam nulos.
-- ---------------------------------------------------------------------------
alter table public.report_schedules
  add column if not exists created_by uuid references auth.users(id) on delete set null;

create or replace function public.report_schedules_track_creator()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if tg_op = 'INSERT' then
    new.created_by := auth.uid();
  elsif new.created_by is distinct from old.created_by then
    -- A única mudança aceita é o ON DELETE SET NULL da FK quando o criador
    -- é apagado de auth.users (a linha dele já não é visível aqui). Nesse
    -- caso o agendamento é pausado. Qualquer outra tentativa de reescrever
    -- created_by (PATCH do cliente) é ignorada.
    if old.created_by is not null
       and new.created_by is null
       and not exists (select 1 from auth.users where id = old.created_by) then
      new.is_active := false;
    else
      new.created_by := old.created_by;
    end if;
  end if;
  return new;
end;
$$;

revoke execute on function public.report_schedules_track_creator() from public, anon, authenticated;

drop trigger if exists report_schedules_track_creator on public.report_schedules;
create trigger report_schedules_track_creator
  before insert or update on public.report_schedules
  for each row
  execute function public.report_schedules_track_creator();

create or replace function public.user_roles_on_manager_loss()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if tg_op = 'DELETE' or (old.role = 'manager' and new.role <> 'manager') then
    update public.report_schedules
      set is_active = false
      where created_by = old.user_id
        and is_active;
  end if;
  return null;
end;
$$;

revoke execute on function public.user_roles_on_manager_loss() from public, anon, authenticated;

drop trigger if exists user_roles_on_manager_loss on public.user_roles;
create trigger user_roles_on_manager_loss
  after update of role or delete on public.user_roles
  for each row
  execute function public.user_roles_on_manager_loss();


-- ---------------------------------------------------------------------------
-- 4. Links compartilhados param quando o criador sai ou deixa de ser manager.
--
-- Achado F-1b13c86c48: get_shared_dashboard checava só revoked_at e
-- expires_at. Agora também exige que o criador ainda seja manager. Links
-- antigos (created_by nunca preenchido) não podem ser checados assim: em vez
-- de cortá-los na hora, ganham no máximo 30 dias de validade a partir de
-- agora. Gere links novos para quem ainda precisa.
--
-- O trigger de created_by é refeito: a versão de 20260814090000 devolvia
-- old.created_by em todo UPDATE, inclusive no ON DELETE SET NULL da FK.
-- Agora um criador apagado revoga o link.
-- ---------------------------------------------------------------------------
create or replace function public.dashboard_shares_set_created_by()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if tg_op = 'INSERT' then
    new.created_by := auth.uid();
  elsif new.created_by is distinct from old.created_by then
    if old.created_by is not null
       and new.created_by is null
       and not exists (select 1 from auth.users where id = old.created_by) then
      new.revoked_at := coalesce(new.revoked_at, now());
    else
      new.created_by := old.created_by;
    end if;
  end if;
  return new;
end;
$$;

revoke execute on function public.dashboard_shares_set_created_by() from public, anon, authenticated;

update public.dashboard_shares
  set expires_at = now() + interval '30 days'
  where created_by is null
    and revoked_at is null
    and (expires_at is null or expires_at > now() + interval '30 days');

-- Corpo de 20261014120000 (métricas ignoram os filtros) mais:
--   * o statement_timeout local de 20260908121500, que a versão de outubro
--     tinha perdido ao redefinir a função;
--   * a checagem do criador.
create or replace function public.get_shared_dashboard(p_token text)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $fn$
declare
  v_share          public.dashboard_shares%rowtype;
  v_hash           text;
  v_start          timestamptz;
  v_status         text;
  v_bounce_subtype text;
  v_analytics      jsonb;
  v_events         jsonb := null;
begin
  -- true = SET LOCAL: vale só nesta transação, não vaza para a próxima
  -- requisição que reaproveitar a conexão do pooler. Ver 20260908121500.
  perform set_config('statement_timeout', '8s', true);

  if p_token is null or btrim(p_token) = '' then
    return jsonb_build_object('error', 'not_found');
  end if;

  v_hash := encode(extensions.digest(p_token, 'sha256'), 'hex');

  select * into v_share from public.dashboard_shares where token_hash = v_hash;

  if not found then
    return jsonb_build_object('error', 'not_found');
  end if;

  if v_share.revoked_at is not null then
    return jsonb_build_object('error', 'revoked');
  end if;

  if v_share.expires_at is not null and v_share.expires_at <= now() then
    return jsonb_build_object('error', 'expired');
  end if;

  -- Quem criou o link precisa continuar sendo manager. created_by nulo só
  -- sobra em links anteriores a esta migration, que têm validade limitada
  -- (bloco acima); um criador apagado depois dela revoga o link no trigger.
  if v_share.created_by is not null
     and not exists (
       select 1 from public.user_roles
       where user_id = v_share.created_by and role = 'manager'
     ) then
    return jsonb_build_object('error', 'revoked');
  end if;

  update public.dashboard_shares set last_accessed_at = now() where id = v_share.id;

  v_start := now() - make_interval(days => greatest(coalesce((v_share.filters->>'windowDays')::int, 7), 1));

  v_status := coalesce(v_share.filters->>'status', 'all');
  v_bounce_subtype := case when v_status = 'bounced'
    then coalesce(v_share.filters->>'bounceSubType', 'all')
    else 'all'
  end;

  -- Ver 20261014120000: os indicadores ignoram os filtros de conteúdo do
  -- link e só respeitam a janela de tempo; os filtros valem para a lista.
  v_analytics := public.overview_analytics(
    v_start,
    null,
    'all',
    '',
    '',
    '',
    null,
    'all'
  );

  if v_share.include_recent_activity then
    v_events := public.overview_events(
      v_start,
      null,
      v_status,
      coalesce(v_share.filters->>'origin', ''),
      coalesce(v_share.filters->>'subject', ''),
      coalesce(v_share.filters->>'provider', ''),
      'time-desc',
      50,
      0,
      null,
      v_bounce_subtype
    );
  end if;

  return jsonb_build_object(
    'label', v_share.label,
    'filters', v_share.filters,
    'includeRecentActivity', v_share.include_recent_activity,
    'analytics', v_analytics,
    'events', v_events
  );
end;
$fn$;

revoke all on function public.get_shared_dashboard(text) from public;
grant execute on function public.get_shared_dashboard(text) to anon, authenticated;


-- ---------------------------------------------------------------------------
-- 5. Audit log gravado pelo banco, não pelo navegador.
--
-- Achados F-e9725bf1ce e F-c574bb053d: o caminho do navegador chamava
-- record_audit_event depois da escrita, então o cliente podia não chamar
-- (pular o registro) ou chamar com qualquer conteúdo. Agora um trigger grava
-- cada escrita feita por um usuário logado, com os mesmos nomes de ação que
-- a tela já conhece, e o authenticated perde o EXECUTE da RPC.
--
-- Escritas da service role (API admin, cron) têm auth.uid() nulo: o trigger
-- as ignora, porque esse caminho já grava o próprio registro
-- (record-server.ts) com actor_type admin_token/cron.
-- ---------------------------------------------------------------------------
create or replace function public.audit_browser_write()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_action        text;
  v_resource_type text;
  v_row           record;
  v_metadata      jsonb := '{}'::jsonb;
begin
  if auth.uid() is null then
    return null;
  end if;

  if tg_op = 'DELETE' then
    v_row := old;
  else
    v_row := new;
  end if;

  if tg_table_name = 'report_schedules' then
    v_resource_type := 'report_schedule';
    if tg_op = 'INSERT' then
      v_action := 'schedule.created';
    elsif tg_op = 'DELETE' then
      v_action := 'schedule.deleted';
    elsif (new.name, new.recipients, new.frequency, new.filters, new.timezone, new.events_table)
          is distinct from
          (old.name, old.recipients, old.frequency, old.filters, old.timezone, old.events_table) then
      v_action := 'schedule.updated';
    elsif new.is_active is distinct from old.is_active then
      v_action := case when new.is_active then 'schedule.resumed' else 'schedule.paused' end;
    else
      return null; -- só next_run_at/last_run_*: não é ação de usuário
    end if;
    v_metadata := jsonb_build_object(
      'scheduleName', v_row.name,
      'recipientCount', coalesce(array_length(v_row.recipients, 1), 0),
      'frequencyType', v_row.frequency->>'type'
    );
  else
    v_resource_type := 'dashboard_share';
    if tg_op = 'INSERT' then
      v_action := 'share.created';
      v_metadata := jsonb_build_object(
        'label', new.label,
        'includeRecentActivity', new.include_recent_activity
      );
    elsif tg_op = 'UPDATE' and old.revoked_at is null and new.revoked_at is not null then
      v_action := 'share.revoked';
    elsif tg_op = 'UPDATE' and new.token_hash is distinct from old.token_hash then
      v_action := 'share.link_regenerated';
    else
      return null; -- last_accessed_at etc.
    end if;
  end if;

  insert into public.audit_log (actor_id, actor_label, actor_type, action, resource_type, resource_id, metadata)
  values (
    auth.uid(),
    coalesce(auth.jwt() ->> 'email', 'unknown'),
    'user',
    v_action,
    v_resource_type,
    v_row.id,
    v_metadata
  );

  return null;
end;
$$;

revoke execute on function public.audit_browser_write() from public, anon, authenticated;

drop trigger if exists report_schedules_audit on public.report_schedules;
create trigger report_schedules_audit
  after insert or update or delete on public.report_schedules
  for each row
  execute function public.audit_browser_write();

drop trigger if exists dashboard_shares_audit on public.dashboard_shares;
create trigger dashboard_shares_audit
  after insert or update or delete on public.dashboard_shares
  for each row
  execute function public.audit_browser_write();

-- A função fica (não quebra um frontend antigo ainda em cache: a chamada
-- falha e recordAuditEvent já engole o erro), mas ninguém do navegador pode
-- mais escrever no audit log por ela.
revoke execute on function public.record_audit_event(text, text, uuid, jsonb) from authenticated;
