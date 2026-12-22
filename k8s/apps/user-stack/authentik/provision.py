"""Declare one user in authentik, then email them a setup link once.

Writes the user's blueprint, user-<username>, into authentik's database, where
authentik applies it whenever its content changes. A user who has never signed
in and hasn't been mailed yet gets a link to choose a password, and is marked
so it's sent once. Safe to run any number of times.
"""

import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone

API = "http://authentik-server.authentik.svc.cluster.local/api/v3"
SETUP_STAGE = "guenivir-account-setup"
SENT_MARK = "guenivir/setup-email-sent"
LINK_VALIDITY = "days=3"

username = os.environ["AUTHENTIK_USERNAME"]
name = os.environ["AUTHENTIK_NAME"]
email = os.environ["AUTHENTIK_EMAIL"]
groups = [g.strip() for g in os.environ["AUTHENTIK_GROUPS"].split(",") if g.strip()]
# authentik builds the emailed link from the request's host, so requests
# present the URL people use rather than the in-cluster Service's name.
public_host = urllib.parse.urlsplit(os.environ["AUTHENTIK_URL"]).netloc
headers = {
    "Authorization": f"Bearer {os.environ['AUTHENTIK_TOKEN']}",
    "Host": public_host,
    "X-Forwarded-Proto": "https",
    "Accept": "application/json",
    "Content-Type": "application/json",
}


def call(method, path, body=None):
    request = urllib.request.Request(
        API + path,
        method=method,
        headers=headers,
        data=None if body is None else json.dumps(body).encode(),
    )
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            raw = response.read()
    except urllib.error.HTTPError as error:
        sys.exit(f"{method} {path}: {error.code} {error.read().decode()[:500]}")
    return json.loads(raw) if raw else None


def query(path, **params):
    return call("GET", f"{path}?{urllib.parse.urlencode(params)}")["results"]


def blueprint():
    # JSON strings are valid YAML scalars, which keeps the values quoted.
    group_refs = "".join(
        f"\n        - !Find [authentik_core.group, [name, {json.dumps(g)}]]" for g in groups
    )
    return f"""version: 1
metadata:
  name: {json.dumps("user-" + username)}
entries:
  - model: authentik_core.user
    identifiers:
      username: {json.dumps(username)}
    attrs:
      name: {json.dumps(name)}
      email: {json.dumps(email)}
      type: internal
      groups:{group_refs}
"""


# The user's blueprint. Applied when new or changed, or when the last apply
# didn't succeed.
content = blueprint()
existing = query("/managed/blueprints/", name=f"user-{username}")
if not existing:
    instance = call(
        "POST",
        "/managed/blueprints/",
        {"name": f"user-{username}", "path": "", "content": content, "enabled": True},
    )
    print(f"created blueprint user-{username}")
else:
    instance = existing[0]
    # authentik stores the content without its trailing newline.
    if instance["content"].strip() != content.strip():
        instance = call(
            "PATCH", f"/managed/blueprints/{instance['pk']}/", {"content": content}
        )
        print(f"updated blueprint user-{username}")
if not existing or instance["status"] in ("unknown", "error"):
    pk = instance["pk"]
    call("POST", f"/managed/blueprints/{pk}/apply/")
    print(f"applying blueprint user-{username}")
    # authentik's worker applies it in the background.
    deadline = time.monotonic() + 120
    while instance["status"] != "successful":
        if time.monotonic() > deadline:
            # Fails the Job, so KubeJobFailed reports it if it keeps failing.
            sys.exit(f"blueprint user-{username} isn't applied; see Customization > Blueprints")
        time.sleep(5)
        instance = call("GET", f"/managed/blueprints/{pk}/")

# The setup email, once.
users = query("/core/users/", username=username, include_groups="false")
if not users:
    sys.exit(f"user {username} is missing although its blueprint applied")
user = users[0]
attributes = user.get("attributes") or {}
if user["last_login"] is not None or SENT_MARK in attributes:
    print(f"{username} is set up")
    sys.exit(0)
stages = query("/stages/email/", name=SETUP_STAGE)
if not stages:
    sys.exit(f"email stage {SETUP_STAGE} is missing; is the Guenivir - Base blueprint applied?")
call(
    "POST",
    f"/core/users/{user['pk']}/recovery_email/",
    {"email_stage": stages[0]["pk"], "token_duration": LINK_VALIDITY},
)
attributes[SENT_MARK] = datetime.now(timezone.utc).isoformat()
call("PATCH", f"/core/users/{user['pk']}/", {"attributes": attributes})
print(f"sent {username} their setup email")
