DO $pgstack_install$
DECLARE
  legacy_trigger record;
  rpc_grant record;
BEGIN
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('pgstack:context-trigger-setup'));

  -- Drop legacy Bemi parent triggers. PostgreSQL removes their partition clones.
  FOR legacy_trigger IN
    SELECT namespace.nspname, relation.relname, installed.tgname
    FROM pg_catalog.pg_trigger AS installed
    JOIN pg_catalog.pg_proc AS handler ON handler.oid = installed.tgfoid
    JOIN pg_catalog.pg_class AS relation ON relation.oid = installed.tgrelid
    JOIN pg_catalog.pg_namespace AS namespace ON namespace.oid = relation.relnamespace
    WHERE handler.proname = '_bemi_pass_sb_context_func'
      AND NOT installed.tgisinternal AND installed.tgparentid = 0 AND (installed.tgtype & 1) = 1
  LOOP
    EXECUTE pg_catalog.format('DROP TRIGGER %I ON %I.%I',
      legacy_trigger.tgname, legacy_trigger.nspname, legacy_trigger.relname);
  END LOOP;

  DROP PROCEDURE IF EXISTS public._bemi_create_triggers();

  CREATE OR REPLACE FUNCTION public.pgstack_set_context(context text)
  RETURNS text
  LANGUAGE plpgsql SET search_path = pg_catalog AS $rpc$
  BEGIN
    PERFORM set_config('pgstack.context', context, false);
    RETURN context;
  END;
  $rpc$;

  -- Keep the existing bemi_set_context RPC as is; the trigger still reads bemi.context.
  IF pg_catalog.to_regprocedure('public.bemi_set_context(text)') IS NOT NULL THEN
    -- Match its EXECUTE grants, including a revoked default PUBLIC grant.
    FOR rpc_grant IN
      SELECT DISTINCT acl.grantee
      FROM pg_catalog.pg_proc rpc
      CROSS JOIN LATERAL pg_catalog.aclexplode(
        COALESCE(rpc.proacl, pg_catalog.acldefault('f', rpc.proowner))
      ) acl
      WHERE rpc.oid = 'public.pgstack_set_context(text)'::pg_catalog.regprocedure
        AND acl.grantee <> rpc.proowner
    LOOP
      EXECUTE pg_catalog.format('REVOKE EXECUTE ON FUNCTION public.pgstack_set_context(text) FROM %s',
        CASE WHEN rpc_grant.grantee = 0 THEN 'PUBLIC'
             ELSE pg_catalog.quote_ident(pg_catalog.pg_get_userbyid(rpc_grant.grantee)) END);
    END LOOP;

    FOR rpc_grant IN
      SELECT acl.grantee, bool_or(acl.is_grantable) AS is_grantable
      FROM pg_catalog.pg_proc rpc
      CROSS JOIN LATERAL pg_catalog.aclexplode(
        COALESCE(rpc.proacl, pg_catalog.acldefault('f', rpc.proowner))
      ) acl
      WHERE rpc.oid = 'public.bemi_set_context(text)'::pg_catalog.regprocedure
        AND acl.privilege_type = 'EXECUTE'
      GROUP BY acl.grantee
    LOOP
      EXECUTE pg_catalog.format('GRANT EXECUTE ON FUNCTION public.pgstack_set_context(text) TO %s%s',
        CASE WHEN rpc_grant.grantee = 0 THEN 'PUBLIC'
             ELSE pg_catalog.quote_ident(pg_catalog.pg_get_userbyid(rpc_grant.grantee)) END,
        CASE WHEN rpc_grant.is_grantable AND rpc_grant.grantee <> 0 THEN ' WITH GRANT OPTION' ELSE '' END);
    END LOOP;
  END IF;

  CREATE OR REPLACE FUNCTION public._pgstack_supabase_row_trigger_func()
    RETURNS TRIGGER
  AS $$
  DECLARE
    metadata TEXT;
  BEGIN
    metadata := COALESCE(
      NULLIF(current_setting('pgstack.context', true), ''),
      NULLIF(current_setting('bemi.context', true), '')
    );
    IF metadata IS NOT NULL THEN
      PERFORM pg_logical_emit_message(true, '_pgstack', metadata);
    END IF;

    IF TG_LEVEL = 'STATEMENT' THEN
      RETURN NULL;
    END IF;
    IF (TG_OP = 'DELETE') THEN
      RETURN OLD;
    ELSE
      RETURN NEW;
    END IF;
  END;
  $$ LANGUAGE plpgsql SET search_path = pg_catalog;

  CREATE OR REPLACE PROCEDURE public._pgstack_supabase_create_triggers()
  LANGUAGE plpgsql SET search_path = pg_catalog AS $procedure$
  DECLARE
    target record;
  BEGIN
    FOR target IN
      SELECT relation.oid, namespace.nspname AS schemaname, relation.relname AS tablename,
        relation.relispartition AS is_partition
      FROM pg_class AS relation
      JOIN pg_namespace AS namespace ON namespace.oid = relation.relnamespace
      WHERE namespace.nspname NOT IN ('information_schema', 'pg_catalog')
        AND namespace.nspname NOT LIKE 'pg_toast%' AND namespace.nspname NOT LIKE 'pg_temp_%'
        AND relation.relkind IN ('r', 'p')
      ORDER BY (SELECT count(*) FROM pg_partition_ancestors(relation.oid)), relation.oid
    LOOP
      BEGIN
        -- A parent trigger may already have attached a trigger to this partition.
        IF NOT EXISTS (
          SELECT 1
          FROM pg_trigger AS installed
          JOIN pg_proc AS handler ON handler.oid = installed.tgfoid
          WHERE (installed.tgtype & 1) = 1
            AND handler.proname = '_pgstack_supabase_row_trigger_func'
            AND (installed.tgrelid = target.oid OR installed.tgrelid IN (
              SELECT relid FROM pg_partition_tree(target.oid)
            ))
        ) THEN
          EXECUTE format(
            'CREATE TRIGGER _pgstack_supabase_context_row
             BEFORE INSERT OR UPDATE OR DELETE ON %I.%I FOR EACH ROW
             EXECUTE FUNCTION public._pgstack_supabase_row_trigger_func()',
            target.schemaname, target.tablename
          );
        END IF;
        -- Statement triggers are not cloned to partitions, so only cover non-partition tables.
        IF NOT target.is_partition AND NOT EXISTS (
          SELECT 1 FROM pg_trigger WHERE tgrelid = target.oid AND tgname = '_pgstack_context_truncate'
        ) THEN
          EXECUTE format(
            'CREATE TRIGGER _pgstack_context_truncate
             BEFORE TRUNCATE ON %I.%I FOR EACH STATEMENT
             EXECUTE FUNCTION public._pgstack_supabase_row_trigger_func()',
            target.schemaname, target.tablename
          );
        END IF;
      EXCEPTION WHEN insufficient_privilege OR wrong_object_type OR lock_not_available OR undefined_table OR duplicate_object THEN
        RAISE NOTICE 'Cannot install PgStack context trigger on %.%: %', target.schemaname, target.tablename, SQLERRM;
      END;
    END LOOP;
  END;
  $procedure$;

  CALL public._pgstack_supabase_create_triggers();
END;
$pgstack_install$;
