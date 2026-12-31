-- ============================================================================
-- seed · starting word lists and IQ rules (kept if you've edited them), and how to make yourself the owner.
-- Runs last, after every migration. Safe to run again.
-- ============================================================================

-- ---------- starting word lists (edit them any time in Dev tools → Comments) ----------
insert into public.moderation_terms (category, terms) values
  ('profanity', 'fuck, fucking, fucker, motherfucker, shit, shitty, bullshit, bitch, ass, asshole, bastard, dick, dickhead, cunt, piss, crap, damn, wtf, stfu, prick, twat, wanker'),
  ('insult', 'stupid, dumb, idiot, idiotic, moron, moronic, imbecile, retard, retarded, loser, trash, garbage, clown, pathetic, worthless, useless, ugly, fat, braindead, brainless, dumbass, jackass, dipshit, scum, disgusting, cringe, lame, freak, weirdo, creep, failure, joke, npc'),
  ('harassment', 'kys, kill yourself, go die, hope you die, i will kill you, ill kill you, gonna kill you, i will find you, ill find you, rape you, end you, nobody likes you, no one likes you, you should die, die in a hole, neck yourself'),
  ('hate', 'subhuman, go back to your country, should be exterminated, gas them, kill all, inferior race, your kind, vermin'),
  ('context', 'low, iq, behavior, behaviour, fr, frfr, lmao, lmfao, lol, bro, ratio, mid, washed, cope, seethe, shut, up, actual, literally, absolute, such, typical, embarrassing, l, bozo'),
  ('selfharm', 'kill myself, killing myself, end my life, ending my life, want to die, wanna die, suicidal, suicide, self harm, selfharm, cut myself, cutting myself, no reason to live, better off dead, hurt myself, not worth living'),
  ('assault', 'raped, rape, sexually assaulted, sexual assault, molested, abused me, assaulted me, groped'),
  ('minor', 'child, children, kid, kids, minor, minors, underage, preteen, toddler, schoolgirl, schoolboy, teen, 12yo, 13yo, 14yo, 15yo'),
  ('sexual', 'nude, nudes, naked, porn, sex, sexy, explicit, nsfw, xxx, sexual')
on conflict (category) do nothing;

-- ---------- starting IQ rules (edit them in Dev tools → Badges & IQ) ----------
insert into public.iq_rules (kind, points, max_points, daily_cap) values
  ('listen', 2, null, 10),
  ('rate', 2, null, 20),
  ('reply', 2, null, 30),
  ('replied', 2, null, 30),
  ('comment', 3, 3.9, 20),
  ('lyric_note', 6, null, 4),
  ('lyric_help', 6, null, 5),
  ('warm_thread', 6, null, 5),
  ('review', 8, 12.2, 3),
  ('artist_reply', 9, null, 5),
  ('streak7', 10, null, 1),
  ('remix_entry', 6, null, 2),
  ('remix_runner', 10, null, 0),
  ('remix_win', 12.2, null, 0),
  ('tip_bonus', 100, null, 1),
  ('first_comment', 6, null, 0),
  ('comments_10', 8, null, 0),
  ('comments_100', 12.2, null, 0),
  ('warning', -6, null, 0),
  ('pause', -12.2, null, 0),
  ('x_critic', 1.25, null, 0),
  ('x_creator', 1.5, null, 0),
  ('x_vip', 2, null, 0),
  ('master_at', 1000000, null, 0)
on conflict (kind) do nothing;

-- ---------- make yourself the owner ----------
-- 1. Open your site, tap Sign in under any song's comments and sign in with your email.
-- 2. Then run this line with your email:
-- insert into public.owners (user_id) select id from auth.users where email = 'you@example.com' on conflict do nothing;
