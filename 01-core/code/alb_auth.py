"""
alb_auth.py — check the identity headers the ALB adds after a Cognito sign-in.

When a listener rule's authenticate-cognito action succeeds, the ALB adds
three headers to the request before invoking the target:

    x-amzn-oidc-identity     the user's "sub"
    x-amzn-oidc-accesstoken  the Cognito access token, as Cognito issued it
    x-amzn-oidc-data         the user's claims in a JWT signed by the ALB

Only x-amzn-oidc-data is signed, so it is the one to trust. Its JWT header
carries the fields that tie it to this load balancer:

    alg     ES256
    kid     the ID of the ALB's signing key
    signer  the ARN of the ALB that signed it
    iss     the issuer of the identity provider (the user pool)
    client  the app client ID
    exp     a short expiry the ALB sets on every request

The public key for a kid is published at
https://public-keys.auth.elb.<region>.amazonaws.com/<kid>.

In this lab the functions can only be invoked by their ALB target group
(see aws_lambda_permission in lambdas.tf), so no one else can set these
headers. Checking the signature anyway means a function stays safe if it is
ever reached another way: a function URL, a second load balancer, a test
invoke with a hand-made event.
"""

import os
import re
import urllib.request

import jwt

REGION = os.environ.get("AWS_REGION", "us-east-1")
ALB_ARN = os.environ.get("ALB_ARN", "")
COGNITO_ISSUER = os.environ.get("COGNITO_ISSUER", "")
COGNITO_CLIENT_ID = os.environ.get("COGNITO_CLIENT_ID", "")

# kid values are UUIDs. Checking the shape stops a forged header from steering
# the key download to some other URL.
_KID_RE = re.compile(r"^[0-9a-fA-F-]{1,64}$")

# PEM public keys by kid, kept for the life of the Lambda container.
_KEYS: dict[str, str] = {}


class AuthError(Exception):
    """The request does not carry a valid ALB-signed identity."""


def _public_key(kid: str) -> str:
    if kid not in _KEYS:
        url = f"https://public-keys.auth.elb.{REGION}.amazonaws.com/{kid}"
        with urllib.request.urlopen(url, timeout=5) as resp:
            _KEYS[kid] = resp.read().decode("utf-8")
    return _KEYS[kid]


def headers_of(event: dict) -> dict:
    """Return the request headers as {lower-case name: first value}.

    Target groups with multi-value headers on send "multiValueHeaders"
    instead of "headers"; this accepts either.
    """
    if event.get("multiValueHeaders"):
        return {k.lower(): v[0] for k, v in event["multiValueHeaders"].items() if v}
    return {k.lower(): v for k, v in (event.get("headers") or {}).items()}


def verify(event: dict) -> dict:
    """Check x-amzn-oidc-data and return {"header": ..., "claims": ...}.

    Raises AuthError when the header is missing, was not signed by this
    ALB, names the wrong issuer or client, has expired or fails the
    signature check.
    """
    headers = headers_of(event)
    token = headers.get("x-amzn-oidc-data", "")
    if not token:
        raise AuthError("missing x-amzn-oidc-data header")

    try:
        header = jwt.get_unverified_header(token)
    except jwt.PyJWTError as exc:
        raise AuthError(f"unreadable x-amzn-oidc-data: {exc}") from exc

    # Check the cheap, unsigned fields first; they are re-checked implicitly
    # by the signature, which covers the header too.
    if header.get("alg") != "ES256":
        raise AuthError("unexpected alg")
    if header.get("signer") != ALB_ARN:
        raise AuthError("signed by a different load balancer")
    if header.get("iss") != COGNITO_ISSUER:
        raise AuthError("unexpected issuer")
    if header.get("client") != COGNITO_CLIENT_ID:
        raise AuthError("unexpected client")

    kid = str(header.get("kid", ""))
    if not _KID_RE.match(kid):
        raise AuthError("bad kid")

    try:
        key = _public_key(kid)
    except Exception as exc:  # network or HTTP error fetching the key
        raise AuthError(f"cannot fetch ALB public key: {exc}") from exc

    try:
        claims = jwt.decode(
            token,
            key,
            algorithms=["ES256"],
            options={"require": ["exp", "sub"]},
            leeway=30,
        )
    except jwt.PyJWTError as exc:
        raise AuthError(f"invalid signature or claims: {exc}") from exc

    # The unsigned identity header must agree with the signed claims.
    identity = headers.get("x-amzn-oidc-identity", "")
    if identity and identity != claims["sub"]:
        raise AuthError("x-amzn-oidc-identity does not match the signed sub")

    return {"header": header, "claims": claims}
