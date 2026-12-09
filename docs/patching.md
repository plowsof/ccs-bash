# Patching: Go, Caddy, Tor, Monero and the StageX images

**When:** every Monday two workflows of ccs-bash run:
- **`upstream`** moves the pins itself and opens a pull request, **"update pins"** (below).
- **`vulncheck`** fails, and GitHub emails, on a known Go vulnerability in code `ccs-check` calls
  (Go's standard library, as StageX's pinned Go has it), or one in the pinned Caddy that isn't in
  `container/caddy-vulns-accepted`.

Nothing changes by itself: a pin moves only by a reviewed pull request, then a release.

## The "update pins" pull request

`upstream` runs [`container/update-pins.sh`](../container/update-pins.sh): StageX's latest of each
image in `container/images`, Tor's newest release, getmonero.org's newest Monero. Each is checked
as by hand: the images signed by two or more StageX maintainers, Tor's `.sha256sum` by two of the
signers in `container/tor-keys.asc`, Monero's `hashes.txt` by binaryFate's key alone (the
fingerprint and key file the wallet's Dockerfile pins). It updates the versions in
[web-server.md](web-server.md) too, and opens one PR (branch `update-pins`, updated while it is
open). Its description says what moved, from which version to which.

1. **Read the PR's description.** Under "Needs a person": a check that failed, so nothing of that
   step is in the PR, and the run is red. Under "For a person to look at": what it leaves to you.
2. **Wait for CI**: both images rebuilt, every test, the regtest on the new Monero, `vulncheck`
   (if it fails on Caddy: [below](#a-vulnerability-in-caddy), a commit of your own on the PR's
   branch; the workflow then leaves the branch alone).
3. **Merge**, then [release](releasing.md) and [deploy](deploying.md). A new Monero: on the
   backend, rebuild the wallet's image and put its ID in `.env` ([docker](docker.md), Upgrading).

Run it by hand: `container/update-pins.sh` (all steps), or one: `images`, `tor`, `monero`,
`releases`. Without a pull request: Actions, `upstream`, Run workflow. A doc that gives a
pinned version: a line in `container/pin-docs` (`<name> <file> <regex of its line>`), and the bot
keeps it current. A new Tor signer (its
fingerprint in `sources.lock`'s comment): `container/update-pins.sh tor-keys`, and check the
new fingerprint with Tor before merging.

**Its CI:** GitHub starts no workflow for the bot's own push, so `upstream` starts `check` and
`vulncheck` on the branch itself (Actions, their runs on `update-pins`). A push of yours to the
branch runs CI as on any PR. No token or secret is needed.

The sections below are what the script does, step by step, for when it can't.

## Read the failure first

Open the failed run (`gh run list --workflow vulncheck.yml --limit 1`, then `gh run view <id>
--log-failed`). It names what is newer, or each vulnerability's ID (`GO-2026-NNNN`) and summary.

| What failed | Do |
|---|---|
| `upstream`: a newer StageX image | [refresh the pins](#refresh-the-stagex-pins) when convenient, or at once if `vulncheck` also fails |
| `upstream`: a newer Tor | [a new Tor](#a-new-tor) |
| `vulncheck`: in `ccs-check` | [refresh the pins](#refresh-the-stagex-pins): the fix is StageX's next Go |
| `vulncheck`: in Caddy | [decide about it](#a-vulnerability-in-caddy) |

## Refresh the StageX pins

```
git checkout -b pins origin/master
container/update-images.sh      # every pin to StageX's latest; checks two or more StageX maintainers signed each
git diff container/images       # which images moved
```

`update-images.sh` also stores the new signatures (`container/sigs/`, via `update-sigs.sh`).
StageX publishes a new Go some days after Go does. If the fix isn't in StageX's latest yet, the
diff doesn't move `go`: wait for it, and see the next section if it's Caddy.

Then:
1. **Update the versions** the docs list in [web-server.md](web-server.md) ("The gate's image",
   the package table and its StageX release line) from what moved.
2. **Open a PR.** CI rebuilds both images and runs every test on them: `gate.sh`, `www.sh`,
   `image.sh`, the regtest.
3. **Merge when green**, then [release](releasing.md) a new ccs-bash version and
   [deploy](deploying.md) it. Only ccs-bash changed, so the other two keep their versions in the
   new set.

**A new maintainer key at StageX:** `container/update-keys.sh` refreshes
`container/stagex-keys.asc`. A new fingerprint in its diff is a new person trusted to sign:
check them with StageX ([MAINTAINERS](https://codeberg.org/stagex/stagex/src/branch/main/MAINTAINERS))
before merging.

## A vulnerability in Caddy

`www` serves a fixed, small configuration (`contrib/docker/web/Caddyfile`):
- HTTP/1.1 only;
- `Range` dropped;
- request headers capped at 16 KB;
- no admin API, proxy, templates or gRPC.

Many of Go's and Caddy's vulnerabilities are in code it never reaches. For each new ID, read its
summary and decide:
- **It can't be reached** (HTTP/2, a proxy, a feature the Caddyfile doesn't use): add a line
  `GO-YYYY-NNNN  why` under the matching comment in `container/caddy-vulns-accepted`, as a PR.
  `vulncheck` then passes. When a later Caddy no longer has it, the workflow lists it as gone:
  take the line out.
- **It can be reached:** refresh the pins (above) once StageX's Caddy has the fix. Until then,
  see whether a Caddyfile change avoids it (as `Range` and the header cap do), as a PR and a
  release.

## A new Tor

`gate.Dockerfile` builds Tor from its source tarball, pinned by sha256 in `container/sources.lock`.
For a new version `0.4.X.Y`:

1. Download the tarball, its `.sha256sum` and the `.sha256sum.asc` from
   `https://dist.torproject.org/`.
2. Check the `.asc`. It must be signed by Tor's release signers, whose fingerprints are in
   `sources.lock`'s comment (`gpg --verify tor-0.4.X.Y.tar.gz.sha256sum.asc`, after importing
   their keys). Then `sha256sum -c tor-0.4.X.Y.tar.gz.sha256sum`.
3. In `container/sources.lock`, the Tor line's sha256, size and both URLs. In
   `container/gate.Dockerfile`, the two `tor-<version>` paths. In `docs/web-server.md`, the
   version in the table.
4. A PR (CI builds Tor and runs `www.sh`, which serves the onion), then a release and a deploy,
   as above.

## A new Monero

The wallet's image ([`wallet-rpc/Dockerfile`](../contrib/docker/backend/wallet-rpc/Dockerfile))
and the regtest pin a Monero release. For a new one:

1. Download `https://www.getmonero.org/downloads/hashes.txt`, and check it is signed by binaryFate's
   key alone (`81AC591FE9C4B65C5806AFC3F0AF4D462A0BDF92`, the key from the monero repository's
   `utils/gpg_keys/binaryfate.asc`, the file the Dockerfile pins by sha256).
2. Put it in `contrib/docker/backend/wallet-rpc/hashes.txt` as it is. In the Dockerfile,
   `MONERO_VERSION` and `MONERO_SHA256` (the signed `monero-linux-x64-<version>.tar.bz2` line); in
   `tests/regtest.sh`, `MONERO_V` and `MONERO_SHA`, the same.
3. A PR (CI runs the regtest on that release; it doesn't build the wallet's image), then on the
   backend: build the wallet's image, which checks `hashes.txt`'s signature and the sum again, its
   ID in `.env`, `docker compose up -d` ([docker](docker.md), Upgrading).

## After deploying

[Check it worked](deploying.md#check-it-worked). The next Monday's runs should pass. A
vulnerability `vulncheck` only lists, without failing, waits for the next release made anyway
([ccs-check](ccs-check.md#keeping-it-patched)).
