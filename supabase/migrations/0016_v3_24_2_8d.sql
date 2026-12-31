-- migration 0016 · 3.24.2 · 8D re-voiced for its new binaural panner
-- 8D now places the song with a spherical-head model (head shadow, the time difference between the ears, softer highs behind)
-- instead of the browser's HRTF panner, which crackled faintly as it moved. Its voicing changes with it: the small EQ that evened
-- out the HRTF (now 320 Hz −2 dB, Q 0.6, and +3 dB above 7 kHz) and how much louder it plays (+2.4 LU, taken back out by Match
-- loudness). hp_voicing() is the same function as before, serving the new values; nothing else changes.
create or replace function public.hp_voicing() returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v jsonb := $hp${"match":{"8d":[2.4,2.4,2.4,2.4,2.4],"shd":[0,-0.51,-0.51,-0.7,-1.65],"shdb":[0,1.36,2.93,4.38,5.52],"profile":[0,0,0,0,0]},"e8":{"xover":120,"mono":0.6,"lmF":320,"lmQ":0.6,"lmDb":-2,"hiF":7000,"hiDb":3,"room":0.35},"shd":{"t0":14,"t0b":8,"r0":1,"r0b":3,"a0":0.01,"a0p":0.035,"t1":15,"r1":0.8,"a1":0.008,"a1p":0.02,"t2":10,"t2f":16,"r2":1.5,"r2f":3,"a2":0.0015,"t3":18,"r3":1.2,"a3":0.002,"pres":0.5,"air":6,"room":0.3,"spring":0.28,"sat":0.6},"shdb":{"t0":20,"r0":2,"a0":0.02,"a0p":0.05,"t1":14,"r1":0.5,"a1":0.015,"t2":16,"t2m":8,"r2":1,"r2m":2,"a2":0.002,"t3":14,"t3h":6,"r3":0.3,"r3h":1,"a3":0.003,"tex":4,"texBase":0.3,"sat":0.5}}$hp$::jsonb;
begin
  if public.has_badge('critic') or public.alpha_ever(auth.uid()) then return v; end if;
  return jsonb_build_object('only', '8d', 'e8', v->'e8',
    'match', jsonb_build_object('8d', v->'match'->'8d', 'shd', '[0,0,0,0,0]'::jsonb, 'shdb', '[0,0,0,0,0]'::jsonb, 'profile', '[0,0,0,0,0]'::jsonb),
    'shd', (select jsonb_object_agg(k, 0) from jsonb_object_keys(v->'shd') k), 'shdb', (select jsonb_object_agg(k, 0) from jsonb_object_keys(v->'shdb') k));
end $$;
grant execute on function public.hp_voicing() to anon, authenticated;

insert into public.sk_migrations (version, name) values ('0016', 'v3_24_2_8d') on conflict (version) do nothing;
