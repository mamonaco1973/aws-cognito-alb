# Cognito Sign-in on an Application Load Balancer, with Lambda Targets

The [aws-cognito-app](https://github.com/mamonaco1973/aws-cognito-app) notes
app with sign-in moved out of the app and into the load balancer. An
**Application Load Balancer** runs the whole **Amazon Cognito** sign-in
itself: it redirects to the Hosted UI, exchanges the authorization code for
tokens, and keeps the session in its own cookie. Signed-in requests are
forwarded to **Lambda** targets with the user's identity in headers the ALB
signs, and each user's notes are kept separate in **DynamoDB** by their
Cognito user ID. The page has no sign-in code, and the browser never holds a
token.

| Piece | Where | Role |
|---|---|---|
| **cognito-alb.&lt;zone&gt;** | Route 53, ACM | alias record to the ALB, and a DNS-validated certificate; ALB authentication only works on an HTTPS listener |
| **notes-alb** | `notes-alb-vpc`, two public subnets | internet-facing ALB; `:80` redirects to `:443`; the HTTPS listener puts an `authenticate-cognito` action in front of every route that needs a user |
| **notes-alb-user-pool** | Cognito, us-east-1 | email sign-in, 12-character passwords; Hosted UI on `notes-alb-auth-<hex>`; a confidential client (with a secret) whose callback is the ALB's `/oauth2/idpresponse` |
| **Lambda functions** | us-east-1, not in the VPC | `notes-web-alb` (page, `/whoami`, `/logout`), `create-note-alb`, `list-notes-alb`, `get-note-alb`, `update-note-alb`, `delete-note-alb`; Python 3.14 from `code/`, plus a PyJWT layer; one Lambda target group each |
| **notes-alb** | DynamoDB | on-demand table keyed on `owner` (the user's `sub`) and `id` |

## Architecture

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="architecture-dark.svg">
  <img alt="A browser resolves cognito-alb in Route 53 and connects over HTTPS to notes-alb, an Application Load Balancer in two public subnets of notes-alb-vpc, using a DNS-validated ACM certificate. Without a session the ALB redirects the page to the notes-alb-user-pool Hosted UI; after sign-in the ALB exchanges the authorization code for tokens itself and keeps the session in its own cookie, so the browser never holds a token. API routes without a session get 401. Signed-in requests are forwarded to one of six Python 3.14 Lambda functions with the x-amzn-oidc headers added; each function checks the ES256 signature on x-amzn-oidc-data against the ALB public-key endpoint and uses the sub claim as the owner key in the notes-alb DynamoDB table. Each function's role allows at most one DynamoDB action." src="architecture-light.svg">
</picture>

Regenerate with `python3 make_diagram.py`.

- **`01-core/`**: the VPC (`network.tf`), certificate and DNS records
  (`cert.tf`), user pool, domain and client (`cognito.tf`), the table, the
  functions with their roles, layer and target groups (`lambdas.tf`), and the
  ALB with its listeners and rules (`alb.tf`).
- **`01-core/code/`**: `notes.py` (the five CRUD handlers), `web.py` (the
  page and sign-in routes), `alb_auth.py` (the header check) and `static/`
  (the page, the signed-out page and the icon).
- **`build_layer.sh`**: installs PyJWT and cryptography for Linux x86_64 and
  Python 3.14 into `01-core/build/layer`.

## What moved, compared with aws-cognito-app

| aws-cognito-app | This lab |
|---|---|
| Page on a public S3 bucket, a different origin from the API | `notes-web-alb` serves the page through the ALB, on the same origin as the API, so the ALB's session cookie covers both |
| The page runs the code flow with PKCE; `callback.html` exchanges the code and keeps tokens in `sessionStorage` | No sign-in code in the page. The ALB runs the code flow and exchanges the code server to server |
| Public client, no secret; callback `callback.html` | Confidential client with a secret; callback `https://<host>/oauth2/idpresponse` |
| API Gateway JWT authorizer on five routes | Listener rules match path and method; each runs `authenticate-cognito`, then forwards to the route's target group |
| The function reads `requestContext.authorizer.jwt.claims.sub` | The function checks the ALB's signature on `x-amzn-oidc-data` and reads `sub` from it |
| `pathParameters.id` | The ALB has no path parameters; the ID is parsed from `path` |
| No domain needed | Needs a Route 53 public zone you own, for the certificate and the callback URL |

## How sign-in works

1. The browser opens `https://cognito-alb.<zone>/`. There is no session
   cookie, so the default listener action (`authenticate-cognito`, with
   `on_unauthenticated_request = "authenticate"`) redirects it to the Hosted
   UI.
2. After sign-in, Cognito redirects to `/oauth2/idpresponse` on the ALB. The
   ALB exchanges the code for tokens with the client secret, calls Cognito's
   userInfo endpoint, sets `AWSELBAuthSessionCookie-0` (and `-1` when the
   session is bigger than one cookie), and redirects to the page.
3. Every later request carries that cookie. Before forwarding, the ALB adds:

   | Header | Contents |
   |---|---|
   | `x-amzn-oidc-identity` | the user's `sub` |
   | `x-amzn-oidc-accesstoken` | the Cognito access token |
   | `x-amzn-oidc-data` | the user's claims in a JWT the ALB signs with ES256 |

4. The functions trust only `x-amzn-oidc-data`. `alb_auth.py` checks that its
   header names this ALB as `signer`, the user pool as `iss` and the app
   client as `client`, fetches the public key for its `kid` from
   `https://public-keys.auth.elb.us-east-1.amazonaws.com/<kid>`, checks the
   signature and expiry, and returns the claims. The `sub` claim becomes the
   `owner` key, so users only see and change their own notes.
5. **Who am I** in the page calls `/whoami`, which shows the checked header
   and claims.

The API rules use `on_unauthenticated_request = "deny"`, so a call without a
session gets `401` instead of a redirect (`fetch` cannot follow a redirect to
another site's login page). The page reloads on a `401`, and the reload gets
the redirect.

**Sign out** goes to `/logout`, which expires the ALB session cookies and
redirects to Cognito's `/logout`. That ends the Hosted UI session too
(otherwise the next visit would sign straight back in), and Cognito then
sends the browser to `/signed-out`.

## Routes

| Method | Path | Sign-in | Target |
|---|---|---|---|
| GET | `/`, `/index.html` | required; redirect to the Hosted UI | `notes-web-alb` |
| GET | `/whoami` | required; `401` | `notes-web-alb` |
| GET | `/logout`, `/signed-out`, `/favicon.ico` | none | `notes-web-alb` |
| POST | `/notes` | required; `401` | `create-note-alb`: `201` `{id, title, note}`; `400` without a `title` |
| GET | `/notes` | required; `401` | `list-notes-alb`: `{"items": [...]}` for this user |
| GET | `/notes/{id}` | required; `401` | `get-note-alb`: the note, or `404` |
| PUT | `/notes/{id}` | required; `401` | `update-note-alb`: the updated note; `404` if it doesn't exist |
| DELETE | `/notes/{id}` | required; `401` | `delete-note-alb`: `{"deleted": true, "id": ...}` |

## Prerequisites

* [An AWS Account](https://aws.amazon.com/console/)
* [Install AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html)
* [Install Terraform](https://developer.hashicorp.com/terraform/install)
* [Install jq](https://jqlang.github.io/jq/download/), `curl`, and Python 3
  with `pip` (for the Lambda layer)
* A **public Route 53 hosted zone** in the account. Set `ZONE_NAME` in
  `lab.env`; the app is built at `cognito-alb.<zone>` (change `HOST_NAME` to
  use another label).

If this is your first time following along, we recommend starting with this
video: [AWS + Terraform: Easy Setup](https://www.youtube.com/watch?v=9clW3VQLyxA).

## Deploy

```bash
git clone https://github.com/mamonaco1973/aws-cognito-alb.git
cd aws-cognito-alb
./apply.sh
```

Everything deploys to `us-east-1` and takes a few minutes, most of it
waiting for the certificate. `apply.sh` checks the zone exists, builds the
layer, applies `01-core` and runs `validate.sh`. That signs nobody in; it
checks that the ALB guards the app, and that a function refuses a forged
identity header sent to it directly:

```
  PASS  http -> https                301 https://cognito-alb.<zone>:443/
  PASS  GET / -> Hosted UI           302 https://notes-alb-auth-<hex>.auth.us-east-1.amazoncognito.com/oauth2/authorize
  PASS  GET /notes denied            401
  PASS  GET /whoami denied           401
  PASS  GET /signed-out public       200
  PASS  forged header rejected       401 Unauthorized: cannot fetch ALB public key: HTTP Error 403: Forbidden

========================================
BUILD VALIDATION RESULTS
========================================
  Checks passed : 6
  Checks failed : 0
  App           : https://cognito-alb.<zone>
  Hosted UI     : https://notes-alb-auth-<hex>.auth.us-east-1.amazoncognito.com
========================================
```

## Try it

1. Open the **App** URL. The ALB sends you to the Hosted UI: choose
   **Sign up**, register with your email, and enter the code Cognito sends.
2. You land on the notes page, already signed in. Add, edit and delete notes.
   Sign in as a second user (a private window) to see that each account has
   its own notes.
3. Choose **Who am I** to see what the ALB sent the function: the signed
   header (`signer`, `kid`, `iss`, `client`, `exp`) and the claims.
4. In the browser's developer tools, look at storage: there are no tokens,
   only the `HttpOnly` `AWSELBAuthSessionCookie-*` cookies.
5. Without a session, the API answers `401`:

   ```bash
   curl -i https://cognito-alb.<zone>/notes
   ```

## Teardown

```bash
./destroy.sh
```

This removes everything, including the Cognito users, the notes and the two
records the lab added to the zone. The zone itself is never changed.

## Notes

- **Why check the signature at all?** Only the ALB's target groups may invoke
  the functions (`aws_lambda_permission` with the target group as
  `source_arn`), so nothing else can reach them with these headers today. The
  check keeps a function safe if it is ever reached another way: a function
  URL, a second load balancer, a test event. The last `validate.sh` check
  does exactly that and is refused.
- **Session length.** The ALB keeps a session for `session_timeout` (3600
  seconds here, set in `main.tf`), refreshing the tokens itself. When it ends,
  the next page load goes back through the Hosted UI.
- **Cost.** An ALB is billed by the hour (about $16 a month when idle) plus
  usage. API Gateway in aws-cognito-app costs nothing at lab volume.
- **Any OIDC provider.** This lab uses the Cognito-specific
  `authenticate-cognito` action. `authenticate-oidc` takes an issuer,
  endpoints, client ID and secret instead, and works the same way with Entra
  ID, Google, Okta or Cognito itself.
- **Lab only.** Anyone can sign up through the Hosted UI.
