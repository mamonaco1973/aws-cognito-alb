"""
notes.py — Lambda handlers for the notes CRUD API behind an ALB.

Each operation is a separate top-level handler so Terraform can wire each one
to its own Lambda function, IAM role and ALB target group, while the shared
helpers live in one file.

Handler → Lambda function → ALB listener rule:
    create_handler  →  create-note-alb  →  POST   /notes
    list_handler    →  list-notes-alb   →  GET    /notes
    get_handler     →  get-note-alb     →  GET    /notes/{id}
    update_handler  →  update-note-alb  →  PUT    /notes/{id}
    delete_handler  →  delete-note-alb  →  DELETE /notes/{id}

Event format:
    ALB Lambda target events. The fields used here:
        event["path"]             — e.g. /notes/<id>; the ALB has no path
                                    parameters, so the id is parsed from it
        event["body"]             — request body, base64 when
                                    event["isBase64Encoded"] is true
        event["headers"]          — lower-case names, including the
                                    x-amzn-oidc-* headers the ALB adds

Authentication:
    The ALB signs the user in with Cognito before forwarding, and denies
    requests without a session with 401 before any function runs. Each
    handler still checks the signature on x-amzn-oidc-data (alb_auth.py) and
    uses its "sub" claim as the owner, so each user only reads and writes
    their own notes.

Storage:
    DynamoDB, composite key:
        PK: owner  (Cognito sub)
        SK: id     (UUID4)

Environment variables:
    NOTES_TABLE_NAME   the DynamoDB table
    ALB_ARN, COGNITO_ISSUER, COGNITO_CLIENT_ID
                       what alb_auth.py expects in the signed header
"""

import base64
import json
import os
import uuid
from datetime import datetime, timezone

import boto3
from boto3.dynamodb.conditions import Key
from botocore.exceptions import ClientError

import alb_auth

# ---------------------------------------------------------------------------
# Module-level singletons
# ---------------------------------------------------------------------------

# DynamoDB table name sourced from the Lambda environment.
TABLE_NAME = os.environ.get("NOTES_TABLE_NAME", "").strip()

# DynamoDB resource client.  Initialised once per Lambda container so the
# connection is reused across warm invocations rather than re-established on
# every request.
dynamodb = boto3.resource("dynamodb")


# ---------------------------------------------------------------------------
# Internal helpers
# ---------------------------------------------------------------------------

def _response(status_code: int, body: dict) -> dict:
    """Build an ALB Lambda target response.

    The ALB needs statusCode, a string body and string header values.
    """
    return {
        "statusCode": status_code,
        "headers": {
            "Content-Type": "application/json",
            "Cache-Control": "no-store",
        },
        "isBase64Encoded": False,
        "body": json.dumps(body),
    }


def _table():
    """Return the DynamoDB Table resource, validating the environment first."""
    if not TABLE_NAME:
        raise ValueError("NOTES_TABLE_NAME environment variable is required")
    return dynamodb.Table(TABLE_NAME)


def _get_owner(event: dict) -> str:
    """Return the signed-in user's Cognito sub from the ALB's signed header.

    Raises:
        ValueError: if alb_auth.verify rejects the request.
    """
    try:
        return alb_auth.verify(event)["claims"]["sub"]
    except alb_auth.AuthError as exc:
        print(f"auth rejected: {exc}")
        raise ValueError(f"Unauthorized: {exc}") from exc


def _note_id(event: dict) -> str:
    """Parse the note ID from a /notes/<id> path."""
    path = event.get("path") or ""
    prefix = "/notes/"
    if not path.startswith(prefix):
        return ""
    return path[len(prefix):].strip("/ ")


def _body(event: dict) -> dict:
    """Decode the JSON request body, base64-decoding it first if needed."""
    raw = event.get("body") or "{}"
    if event.get("isBase64Encoded"):
        raw = base64.b64decode(raw).decode("utf-8")
    return json.loads(raw)


# ---------------------------------------------------------------------------
# CRUD handlers
# ---------------------------------------------------------------------------

def create_handler(event, context):
    """Create a new note and persist it to DynamoDB.

    Reads `title` and `note` from the JSON request body, generates a UUID4
    as the composite sort key, records timestamps, and writes the item using
    put_item.  The owner is the sub from the ALB-signed header so the note
    is scoped to the authenticated caller.

    Request body (JSON):
        {
            "title": "string (required)",
            "note":  "string (optional)"
        }

    Args:
        event   (dict): ALB target event.
        context (obj):  Lambda context object (unused).

    Returns:
        dict: 201 with {"id", "title", "note"} on success.
              400 if title is missing/empty or the body is invalid JSON.
              401 if the ALB-signed identity is missing or invalid.
              500 if the DynamoDB write fails or the environment is misconfigured.
    """
    try:
        table = _table()
    except ValueError as exc:
        return _response(500, {"error": str(exc)})

    try:
        owner = _get_owner(event)
    except ValueError as exc:
        return _response(401, {"error": str(exc)})

    try:
        payload = _body(event)
        title   = str(payload.get("title", "")).strip()
        note    = str(payload.get("note", "")).strip()
        if not title:
            raise ValueError("title is required")
    except (ValueError, json.JSONDecodeError) as exc:
        return _response(400, {"error": f"Invalid request body: {str(exc)}"})

    note_id = str(uuid.uuid4())
    now     = datetime.now(timezone.utc).isoformat()

    item = {
        "owner":      owner,
        "id":         note_id,
        "title":      title,
        "note":       note,
        "created_at": now,
        "updated_at": now
    }

    try:
        table.put_item(
            Item=item,
            ConditionExpression="attribute_not_exists(#id)",
            ExpressionAttributeNames={"#id": "id"}
        )
    except ClientError:
        return _response(500, {"error": "Failed to create note"})

    return _response(201, {"id": note_id, "title": title, "note": note})


