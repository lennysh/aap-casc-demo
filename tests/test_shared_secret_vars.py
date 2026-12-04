"""Secret placeholders shared by different objects: exports name secrets
<prefix>_<type>_<sanitize(name)>_<field>, so objects whose names sanitize the same
("RH Insights", "RH-Insights") get the same variable and one would get the other's secret."""

import pytest

from conftest import requires_version
from test_import_load import failed, ok

VAR = "vault_controller_credentials_rh_insights_client_secret"

CRED = """\
controller_credentials:
  - name: "{name}"
    organization: {org}
    credential_type: Insights
    inputs:
      client_id: {client_id}
      client_secret: "{{{{ {var} }}}}"
"""


def cred(name, org="Default", client_id="a", var=VAR):
    return CRED.format(name=name, org=org, client_id=client_id, var=var)


def secrets(*names):
    return "".join("%s: s3cret\n" % n for n in names)


def shared(result):
    return {e["variable"]: e for e in result.prepare.get("shared_secret_vars") or []}


@pytest.mark.parametrize("ver", [pytest.param(v, marks=requires_version(v)) for v in ("2.6", "2.4")])
def test_different_names_same_placeholder_fails(make_ws, run_import_load, ver):
    ws = make_ws({
        "common/secrets.yml": secrets(VAR),
        "common/controller_credentials.d/RH Insights.yml": cred("RH Insights"),
        "common/controller_credentials.d/RH-Insights.yml": cred("RH-Insights", client_id="b"),
    })
    r = failed(run_import_load(ws, ver))
    assert "1 vault variable(s) are shared by different objects because their names map to the same export placeholder" in r.failure
    assert "  %s\n" % VAR in r.failure
    assert ("controller_credentials [name=RH Insights, organization=Default, credential_type=Insights]"
            "  common/controller_credentials.d/RH Insights.yml") in r.failure
    assert ("controller_credentials [name=RH-Insights, organization=Default, credential_type=Insights]"
            "  common/controller_credentials.d/RH-Insights.yml") in r.failure
    assert "--allow-duplicates" in r.failure
    assert "s3cret" not in r.failure
    entry = shared(r)[VAR]
    assert entry["severity"] == "error"
    assert [o["file"] for o in entry["objects"]] == [
        "common/controller_credentials.d/RH Insights.yml", "common/controller_credentials.d/RH-Insights.yml"]
    assert r.preflight is None  # stopped before loading


def test_same_name_two_orgs_warns(make_ws, run_import_load):
    ws = make_ws({
        "common/secrets.yml": secrets(VAR),
        "common/a.yml": cred("RH Insights", org="Default"),
        "env/imports/b.yml": cred("RH Insights", org="Other"),
    })
    r = ok(run_import_load(ws, "2.6"))
    assert "1 vault variable(s) are shared by different objects with the same name" in r.warnings
    assert "organization=Other" in r.warnings and "env/imports/b.yml" in r.warnings
    assert shared(r)[VAR]["severity"] == "warning"


def test_user_chosen_shared_variable_is_not_flagged(make_ws, run_import_load):
    ws = make_ws({
        "common/secrets.yml": secrets("vault_svc_password"),
        "common/a.yml": cred("RH Insights", var="vault_svc_password"),
        "common/b.yml": cred("RH-Insights", var="vault_svc_password"),
    })
    r = ok(run_import_load(ws, "2.6"))
    assert "vault variable(s)" not in r.warnings
    assert r.prepare["shared_secret_vars"] == []


def test_unsafe_references_are_ignored(make_ws, run_import_load):
    ws = make_ws({
        "common/a.yml": cred("RH Insights").replace('"{{ %s }}"' % VAR, "!unsafe '{{ %s }}'" % VAR),
        "common/b.yml": cred("RH-Insights").replace('"{{ %s }}"' % VAR, "!unsafe '{{ %s }}'" % VAR),
    })
    r = ok(run_import_load(ws, "2.6"))
    assert r.prepare["shared_secret_vars"] == []
    assert r.vars["controller_credentials"][0]["inputs"]["client_secret"] == "{{ %s }}" % VAR


