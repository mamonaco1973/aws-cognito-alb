"""
web.py — the notes-web-alb function: the page and the sign-in plumbing.

Routes (the ALB listener rules decide which need a session):

    GET /, /index.html  the notes page           signed in (redirect)
    GET /whoami         what the ALB sent        signed in (401)
    GET /logout         end the session          public
    GET /signed-out     "you are signed out"     public
    GET /favicon.ico    icon                     public

This function's target group has multi-value headers turned on, because
/logout must expire more than one cookie. With that setting the ALB sends
"multiValueHeaders" in the event and expects "multiValueHeaders" back.
"""

import base64
import json
import os
import time
import urllib.parse

import alb_auth

HERE = os.path.dirname(os.path.abspath(__file__))
STATIC = os.path.join(HERE, "static")

APP_URL = os.environ.get("APP_URL", "")
COGNITO_DOMAIN = os.environ.get("COGNITO_DOMAIN", "")
COGNITO_CLIENT_ID = os.environ.get("COGNITO_CLIENT_ID", "")

# The ALB keeps the session in AWSELBAuthSessionCookie-0, -1, ... (it splits
# the cookie into shards past 4 KB). Expiring a few shards covers them all.
SESSION_COOKIE_SHARDS = 4


def _read(name: str, binary: bool = False):
    with open(os.path.join(STATIC, name), "rb" if binary else "r") as f:
        return f.read()


def _resp(status: int, body: str = "", content_type: str = "text/html; charset=utf-8",
          extra: dict | None = None, b64: bool = False) -> dict:
    headers = {
        "Content-Type": [content_type],
        "Cache-Control": ["no-store"],
    }
    for k, v in (extra or {}).items():
        headers[k] = v if isinstance(v, list) else [v]
    return {
        "statusCode": status,
        "multiValueHeaders": headers,
        "isBase64Encoded": b64,
        "body": body,
    }


def _json(status: int, obj: dict) -> dict:
    return _resp(status, json.dumps(obj, indent=2, default=str), "application/json")


# ------------------------------------------------------------------------------
# Routes
# ------------------------------------------------------------------------------

def _page(event):
    return _resp(200, _read("index.html"))


def _signed_out(event):
    return _resp(200, _read("signed-out.html"))


def _favicon(event):
    data = base64.b64encode(_read("favicon.ico", binary=True)).decode("ascii")
    return _resp(200, data, "image/x-icon", b64=True)


def _whoami(event):
    """Show what the ALB passed in, after checking its signature."""
    try:
        verified = alb_auth.verify(event)
    except alb_auth.AuthError as exc:
        return _json(401, {"error": f"Unauthorized: {exc}"})

    headers = alb_auth.headers_of(event)
    claims = verified["claims"]
    exp = claims.get("exp")

    return _json(200, {
        "signed_in_as": claims.get("email") or claims.get("username"),
        "x-amzn-oidc-identity": headers.get("x-amzn-oidc-identity"),
        "x-amzn-oidc-data": {
            "jwt_header": verified["header"],
            "claims": claims,
            "signature": "valid (ES256, ALB public key for this kid)",
            "expires_in_seconds": int(exp - time.time()) if exp else None,
        },
        "x-amzn-oidc-accesstoken": {
            "present": bool(headers.get("x-amzn-oidc-accesstoken")),
            "length": len(headers.get("x-amzn-oidc-accesstoken", "")),
            "note": "the Cognito access token itself; not shown",
        },
        "x_amzn_headers_received": sorted(h for h in headers if h.startswith("x-amzn")),
    })


def _logout(event):
    """Expire the ALB session cookies, then log out of the Hosted UI too.

    Expiring only the ALB cookie would not be enough: the Hosted UI keeps
    its own session, and the next visit would sign straight back in without
    a password. Cognito's /logout ends that session and then redirects to
    the registered logout URL, /signed-out.
    """
    cookies = [
        f"AWSELBAuthSessionCookie-{i}=; Path=/; Max-Age=0; "
        "Expires=Thu, 01 Jan 1970 00:00:00 GMT; Secure; HttpOnly"
        for i in range(SESSION_COOKIE_SHARDS)
    ]
    query = urllib.parse.urlencode({
        "client_id": COGNITO_CLIENT_ID,
        "logout_uri": f"{APP_URL}/signed-out",
    })
    location = f"https://{COGNITO_DOMAIN}/logout?{query}"
    return _resp(302, "", extra={"Location": location, "Set-Cookie": cookies})


ROUTES = {
    "/": _page,
    "/index.html": _page,
    "/whoami": _whoami,
    "/logout": _logout,
    "/signed-out": _signed_out,
    "/favicon.ico": _favicon,
}


def handler(event, context):
    if event.get("httpMethod") not in ("GET", "HEAD"):
        return _json(405, {"error": "Method not allowed"})
    route = ROUTES.get(event.get("path") or "/")
    if route is None:
        return _json(404, {"error": "Not found"})
    return route(event)
