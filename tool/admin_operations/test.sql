begin;
insert into auth.users(id) select ('00000000-0000-0000-0000-00000000000'||n)::uuid from generate_series(1,4) n;
update auth.users set banned_until='2021-01-01' where id='00000000-0000-0000-0000-000000000003';
insert into public.admin_allowlist(user_id) values ('00000000-0000-0000-0000-000000000001');
set local role authenticated;
do $$
declare
 owner_id uuid := '00000000-0000-0000-0000-000000000001';
 deputy uuid := '00000000-0000-0000-0000-000000000002';
 client uuid := '00000000-0000-0000-0000-000000000003';
 other_client uuid := '00000000-0000-0000-0000-000000000004';
 request uuid := gen_random_uuid();
begin
 perform set_config('request.jwt.claim.sub',owner_id::text,true);
 perform public.manage_client('grant',deputy);
 perform set_config('request.jwt.claim.sub',deputy::text,true);
 assert public.manage_client('status',client)->>'actorRole'='sub_admin';
 begin perform public.manage_client('grant',client); raise exception 'Deputy delegated'; exception when insufficient_privilege then null; end;
 begin perform public.manage_client('block',owner_id); raise exception 'Owner blocked'; exception when insufficient_privilege then null; end;
 perform public.manage_client('notify',client,'Private',request);
 perform public.manage_client('notify',client,'Private',request);
 perform public.manage_client('notify',null,'Broadcast',gen_random_uuid());
 perform set_config('request.jwt.claim.sub',client::text,true);
 assert (select count(*) from public.client_messages)=2;
 begin perform public.manage_client('notify',null,'Unauthorized',gen_random_uuid()); raise exception 'Client sent message'; exception when insufficient_privilege then null; end;
 perform set_config('request.jwt.claim.sub',other_client::text,true);
 assert (select count(*) from public.client_messages)=1;
 perform set_config('request.jwt.claim.sub',deputy::text,true);
 perform public.manage_client('block',client);
 perform set_config('request.jwt.claim.sub',client::text,true);
 assert not public.client_cloud_enabled();
 assert (select count(*) from public.client_messages)=0;
 begin
   insert into public.reading_sessions(user_id,id,started_at_utc,ended_at_utc,created_at_ms,updated_at_ms)
   values(client,'blocked',1,2,1,2);
   raise exception 'Blocked write allowed';
 exception when insufficient_privilege then null; end;
 perform set_config('request.jwt.claim.sub',deputy::text,true);
 perform public.manage_client('unblock',client);
 perform set_config('request.jwt.claim.sub',client::text,true);
 assert public.client_cloud_enabled();
 perform set_config('request.jwt.claim.sub',owner_id::text,true);
 perform public.manage_client('revoke',deputy);
 perform set_config('request.jwt.claim.sub',deputy::text,true);
 begin perform public.manage_client('block',client); raise exception 'Revoked deputy retained access'; exception when insufficient_privilege then null; end;
 perform set_config('request.jwt.claim.sub',owner_id::text,true);
 perform public.manage_client('grant',deputy);
 perform public.manage_client('block',deputy);
 perform public.manage_client('unblock',deputy);
 assert public.manage_client('status',deputy)->>'role'='client';
end $$;
reset role;
do $$ begin
 assert (select banned_until='2021-01-01' from auth.users where id='00000000-0000-0000-0000-000000000003');
 assert (select count(*) from public.admin_events where operation='notify')=2;
 assert not has_function_privilege('anon','public.manage_client(text,uuid,text,uuid)','EXECUTE');
end $$;
rollback;