def test_allow_duplicates_turns_it_into_a_warning(make_ws, run_import_load):
    ws = make_ws({
        "common/secrets.yml": secrets(VAR),
        "common/a.yml": cred("RH Insights"),
        "common/b.yml": cred("RH-Insights"),
    })
    r = ok(run_import_load(ws, "2.6", extra_vars={"import_export_allow_duplicates": True}))
    assert "because their names map to the same export placeholder" in r.warnings
    assert shared(r)[VAR]["severity"] == "warning"


NOTIFICATION = """\
controller_notifications:
  - name: RH-Insights
    organization: Default
    notification_type: email
    notification_configuration:
      password: "{{ %s }}"
""" % VAR


@requires_version("2.6")
def test_tags_excluding_one_of_the_pair(make_ws, run_import_load):
    ws = make_ws({
        "common/secrets.yml": secrets(VAR),
        "common/a.yml": cred("RH Insights"),
        "common/b.yml": NOTIFICATION,
    })
    failed(run_import_load(ws, "2.6"))  # both loaded: different types still collide
    r = ok(run_import_load(ws, "2.6", tags=["controller_credentials"]))
    assert r.prepare["shared_secret_vars"] == []


@requires_version("2.6")
def test_files_excluding_one_of_the_pair(make_ws, run_import_load):
    ws = make_ws({
        "common/secrets.yml": secrets(VAR),
        "common/a.yml": cred("RH Insights"),
        "common/b.yml": cred("RH-Insights"),
    })
    r = ok(run_import_load(ws, "2.6", extra_vars={"import_export_only_files": [str(ws / "common/a.yml")]}))
    assert r.prepare["shared_secret_vars"] == []


def test_custom_prefix(make_ws, run_import_load):
    var = "mysecrets_controller_credentials_rh_insights_client_secret"
    ws = make_ws({
        "common/secrets.yml": secrets(var, VAR),
        "common/a.yml": cred("RH Insights", var=var),
        "common/b.yml": cred("RH-Insights", var=var),
    })
    r = failed(run_import_load(ws, "2.6", extra_vars={"secrets_as_variables_prefix": "mysecrets"}))
    assert "  %s\n" % var in r.failure
    # With the custom prefix, vault_* names are not placeholders.
    make_ws({"common/a.yml": cred("RH Insights"), "common/b.yml": cred("RH-Insights")})  # same workspace
    r = ok(run_import_load(ws, "2.6", extra_vars={"secrets_as_variables_prefix": "mysecrets"}))
    assert r.prepare["shared_secret_vars"] == []


def test_nested_references_and_filters(make_ws, run_import_load):
    var = "vault_controller_notifications_ops_alerts_headers_token"
    ws = make_ws({
        "common/secrets.yml": secrets(var),
        "common/n.yml": """\
            controller_notifications:
              - name: Ops Alerts
                organization: Default
                notification_type: webhook
                notification_configuration:
                  headers:
                    - token: "Bearer {{ %s | default(omit) }}"
              - name: ops.alerts
                organization: Default
                notification_type: webhook
                notification_configuration:
                  headers: {nested: {deeper: ["{{- %s|string -}}"]}}
            """ % (var, var),
    })
    r = failed(run_import_load(ws, "2.6"))
    assert "  %s\n" % var in r.failure
    assert "[name=Ops Alerts, organization=Default]" in r.failure
    assert "[name=ops.alerts, organization=Default]" in r.failure


@requires_version("2.6")
def test_users_under_aap_user_accounts(make_ws, run_import_load):
    var = "vault_gateway_users_j_doe_password"
    ws = make_ws({
        "common/secrets.yml": secrets(var),
        "common/aap_user_accounts.d/users.yml": """\
            aap_user_accounts:
              - username: J.Doe
                password: "{{ %s }}"
              - username: j-doe
                password: "{{ %s }}"
            """ % (var, var),
    })
    r = failed(run_import_load(ws, "2.6"))
    assert "aap_user_accounts [username=J.Doe]  common/aap_user_accounts.d/users.yml" in r.failure
    assert "aap_user_accounts [username=j-doe]  common/aap_user_accounts.d/users.yml" in r.failure
