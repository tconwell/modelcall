-- The project is now called modelcall. The schema stays mod.
--
-- Migrations 0001-0016 create the new names directly, so on a fresh install this
-- migration finds nothing to do. On a database installed under the old name it:
--
--   1. renames the roles modus_user, modus_admin, modus_reviewer, modus_engine and
--      modus_agent to modelcall_*. Grants and memberships follow a renamed role.
--      Roles are shared by every database of a cluster: when another database
--      there has installed modelcall since, the new role already exists. It is
--      dropped first if nothing depends on it; otherwise the two are linked
--      (the new role is granted the old one, and the old one's members the new).
--   2. rewrites every function in mod whose body still uses the old name: role
--      names, notification channels, trigger names and messages.
--   3. recreates the triggers that attached tasks and watched checks put on your
--      tables, whose names and transition tables used the old prefix.
--   4. updates the schema's comment and the comments of attached side tables.
--
-- Login roles you created yourself (such as modus_engine_login) keep their names.
-- Every database that had the old install needs this migration: run
-- `modelcall migrate` against each.

DO $$
DECLARE
    suffix  text;
    old     text;
    new     text;
    m       record;
BEGIN
    FOREACH suffix IN ARRAY ARRAY['user', 'admin', 'reviewer', 'engine', 'agent'] LOOP
        old := 'modus_' || suffix;
        new := 'modelcall_' || suffix;
        CONTINUE WHEN NOT EXISTS (SELECT FROM pg_roles WHERE rolname = old);

        IF EXISTS (SELECT FROM pg_roles WHERE rolname = new) THEN
            BEGIN
                EXECUTE format('DROP ROLE %I', new);
            EXCEPTION WHEN dependent_objects_still_exist OR insufficient_privilege THEN
                EXECUTE format('GRANT %I TO %I', old, new);
                FOR m IN
                    SELECT r.rolname
                      FROM pg_auth_members a JOIN pg_roles r ON r.oid = a.member
                     WHERE a.roleid = (SELECT oid FROM pg_roles WHERE rolname = old)
                       AND r.rolname <> new
                LOOP
                    IF NOT pg_has_role(m.rolname, new, 'MEMBER') THEN
                        EXECUTE format('GRANT %I TO %I', new, m.rolname);
                    END IF;
                END LOOP;
                RAISE NOTICE 'role % exists alongside %: granted % to %, and % to its members. '
                             'Drop % once no database uses it.', new, old, old, new, new, old;
                CONTINUE;
            END;
        END IF;

        EXECUTE format('ALTER ROLE %I RENAME TO %I', old, new);
    END LOOP;
END $$;

DO $$
DECLARE
    f       record;
    def     text;
    super   boolean := (SELECT rolsuper FROM pg_roles WHERE rolname = current_user);
BEGIN
    FOR f IN
        SELECT p.oid, p.oid::regprocedure AS sig, l.lanpltrusted
          FROM pg_proc p JOIN pg_language l ON l.oid = p.prolang
         WHERE p.pronamespace = 'mod'::regnamespace
           AND p.prokind IN ('f', 'p')
           AND p.prosrc ~* 'modus'
    LOOP
        IF NOT f.lanpltrusted AND NOT super THEN
            -- The plpython3u bridge: only a superuser may replace it, and only its messages changed.
            RAISE NOTICE '% still names the old project in its messages; rerun modelcall install-bridge to replace it',
                         f.sig;
            CONTINUE;
        END IF;
        def := pg_get_functiondef(f.oid);
        def := replace(replace(replace(def, 'MODUS', 'MODELCALL'), 'Modus', 'modelcall'), 'modus', 'modelcall');
        EXECUTE def;
    END LOOP;
END $$;

DO $$
DECLARE
    t       record;
    def     text;
BEGIN
    FOR t IN
        SELECT tg.oid, tg.tgname, tg.tgrelid::regclass AS rel
          FROM pg_trigger tg
         WHERE NOT tg.tgisinternal
           AND tg.tgname LIKE 'modus\_%'
           AND tg.tgfoid IN (SELECT p.oid FROM pg_proc p WHERE p.pronamespace = 'mod'::regnamespace)
    LOOP
        def := pg_get_triggerdef(t.oid);
        def := regexp_replace(def, '^CREATE TRIGGER \S+',
                              'CREATE TRIGGER ' || quote_ident('modelcall' || substr(t.tgname, 6)));
        def := replace(replace(def, 'modus_rows', 'modelcall_rows'), 'modus_old', 'modelcall_old');
        EXECUTE format('DROP TRIGGER %I ON %s', t.tgname, t.rel);
        EXECUTE def;
    END LOOP;
END $$;

COMMENT ON SCHEMA mod IS 'modelcall: AI functions, tasks and the inference ledger';

DO $$
DECLARE
    s       record;
BEGIN
    FOR s IN
        SELECT d.objoid::regclass AS rel, d.description
          FROM pg_description d
         WHERE d.classoid = 'pg_class'::regclass AND d.objsubid = 0
           AND d.description LIKE 'Modus results of task %'
    LOOP
        BEGIN
            EXECUTE format('COMMENT ON TABLE %s IS %L', s.rel, 'modelcall' || substr(s.description, 6));
        EXCEPTION WHEN insufficient_privilege THEN
            RAISE NOTICE 'could not update the comment of % (not its owner); it still names the old project', s.rel;
        END;
    END LOOP;
END $$;

INSERT INTO mod.migrations (id) VALUES ('0017_rename_to_modelcall');