def list_handler(event, context):
    """List all notes belonging to the authenticated caller.

    Queries DynamoDB using the partition key (owner = Cognito sub) to return
    only the notes owned by the caller.  A Query is used rather than a Scan
    because the owner is known — this avoids a full table scan and keeps each
    user's data isolated.

    Args:
        event   (dict): ALB target event.
        context (obj):  Lambda context object (unused).

    Returns:
        dict: 200 with {"items": [<note>, ...]} on success.
              401 if the ALB-signed identity is missing or invalid.
              500 if the query fails or the environment is misconfigured.
    """
    try:
        table = _table()
    except ValueError as exc:
        return _response(500, {"error": str(exc)})

    try:
        owner = _get_owner(event)
    except ValueError as exc:
        return _response(401, {"error": str(exc)})

    try:
        resp = table.query(KeyConditionExpression=Key("owner").eq(owner))
    except ClientError:
        return _response(500, {"error": "Failed to list notes"})

    return _response(200, {"items": resp.get("Items", [])})


def get_handler(event, context):
    """Retrieve a single note by its ID, scoped to the authenticated caller.

    Performs a direct get_item lookup using the composite key (owner, id).
    Because owner is the partition key, a note belonging to a different user
    will simply not be found — no explicit ownership check needed.

    Args:
        event   (dict): ALB target event.  The note ID is parsed
                        from event["path"].
        context (obj):  Lambda context object (unused).

    Returns:
        dict: 200 with the full note item dict on success.
              400 if no note ID is present in the path.
              401 if the ALB-signed identity is missing or invalid.
              404 if no item with the given ID exists for this owner.
              500 if the read fails or the environment is misconfigured.
    """
    try:
        table = _table()
    except ValueError as exc:
        return _response(500, {"error": str(exc)})

    try:
        owner = _get_owner(event)
    except ValueError as exc:
        return _response(401, {"error": str(exc)})

    note_id = _note_id(event)
    if not note_id:
        return _response(400, {"error": "Note id is required"})

    try:
        resp = table.get_item(Key={"owner": owner, "id": note_id})
    except ClientError:
        return _response(500, {"error": "Failed to retrieve note"})

    item = resp.get("Item")
    if not item:
        return _response(404, {"error": "Note not found"})

    return _response(200, item)


def update_handler(event, context):
    """Update the title and body of an existing note.

    Uses update_item with a ConditionExpression to verify the item exists
    before applying the field updates.  Because owner is the partition key,
    updates are automatically scoped to the authenticated caller's notes.

    Args:
        event   (dict): ALB target event.  Note ID from the path;
                        updated fields from the JSON body.
        context (obj):  Lambda context object (unused).

    Returns:
        dict: 200 with {"id", "title", "note"} on success.
              400 if title is missing or the request body is invalid.
              401 if the ALB-signed identity is missing or invalid.
              404 if the ConditionExpression fails (item does not exist).
              500 if the update fails or the environment is misconfigured.
    """
    try:
        table = _table()
    except ValueError as exc:
        return _response(500, {"error": str(exc)})

    try:
        owner = _get_owner(event)
    except ValueError as exc:
        return _response(401, {"error": str(exc)})

    note_id = _note_id(event)
    if not note_id:
        return _response(400, {"error": "Note id is required"})

    try:
        payload = _body(event)
        title   = str(payload.get("title", "")).strip()
        note    = str(payload.get("note", "")).strip()
        if not title:
            raise ValueError("title is required")
    except (ValueError, json.JSONDecodeError) as exc:
        return _response(400, {"error": f"Invalid request body: {str(exc)}"})

    now = datetime.now(timezone.utc).isoformat()

    try:
        table.update_item(
            Key={"owner": owner, "id": note_id},
            UpdateExpression="SET #title = :title, #note = :note, updated_at = :updated",
            ConditionExpression="attribute_exists(id)",
            ExpressionAttributeNames={
                "#title": "title",
                "#note":  "note"
            },
            ExpressionAttributeValues={
                ":title":   title,
                ":note":    note,
                ":updated": now
            }
        )
    except ClientError as exc:
        # ConditionalCheckFailedException means the item does not exist
        code = exc.response.get("Error", {}).get("Code", "")
        if code == "ConditionalCheckFailedException":
            return _response(404, {"error": "Note not found"})
        return _response(500, {"error": "Failed to update note"})

    return _response(200, {"id": note_id, "title": title, "note": note})


def delete_handler(event, context):
    """Delete a note by its ID, scoped to the authenticated caller.

    Because owner is the partition key, delete_item will silently no-op if
    the ID belongs to a different user — cross-user deletion is impossible
    without knowing the victim's owner key.

    Args:
        event   (dict): ALB target event.  Note ID from the path.
        context (obj):  Lambda context object (unused).

    Returns:
        dict: 200 with {"deleted": True, "id": <id>} on success.
              400 if no note ID is present in the path.
              401 if the ALB-signed identity is missing or invalid.
              500 if the delete fails or the environment is misconfigured.
    """
    try:
        table = _table()
    except ValueError as exc:
        return _response(500, {"error": str(exc)})

    try:
        owner = _get_owner(event)
    except ValueError as exc:
        return _response(401, {"error": str(exc)})

    note_id = _note_id(event)
    if not note_id:
        return _response(400, {"error": "Note id is required"})

    try:
        table.delete_item(Key={"owner": owner, "id": note_id})
    except ClientError:
        return _response(500, {"error": "Failed to delete note"})

    return _response(200, {"deleted": True, "id": note_id})
