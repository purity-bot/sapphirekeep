-- migration 0017 · 3.24.4 · the Alpha build opens with an invite code
-- The Alpha build now shows a door until a code from the artist has been checked: the tester types or clicks their code, makes
-- their account, and the code is used up (alpha_redeem, unchanged). Before an account exists, the door asks the server whether a
-- code can still be used. alpha_check() answers only that, by the code's fingerprint: 'open', 'used', 'revoked', 'expired' or
-- 'no_code'. It changes nothing and tells nothing about who used a code. A code is 12 random hex digits (48 bits), so guessing
-- one by asking over and over is not practical.
create or replace function public.alpha_check(code text) returns text language plpgsql stable security definer set search_path = public as $$
declare r public.alpha_codes;
begin
  if code is null or length(btrim(code)) not between 8 and 40 then return 'no_code'; end if;
  select * into r from public.alpha_codes where code_hash = encode(sha256(convert_to(upper(btrim(code)), 'UTF8')), 'hex');
  if not found then return 'no_code'; end if;
  if r.status in ('used', 'revoked') then return r.status; end if;
  if r.expires_at < now() then return 'expired'; end if;
  return 'open';
end $$;
revoke execute on function public.alpha_check(text) from public;
grant execute on function public.alpha_check(text) to anon, authenticated;

insert into public.sk_migrations (version, name) values ('0017', 'v3_24_4_alpha_door') on conflict (version) do nothing;
