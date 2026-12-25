-- Connectify 0003: the first words a username, a name, a bio or a group title cannot
-- contain. Compared after folding (lowercase, no accents, no digits or symbols), so
-- each one is written that way. The admin panel adds and removes them later.

insert into public.banned_terms (term) values
  ('admin'), ('moderador'), ('moderator'), ('soporte'), ('support'), ('connectify'),
  ('porn'), ('porno'), ('xxx'), ('nude'), ('nudes'), ('desnud'), ('sexo'), ('sexcam'), ('escort'), ('onlyfans'),
  ('puta'), ('puto'), ('zorra'), ('verga'), ('polla'), ('pene'), ('vagina'), ('cono'), ('culo'), ('mierda'), ('maricon'),
  ('fuck'), ('shit'), ('bitch'), ('cunt'), ('dick'), ('pussy'), ('whore'), ('slut'), ('nigger'), ('nigga'), ('faggot'), ('retard'),
  ('nazi'), ('hitler'), ('violar'), ('violador'), ('rape'), ('rapist'), ('pedofil'), ('pedophil'), ('childporn'), ('lolita'),
  ('suicid'), ('terrorist'), ('terrorista')
on conflict (term) do nothing;
