# runout.idlewinny.com through Cloudflare for SaaS: DNS inventory and checklist

Written 2026-12-05 for `docs/voyager-migration.md` §2.5 (step P). Sources are public DNS queries and public
documentation only. Nobody logged in to Namecheap, Cloudflare, Vercel or Railway, and nothing was changed.

**The owner's decision.** idlewinny.com keeps its DNS, email forwarding and website at Namecheap. Runout is
served from Voyager through a Cloudflare Tunnel. Cloudflare reaches it through **Cloudflare for SaaS** on a
separate, cheap second domain held on Cloudflare, with the tunnel as that domain's fallback origin.

At Namecheap:

- two TXT records are **added** beforehand (a live DNS change: it waits for the production approval);
- the `runout` CNAME is **changed** at cutover, after its TTL is lowered a day ahead.

Nothing else at Namecheap changes: no nameserver move, no email change, no Vercel change.

Below, `<second>` stands for the second domain and `<UUID>` for the tunnel's ID.

## 1. What idlewinny.com has today (all of it stays)

**Registry (Verisign RDAP, 2026-12-05).**

- Registered 2025-03-25 at Namecheap; expires 2030-03-25.
- Status `clientTransferProhibited`.
- Nameservers: `dns1/dns2.registrar-servers.com` (Namecheap BasicDNS).
- **DNSSEC off:** no DS record at the `.com` parent, `delegationSigned: false`, no DNSKEY.

**Records.** Queried directly at `dns1.registrar-servers.com` and cross-checked at `dns2`; both answer
identically. SOA serial `1793831908` (2026-11-04 22:38 UTC).

| Name | Type | Value | TTL (s) | Purpose | At cutover |
|---|---|---|---|---|---|
| `idlewinny.com` | NS | `dns1.registrar-servers.com.`, `dns2.registrar-servers.com.` | 1800 (172800 at `.com`) | Namecheap BasicDNS | unchanged |
| `idlewinny.com` | SOA | `dns1.registrar-servers.com. hostmaster.registrar-servers.com. 1793831908 43200 3600 604800 3601` | 3601 | zone metadata | unchanged |
| `idlewinny.com` | A | `76.76.21.21` | 1799 | website (Vercel) | unchanged |
| `www.idlewinny.com` | CNAME | `cname.vercel-dns.com.` | 1799 | website (Vercel) | unchanged |
| `idlewinny.com` | MX | `10 eforward1.registrar-servers.com.` | 1800 | Namecheap Email Forwarding | unchanged |
| `idlewinny.com` | MX | `10 eforward2.registrar-servers.com.` | 1800 | Namecheap Email Forwarding | unchanged |
| `idlewinny.com` | MX | `10 eforward3.registrar-servers.com.` | 1800 | Namecheap Email Forwarding | unchanged |
| `idlewinny.com` | MX | `15 eforward4.registrar-servers.com.` | 1800 | Namecheap Email Forwarding | unchanged |
| `idlewinny.com` | MX | `20 eforward5.registrar-servers.com.` | 1800 | Namecheap Email Forwarding | unchanged |
| `idlewinny.com` | TXT | `"v=spf1 include:spf.efwd.registrar-servers.com ~all"` | 1800 | SPF for forwarding | unchanged |
| `runout.idlewinny.com` | CNAME | `h7iz1z3j.up.railway.app.` | 1799 | Runout on Railway | TTL to 300 a day ahead; at step P, value to `customers.<second>.` |
| `_railway-verify.runout.idlewinny.com` | TXT | `"railway-verify=<the token Railway shows; public by design, not copied here>"` | 1799 | Railway's ownership check (public by design) | **unchanged; keep for rollback** |

**Additions for this route** (all additive; new names that nothing uses today; still live DNS changes at
Namecheap, so each waits for the production approval):

| Name | Type | Value | When | Can be removed |
|---|---|---|---|---|
| `_cf-custom-hostname.runout.idlewinny.com` | TXT | `<ownership token Cloudflare shows>` | **[LIVE]**, approval needed | after the custom hostname is Active (Cloudflare says so) |
| `_acme-challenge.runout.idlewinny.com` | TXT | `<certificate DCV token Cloudflare shows>` (Option A, §3.3) | **[LIVE]**, approval needed | keep until the cutover has happened (see §3.3 on renewal) |
| *or* `_acme-challenge.runout.idlewinny.com` | CNAME | `<delegated DCV target from the dashboard>` (Option B, §3.3) | **[LIVE]**, approval needed | never while the SaaS route is in use |

