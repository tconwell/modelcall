-- ============================================================================
-- modelcall: Claude on Amazon Bedrock, Google Cloud Vertex AI and Microsoft
-- Foundry as model profile providers (milestone 6).
-- ============================================================================

ALTER TABLE mod.models DROP CONSTRAINT models_provider_check;
ALTER TABLE mod.models ADD CONSTRAINT models_provider_check
    CHECK (provider IN ('anthropic', 'bedrock', 'vertex', 'foundry', 'openai', 'fake'));
COMMENT ON COLUMN mod.models.provider IS
    'anthropic | bedrock | vertex | foundry (Claude, first-party or on a cloud platform) | openai (any OpenAI-compatible endpoint via params.base_url) | fake (tests)';

-- Platform credentials never belong in a profile either.
CREATE OR REPLACE FUNCTION mod._models_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.params ?| ARRAY['api_key', 'apiKey', 'token', 'secret', 'password', 'access_token', 'credentials',
                            'aws_access_key', 'aws_secret_key', 'aws_session_token', 'aws_access_key_id',
                            'aws_secret_access_key'] THEN
        RAISE EXCEPTION 'mod.models must not contain secrets'
            USING HINT = 'Put credentials in the engine environment (or the platform''s credential chain) and set params.api_key_env to a variable name where a key is needed.';
    END IF;
    IF TG_OP = 'UPDATE' AND (NEW.provider, NEW.model, NEW.params) IS DISTINCT FROM (OLD.provider, OLD.model, OLD.params) THEN
        NEW.version    := OLD.version + 1;
        NEW.updated_at := now();
    END IF;
    RETURN NEW;
END $$;

-- Lets `modelcall doctor` report the schema version to any modelcall role.
GRANT SELECT ON mod.migrations TO modelcall_user, modelcall_engine;

INSERT INTO mod.migrations (id) VALUES ('0006_providers');
