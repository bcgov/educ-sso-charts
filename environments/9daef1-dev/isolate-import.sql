-- Apply only to the staging database while all staging Keycloak replicas are stopped.
-- Preserve the original import archive for a later, explicitly approved integration rehearsal.
BEGIN;
UPDATE realm_attribute SET value='https://sso-keycloak-9daef1-dev.apps.silver.devops.gov.bc.ca/auth' WHERE name='frontendUrl';
UPDATE identity_provider SET enabled=false;
UPDATE client SET enabled=false WHERE client_id NOT IN ('account','account-console','admin-cli','broker','realm-management','security-admin-console') AND id NOT IN (SELECT master_admin_client FROM realm WHERE master_admin_client IS NOT NULL);
UPDATE client SET root_url=replace(root_url,'https://soam-dev.apps.silver.devops.gov.bc.ca','https://sso-keycloak-9daef1-dev.apps.silver.devops.gov.bc.ca'),base_url=replace(base_url,'https://soam-dev.apps.silver.devops.gov.bc.ca','https://sso-keycloak-9daef1-dev.apps.silver.devops.gov.bc.ca'),management_url=replace(management_url,'https://soam-dev.apps.silver.devops.gov.bc.ca','https://sso-keycloak-9daef1-dev.apps.silver.devops.gov.bc.ca');
UPDATE redirect_uris SET value=replace(value,'https://soam-dev.apps.silver.devops.gov.bc.ca','https://sso-keycloak-9daef1-dev.apps.silver.devops.gov.bc.ca');
UPDATE web_origins SET value=replace(value,'https://soam-dev.apps.silver.devops.gov.bc.ca','https://sso-keycloak-9daef1-dev.apps.silver.devops.gov.bc.ca');
UPDATE client_attributes SET value=replace(value,'https://soam-dev.apps.silver.devops.gov.bc.ca','https://sso-keycloak-9daef1-dev.apps.silver.devops.gov.bc.ca') WHERE value LIKE '%https://soam-dev.apps.silver.devops.gov.bc.ca%';
DELETE FROM realm_smtp_config;
DELETE FROM realm_events_listeners WHERE value <> 'jboss-logging';
DELETE FROM authenticator_config_entry WHERE name='defaultProvider';
DELETE FROM offline_client_session;
DELETE FROM offline_user_session;
DELETE FROM client_node_registrations;
COMMIT;
SELECT 'Enabled external identity providers',count(*) FROM identity_provider WHERE enabled;
SELECT 'Enabled application clients',count(*) FROM client WHERE enabled AND client_id NOT IN ('account','account-console','admin-cli','broker','realm-management','security-admin-console') AND id NOT IN (SELECT master_admin_client FROM realm WHERE master_admin_client IS NOT NULL);
SELECT 'SMTP settings',count(*) FROM realm_smtp_config;
SELECT 'Realm frontend URLs',name,count(*) FROM realm_attribute WHERE name='frontendUrl' AND value='https://sso-keycloak-9daef1-dev.apps.silver.devops.gov.bc.ca/auth' GROUP BY name;