TTLs of 1799/1800 are Namecheap's "Automatic" (30 minutes).

**Checked and absent.**

- At the apex: AAAA, CAA, SRV, HTTPS, SVCB, DNSKEY, CDS.
- No wildcard: a random name answers NXDOMAIN.
- Hostnames: `mail`, `webmail`, `autodiscover`, `autoconfig`, `blog`, `status`, `api`, `app`, `docs`,
  `dev`, `staging`, `ftp`, `smtp`, `imap`, `pop`, `cpanel`, `email`, `shop`, `m`, `mta-sts`, `navidrome`,
  `music`, `voyager`.
- Mail policy: `_dmarc` (NXDOMAIN). `_domainkey` is NXDOMAIN, so no DKIM selector exists at all.
  `_mta-sts`, `_smtp._tls` and `default._bimi` are absent too.
- Verification names: `_vercel` (apex and `www`), `_railway` / `_railway-verify` at the apex,
  `_railway.runout`, `_acme-challenge` (apex and `runout`), `_github-pages-challenge-*`, `_atproto`,
  `_discord`, `_google`, `_keybase`.
- SRV for mail, CalDAV, CardDAV, SIP, XMPP and Matrix.
- **No CAA anywhere on the `runout` chain**: not on `runout`, the apex, or `h7iz1z3j.up.railway.app`.
  Cloudflare's certificate authority isn't blocked.

**This list may be incomplete.** Zone transfer (AXFR) is refused. Before any change, compare it with
Namecheap's Advanced DNS → Host Records, Mail Settings, Redirect Email (aliases and catch-all), any URL
Redirect or parking rows, and Dynamic DNS. Take screenshots of each. On this route none of them changes,
but the screenshots are the record that they didn't.

## 2. How it fits together

```
browser ── runout.idlewinny.com (CNAME at Namecheap) ──> customers.<second> (proxied, Cloudflare)
        ── Cloudflare edge: custom hostname runout.idlewinny.com, its own certificate
        ── fallback origin origin.<second> (proxied CNAME to <UUID>.cfargotunnel.com)
        ── cloudflared on Voyager (outbound only) ── ingress: Host runout.idlewinny.com ──> runout-public:3000
```

Railway stays attached to `runout.idlewinny.com`, idle, as the rollback target.

## 3. Answers from the documentation

### 3.1 Second domain and the Free plan

- **Cloudflare Registrar**: "Buy and renew your domain at cost … No markup", and "All domains acquired via
  Cloudflare Registrar use Cloudflare nameservers" (<https://developers.cloudflare.com/registrar/>,
  <https://developers.cloudflare.com/registrar/get-started/register-domain/>). It needs a verified account
  email. Another registrar also works, provided the nameservers are set to Cloudflare's: the zone needs a
  full setup, because partial setup is Business or Enterprise only.
