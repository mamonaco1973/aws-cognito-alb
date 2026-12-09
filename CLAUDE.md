# aws-cognito-alb

The aws-cognito-app notes CRUD app with sign-in moved into an Application Load Balancer. The ALB runs the Cognito authorization code flow (`authenticate-cognito` listener actions), keeps the session in its own cookie, and forwards to Lambda targets with `x-amzn-oidc-*` headers. No API Gateway, no S3, no token in the browser.

## Architecture

```
Browser ──HTTPS──> ALB notes-alb (:443, ACM cert, cognito-alb.<zone>)
   │                 │ no session: page → 302 Hosted UI; API → 401
   │                 │ /oauth2/idpresponse: ALB swaps code for tokens (client secret)
   └─ Hosted UI <────┘
                     │ forward + x-amzn-oidc-identity / -accesstoken / -data (ES256 JWT)
                     v
     Lambda targets (python3.14 + PyJWT layer) ──> DynamoDB notes-alb (owner=sub, id)
         └─ alb_auth.verify(): signer==ALB ARN, iss, client, kid → public-keys.auth.elb.<region>/<kid>
```

## Layout

```
aws-cognito-alb/
├── lab.env            # ZONE_NAME (existing public Route 53 zone) + HOST_NAME
├── 01-core/           # the only Terraform stage
│   ├── main.tf        # provider, variables, locals (fqdn, issuer, cognito domain)
│   ├── network.tf     # VPC 10.20.0.0/24, 2 public subnets, IGW (ALB only)
│   ├── cert.tf        # ACM cert + validation record + alias A record
│   ├── cognito.tf     # pool, domain, confidential client (callback /oauth2/idpresponse)
│   ├── dynamodb.tf
│   ├── lambdas.tf     # local.functions map → roles, functions, layer, target groups
│   ├── alb.tf         # SG, ALB, :80 redirect, :443 default auth+web, rules
│   ├── code/          # notes.py, web.py, alb_auth.py, static/
│   └── build/         # gitignored: layer (build_layer.sh) + zips
├── build_layer.sh     # pip install pyjwt[crypto] for manylinux2014_x86_64 / cp3.14
├── apply.sh / destroy.sh / validate.sh / check_env.sh
└── make_diagram.py    # architecture-{light,dark}.svg
```

## Listener rules (alb.tf)

| Priority | Match | Auth | Target |
|---|---|---|---|
| 10 | `/favicon.ico`, `/signed-out`, `/logout` | none | web |
| 20 | GET `/whoami` | deny (401) | web |
| 30–34 | POST/GET `/notes`, GET/PUT/DELETE `/notes/*` | deny (401) | one function each |
| default | everything else | authenticate (redirect) | web |

## Gotchas

- ALB → Lambda events: no `pathParameters` (parse `path`), header names lower-case, body may be base64. Responses need string bodies.
- The web target group has `lambda_multi_value_headers_enabled = true` because `/logout` sets several `Set-Cookie` headers (the ALB session is split into `AWSELBAuthSessionCookie-0` and `-1` with Cognito). That TG's events use `multiValueHeaders`, and responses must too. `alb_auth.headers_of()` accepts both shapes.
- `x-amzn-oidc-data` header fields: `typ, kid, alg (ES256), iss (pool issuer URL), client, signer (ALB ARN), exp`. The public-key endpoint returns 403 for an unknown kid.
- `/logout` must also call Cognito `/logout` or the Hosted UI session signs the user straight back in. `logout_uri` must match the client's `logout_urls` exactly (`/signed-out`).
- `destroy.sh` rebuilds the layer if `01-core/build` is missing, because the `archive_file` data source is read on destroy too.
- `.gitignore` must not ignore `index.html` (the page lives in `code/static/`).

## Testing

`validate.sh` checks redirects/401s without a user and invokes `list-notes-alb` directly with a forged header (expects 401). For a signed-in test, create a user with `aws cognito-idp admin-create-user --message-action SUPPRESS` + `admin-set-user-password --permanent`, then drive the classic Hosted UI `/login` form (`_csrf`, `username`, `password`) with a cookie jar.
