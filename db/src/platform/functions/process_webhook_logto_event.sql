-- db/src/platform/functions/process_webhook_logto_event.sql
-- Internal shared ingestion helper for Logto webhook events.
-- Invoked only by owner-owned SECURITY DEFINER RPCs:
--   * api_v1_platform.webhook_logto(jsonb)           (external APISIX-verified webhook)
--   * api_v1_platform.rpc_replay_webhook_event(uuid) (super-admin replay)
-- Not executable by PUBLIC or API roles (enforced inline and in 99_function_exec_acls.sql).

CREATE OR REPLACE FUNCTION platform.process_webhook_logto_event(p_payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = platform, ext, pg_temp
AS $$
DECLARE
    v_event  text := p_payload->>'event';
    v_log_id uuid;
    v_failed boolean := false;
BEGIN
    -- Persist incoming event (logging failure must not abort ingestion)
    BEGIN
        INSERT INTO webhook_event_log (hook_id, event, logto_created, payload)
        VALUES (p_payload->>'hookId', v_event, logto_ts(p_payload->>'createdAt'), p_payload)
        RETURNING id INTO v_log_id;
    EXCEPTION WHEN OTHERS THEN
        v_log_id := NULL;
    END;

    CASE v_event
        WHEN 'PostSignIn' THEN
            -- Isolate login log failure so caller can observe degraded=true without retry storms
            BEGIN
                PERFORM sync_login_log_write(p_payload);
            EXCEPTION WHEN OTHERS THEN
                v_failed := true;
                IF v_log_id IS NOT NULL THEN
                    UPDATE webhook_event_log
                       SET result = 'error', error = SQLERRM
                     WHERE id = v_log_id;
                END IF;
            END;
        ELSE
            IF v_log_id IS NOT NULL THEN
                UPDATE webhook_event_log SET result = 'ignored' WHERE id = v_log_id;
            END IF;
    END CASE;

    IF v_log_id IS NOT NULL AND NOT v_failed
       AND NOT EXISTS (SELECT 1 FROM webhook_event_log WHERE id = v_log_id AND result <> 'received') THEN
        UPDATE webhook_event_log SET result = 'success' WHERE id = v_log_id;
    END IF;

    -- ok reflects transport acceptance; degraded/ignored expose real processing state
    RETURN jsonb_build_object(
        'ok', true,
        'degraded', v_failed,
        'ignored', v_event IS DISTINCT FROM 'PostSignIn'
    );
EXCEPTION
    WHEN OTHERS THEN
        BEGIN
            -- Outer exception rolls back the earlier INSERT, so re-insert error row
            INSERT INTO webhook_event_log (hook_id, event, logto_created, payload, result, error)
            VALUES (p_payload->>'hookId', v_event, logto_ts(p_payload->>'createdAt'), p_payload, 'error', SQLERRM);
        EXCEPTION WHEN OTHERS THEN
            NULL;
        END;
        -- Do not leak SQLERRM back to external callers; details stay in webhook_event_log.error
        RETURN jsonb_build_object('ok', false, 'error', 'internal error');
END;
$$;

COMMENT ON FUNCTION platform.process_webhook_logto_event(jsonb) IS
    'Internal webhook event processor shared by webhook_logto and rpc_replay_webhook_event (not callable by API roles)';

REVOKE EXECUTE ON FUNCTION platform.process_webhook_logto_event(jsonb) FROM PUBLIC;