- **Cloudflare for SaaS on Free**: available. "Hostnames included | 100", additional hostnames $0.10, and
  "Custom origin: Available"; wildcard custom hostnames, custom certificates and apex proxying aren't
  (<https://developers.cloudflare.com/cloudflare-for-platforms/cloudflare-for-saas/plans/>). One hostname
  costs nothing beyond the domain. The dashboard may ask for a billing profile when enabling it; the docs
  don't say.
- Choose a name nobody will type by accident. Its only public answer is a 404 (§3.4).

### 3.2 Fallback origin: can it be the tunnel?

**Yes, through a proxied CNAME.**

- The fallback origin must be "a proxied `A`, `AAAA`, or `CNAME` record"
  (<https://developers.cloudflare.com/cloudflare-for-platforms/cloudflare-for-saas/start/getting-started/>).
- Cloudflare's design guide describes this exact pattern: the fallback origin as "a CNAME DNS record that
  points to a public hostname exposed by Cloudflare Tunnel", "well-suited for simple testing and development
  environments, where protecting your origin server by only allowing requests through the Cloudflare Tunnel
  is sufficient"
  (<https://developers.cloudflare.com/reference-architecture/design-guides/extending-cloudflares-benefits-to-saas-providers-end-customers/>).
- `cfargotunnel.com` "only proxies traffic for DNS records in the same Cloudflare account"
  (<https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/routing-to-tunnel/dns/>).
  So the second domain and the tunnel must be in one Cloudflare account.

**Records on `<second>`:**

- `origin` CNAME `<UUID>.cfargotunnel.com`, proxied. `cloudflared tunnel route dns runout origin.<second>`
  creates it. Then designate it as the fallback origin.
- `customers` CNAME `origin.<second>`, proxied. This is the CNAME target the docs recommend for customer
  hostnames.

**Caveats.**

- The design guide's caveats concern load balancing and many tenants, not this setup.
- Fallback "Active" only means Cloudflare is ready to send traffic. It proves nothing about the tunnel.
- A community thread reports HTTPS on a custom hostname landing on the fallback tunnel rather than a
  per-hostname custom origin. That doesn't matter here: there is no custom origin, and the fallback is the
  intended target.

### 3.3 The custom hostname `runout.idlewinny.com`

**Pre-validation (active before the CNAME moves).** With TXT ownership validation, Cloudflare shows a record
`_cf-custom-hostname.runout.idlewinny.com` with a token. "After a few minutes, you will see the hostname
status become **Active**", and "Once you activate the custom hostname, your customer can remove the `TXT`
record". The customer can then "update their DNS CNAME … with no interruption"
(<https://developers.cloudflare.com/cloudflare-for-platforms/cloudflare-for-saas/domain-support/hostname-validation/pre-validation/>).

**Certificate validation (DCV).** Choose **TXT** as the certificate validation method; HTTP would need the
CNAME already moved.

- **Option A, TXT token.** One TXT at `_acme-challenge.runout.idlewinny.com`. Tokens expire after 7 days
  (Let's Encrypt) or 14 days (Google Trust Services), so add it promptly after creating the hostname
  (<https://developers.cloudflare.com/ssl/reference/certificate-authorities/>).
  - **Renewal:** "Cloudflare may use automatic HTTP validation for an eligible non-wildcard hostname", if the
    hostname points to the SaaS target and no CAA blocks the CA
    (<https://developers.cloudflare.com/cloudflare-for-platforms/cloudflare-for-saas/security/certificate-management/issue-and-validate/validate-certificates/txt/>).
  - **After the cutover**, no TXT is needed for renewal.
  - **If the cutover slips** until the certificate is due for renewal (certificates last up to 90 days),
    `runout` still points at Railway. Renewal then needs fresh TXT tokens from the dashboard. Create the
    custom hostname within about six weeks of the planned cutover, and check its certificate status the day
    before.
- **Option B, delegated DCV.** A one-time CNAME `_acme-challenge.runout.idlewinny.com` to the target shown
  under "DCV Delegation for Custom Hostnames". It "allows Cloudflare to auto-renew all future certificate
  orders", and "The CNAME record will need to stay in place"
  (<https://developers.cloudflare.com/cloudflare-for-platforms/cloudflare-for-saas/security/certificate-management/issue-and-validate/validate-certificates/delegated-dcv/>).
  - The plans page doesn't say whether Free includes it.
  - It can't coexist with an `_acme-challenge` TXT.
  - It would also capture any DNS-01 challenge for that name. Railway shows no sign of using DNS-01 (no
    `_acme-challenge` record exists), so its HTTP-01 renewals are unaffected.
  - Use it if the dashboard offers it on Free and the cutover date is uncertain.

**TLS minimum version.** If not set on the hostname, it "defaults to the zone's Minimum TLS Version" (getting
started page above; also
<https://developers.cloudflare.com/cloudflare-for-platforms/cloudflare-for-saas/security/certificate-management/enforce-mtls/>).
Set **TLS 1.2** at the `<second>` zone, which is free, and leave the hostname to inherit it.

**HTTP → HTTPS.** Without O2O (idlewinny.com has no Cloudflare zone of its own), "the settings configured in
the SaaS Provider's zone will be applied to the traffic"
(<https://developers.cloudflare.com/cloudflare-for-platforms/cloudflare-for-saas/saas-customers/how-it-works/>).
Turn on **Always Use HTTPS** on the `<second>` zone. This matters: the app runs with `assume_ssl` and
`force_ssl` (`server/config/environments/production.rb`), so behind the tunnel every request looks like
HTTPS to Rails, and **Rails won't redirect plain HTTP itself**. Cloudflare must do it. HSTS from Rails
covers repeat visitors.

### 3.4 Host header and tunnel ingress

- With no custom origin, "the `Host` header and SNI will both be the value of the original custom
  hostname"
  (<https://developers.cloudflare.com/cloudflare-for-platforms/cloudflare-for-saas/start/advanced-settings/custom-origin/>).
  The request reaches cloudflared with `Host: runout.idlewinny.com`, not `origin.<second>`.
- So the ingress in `deploy/voyager/cloudflared.example.yml` **stays as written**:
  1. `hostname: runout.idlewinny.com` with `path: ^/+api/+listenbrainz` → `http_status:404`;
  2. `hostname: runout.idlewinny.com` → `http://runout-public:3000`;
  3. catch-all → `http_status:404`.
- Don't add `origin.<second>` or a wildcard rule. Requests under the fallback name itself (or any other
  Host) hit the catch-all 404 and never reach the app. Ingress rules match a hostname, including wildcards,
  and must end with a catch-all
  (<https://developers.cloudflare.com/cloudflare-one/networks/connectors/cloudflare-tunnel/do-more-with-tunnels/local-management/configuration-file/>).
- The docs don't state outright that cloudflared matches on the Host header. Cutover.sh's
  `cloudflared tunnel ingress rule https://runout.idlewinny.com/…` check plus the live checks in §4 confirm
  it.
- Keep the tunnel **locally managed** (rules in the reviewed file). Don't add the route in Cloudflare's
  dashboard as a "public hostname": that UI expects a hostname in one of the account's zones, which
  `runout.idlewinny.com` isn't.
- An unregistered hostname that someone CNAMEs to `customers.<second>` is rejected at Cloudflare's edge
  (error 1001). Only custom hostnames you add are served.

### 3.5 Coexistence with Railway

- `_railway-verify.runout` TXT stays at Namecheap. Railway requires it: "the domain will not verify with only
  the `CNAME` in place", and without the TXT requests return 404
  (<https://docs.railway.com/networking/domains/working-with-domains>).
- Keep the domain attached in Railway as the rollback target. Its Let's Encrypt certificate (90 days,
  renewed with 30 days left, issued "within an hour of your DNS being updated") can't renew while `runout`
  points at Cloudflare. A rollback after it has lapsed shows certificate errors for up to about an hour.
- Pre-validation doesn't disturb Railway: the two TXT records are new names, and the CNAME isn't touched
  until step P.
- **Rollback:** set `runout` back to CNAME `h7iz1z3j.up.railway.app` at Namecheap.
  - At today's TTL (1800 s), resolvers may keep sending users to Voyager for **up to 30 minutes** after the
    change (and for the same time after the cutover, to Railway).
  - **Lower the `runout` TTL to 5 minutes (300 s) at least a day before** step P, leaving the value
    unchanged. That limits both windows to about 5 minutes, plus Namecheap's own publication delay.
  - This is a live DNS change with no effect on where traffic goes. It still needs the owner's approval.
  - Namecheap offers fixed TTL choices: pick "5 min". Restore "Automatic" a week or so after a stable
    cutover.

## 4. Cutover sequence and verification

**Rehearsal without touching `runout`** (once the tunnel runs on Voyager, the custom hostname is Active and
its certificate issued):

```sh
# Cloudflare edge addresses for the SaaS zone (any proxied name on <second>):
EDGE=$(dig +short customers.<second> A | head -1)
# The real hostname, forced to Cloudflare instead of Railway:
curl -sS -D - -o /dev/null --resolve runout.idlewinny.com:443:$EDGE https://runout.idlewinny.com/up
#   expect 200 and X-Runout-Instance = this run's tag
curl -sS -o /dev/null -w '%{http_code}\n' --resolve runout.idlewinny.com:443:$EDGE \
  https://runout.idlewinny.com/api/listenbrainz/1/validate-token          # expect 404 (cloudflared)
curl -sS -o /dev/null -w '%{http_code}\n' --resolve runout.idlewinny.com:443:$EDGE \
  -X POST 'https://runout.idlewinny.com//api//listenbrainz/1/submit-listens' # expect 404
curl -sS -o /dev/null -w '%{http_code}\n' https://origin.<second>/up        # expect 404, no tag
curl -sS -o /dev/null -w '%{http_code} %{redirect_url}\n' --resolve runout.idlewinny.com:80:$EDGE \
  http://runout.idlewinny.com/                                              # expect 301 to https
openssl s_client -connect $EDGE:443 -servername runout.idlewinny.com </dev/null 2>/dev/null \
  | openssl x509 -noout -subject -issuer -dates   # SAN covers runout.idlewinny.com; check expiry
openssl s_client -connect $EDGE:443 -servername runout.idlewinny.com -tls1_1 </dev/null  # expect failure
```

Users can't see any of this: their resolvers still say Railway. A second option is a separate test custom
hostname. That needs an extra record at Namecheap, and the app's host check would refuse it, so
`--resolve` is the better test.

**Step P changes in `docs/voyager-migration.md` §2.5 / `cutover.sh public`.** Where the plan says "change the
`runout` record in Cloudflare to the tunnel (`<UUID>.cfargotunnel.com`, proxied)", it becomes "change the
`runout` CNAME at **Namecheap** to `customers.<second>`". Run the `--resolve` checks above before asking
for the switch. The rest (instance tag, waiting for `/up` to carry the tag, the ListenBrainz and other-Host
probes, Railway fingerprint) stays. The other-Host probe can use `origin.<second>`.

**After the switch:**

- `dig +short runout.idlewinny.com @dns1.registrar-servers.com` shows `customers.<second>.`.
- `/up` carries the tag from several networks.
- Railway's dashboard may flag the domain as misconfigured. That's expected; leave it attached.

## 5. Owner actions (console steps)

[PREP] steps are on the second domain's Cloudflare side only and don't affect live traffic. **[LIVE]** steps
change idlewinny.com's live DNS at Namecheap and wait for the production approval (Gate A). **Every change at
Namecheap is [LIVE]**, including the additive TXT records and lowering the `runout` TTL: the owner's rule is no
live DNS change before that approval.

1. [PREP] Register `<second>`: Cloudflare Registrar (at cost), or elsewhere with nameservers set to the two
   Cloudflare gives. Turn on auto-renew.
2. [PREP] In the `<second>` zone, under SSL/TLS → Edge Certificates: Minimum TLS 1.2, Always Use HTTPS on.
   Leave DNSSEC to taste; it doesn't affect idlewinny.com.
3. [PREP] On your own machine: `cloudflared tunnel login` (pick `<second>`), `cloudflared tunnel create runout`,
   copy the credentials JSON to Voyager as §2.5 step 2 says.
4. [PREP] `cloudflared tunnel route dns runout origin.<second>` (proxied CNAME to the tunnel). Add `customers`
   CNAME `origin.<second>`, proxied.
5. [PREP] SSL/TLS → Custom Hostnames: enable Cloudflare for SaaS (Free) and set the fallback origin to
   `origin.<second>`.
6. [PREP] Add custom hostname `runout.idlewinny.com`: certificate validation **TXT**, minimum TLS default
   (zone). Note the two tokens shown (or the delegated DCV target for Option B).
7. **[LIVE, additive at Namecheap; approval needed]** Add TXT `_cf-custom-hostname.runout` and TXT `_acme-challenge.runout` with
   those values, or Option B's CNAME. Touch nothing else. Wait until the hostname and certificate both show
   Active. This is a new name only; Railway, Vercel and email are unaffected.
8. **[LIVE, a day before step P]** Namecheap: set the `runout` CNAME's TTL to 5 min, value unchanged.
9. [PREP, at step P] Start the tunnel (cutover.sh) and run the §4 `--resolve` checks.
10. **[LIVE, step P]** Namecheap: change `runout` CNAME to `customers.<second>`. Type `switched` in cutover.sh.
11. **[LIVE, only if rolling back]** Namecheap: change `runout` CNAME back to `h7iz1z3j.up.railway.app`.
12. After a stable week: optionally remove `_cf-custom-hostname.runout` (allowed once Active). Keep
    `_acme-challenge.runout` if it is Option B's CNAME, and keep `_railway-verify.runout` while rollback to
    Railway remains possible. Return the `runout` TTL to Automatic.
