-- À exécuter dans Supabase STAGING après la migration 202607010001.
select 'technical_profile' as check_name,
       exists (
         select 1 from public.csa_profiles
         where user_id='3cb702e4-f1b9-44af-9f78-bffcc9f9c2de'::uuid
           and agent_code='RUGGYLAB' and active
       ) as ok;

select 'pull_rpc' as check_name,
       to_regprocedure(
         'public.csa_ruggylab_pull_prescriptions(timestamp with time zone,integer)'
       ) is not null as ok;

select 'push_rpc' as check_name,
       to_regprocedure(
         'public.csa_ruggylab_push_event(text,text,jsonb)'
       ) is not null as ok;

select 'interop_policies' as check_name,
       count(*) = 3 as ok
from pg_policies
where schemaname='public' and tablename='csa_events'
  and policyname in (
    'lab_interop_read_staff',
    'lab_prescription_insert_staff',
    'lab_interop_insert_ruggylab'
  );

select 'no_anon_rpc_execute' as check_name,
       not has_function_privilege(
         'anon',
         'public.csa_ruggylab_push_event(text,text,jsonb)',
         'EXECUTE'
       ) as ok;
