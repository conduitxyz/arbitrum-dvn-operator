# DVN Operator Node

Run a Distributed Verifier Network (DVN) validator node for the Arbitrum VN.

This bundle runs three containers:

- **relay-sidecar** — the Symbiotic relay sidecar (BLS signing, p2p, valset).
- **vn-node** — the validator node that attests L2 blocks. (Validator-set headers
  are posted on-chain by Conduit each epoch — operators pay no gas for that.)
- **nitro-follower** — a read-only Nitro node that independently re-executes L2
  state so the vn-node verifies block state roots against a node you control.

Two roles are involved, and they have different jobs:

- **The stake owner** holds the vault shares, so only it can withdraw the stake.
  It is never imported into the node.
- **Your operator key** is your operator's on-chain identity. It registers the
  node's keys and the operator, and later leaves or rejoins the operator set.

There are two ways to onboard:

- **In the dashboard** (simplest). Your wallet (MetaMask, or a hardware wallet
  through it) owns the stake. The dashboard generates an operator key in your
  browser along with the node's other keys, gives you this bundle with a complete
  `.env` and the keys in `keys/keys.secret.json`, and registers everything; on
  testnet you approve a single wallet transaction. See
  [Step 1](#step-1--become-an-operator-in-the-dashboard).
- **With your own operator key**: one held in AWS or GCP KMS, Turnkey, a Ledger
  or Trezor, an encrypted keystore, or a browser wallet. The dashboard gives you
  the bundle without keys, your node generates its own keys on your host, and one
  script registers everything, asking your operator key for each signature.
  Neither the operator key nor the node's keys ever reach the dashboard. See
  [Onboard with your own operator key](#onboard-with-your-own-operator-key).

Either way, you don't edit any configuration by hand.

---

## Prerequisites

- **Hardware** (a single host running all containers):

  | Resource | Quiet chain         | Busy chain (e.g. a few blocks/s, months of history) |
  | -------- | ------------------- | ----------- |
  | CPU      | 4 vCPU              | 8 vCPU      |
  | Memory   | 8 GB                | 16–32 GB    |
  | Disk     | 200 GB SSD          | 300 GB+ NVMe SSD |
  | Network  | Reliable, unmetered | Reliable, unmetered; fast enough to download the snapshot (~90 GB) |

  Most of this is the **Nitro follower** (`nitro-follower`), which independently
  re-executes ArbOS from the feed — it is CPU-bursty during sync/catch-up and holds
  the chain state on disk (grows with the chain). Undersized hosts are the most
  common cause of a node that "won't start" or falls behind: a CPU-starved follower
  can't complete its L1 TLS handshake and crash-loops, taking the vn-node with it.
  SSD (not HDD) is required for acceptable follower sync. The DVN tells you which
  column your network is in; scale up if the follower lags.

- **Docker** with **Compose v2** (`docker compose`, not `docker-compose`).
  Images are published for `linux/amd64` and `linux/arm64`.
- In the dashboard: a **wallet** (MetaMask or any injected wallet) holding a
  little of the parent chain's native token to fund your operator key: under
  0.01 HYPE on HyperEVM. On networks with a real staking token it also needs the
  stake; on testnets the operator key mints it.
- With your own operator key: the key's address holding a little native token
  for gas (under 0.01 HYPE on HyperEVM) and the staking token you'll stake, and
  **Foundry** (`cast`) and **jq** on the machine that signs.
- Your own **parent-chain RPC endpoint** (e.g. a free Alchemy or QuickNode key).
  The node, relay sidecar and follower all read the parent chain continuously;
  public endpoints rate-limit and will throttle your node. You do **not** need an
  L2 RPC — the bundle runs its own Nitro follower.
- Inbound **`8880/tcp`** reachable from the internet (relay peer-to-peer).

---

## Step 1 — Become an operator in the dashboard

**Permissioned networks.** A network can require operators to be approved before
they register (an operator whitelist). If yours does and your wallet isn't
approved yet, send your **operator wallet address** to your Conduit contact and
wait for confirmation before you start; otherwise registration fails partway
through.

**Staying in the set.** Run your node continuously. An operator whose node stops
signing, or that misbehaves, can be removed from the operator set: jailed for a
period, or blacklisted. Removal doesn't slash: your stake stays in your vault,
and when the jail ends (or the blacklist is lifted) you rejoin from the dashboard
with the same vault and stake.

1. Open the DVN dashboard and connect your operator wallet.
2. Click **Become an operator** and follow the steps:
   - **Stake amount** — choose how much to stake.
   - **Keys** — the dashboard generates your operator key and your node's keys.
     Enter your parent-chain RPC URL and **download your bundle**. Nothing is
     funded or sent until you have it, so a closed tab never strands anything.
   - **Access** (permissioned networks only) — send the operator address shown
     to Conduit, then click **Check again** once you're whitelisted.
   - **Fund** — approve **one** wallet transaction that sends gas to your
     operator key.
   - **Register** — the operator key registers your keys, registers you as an
     operator, opts you into the network and your vault, and deposits your
     stake **for your wallet**. On testnets it mints the stake first; with a
     real staking token, your wallet approves and deposits it (two more
     prompts).

Your keys are generated **in your browser** and are only ever written into the
zip you download — they are never sent to Conduit or anywhere else. Keep the zip
somewhere safe. If anything is interrupted after the download, reopen the
dashboard, choose **Manage it with its keys.secret.json** and upload
`keys/keys.secret.json`: it picks up where it stopped.

The bundle contains:

- `docker-compose.yml`, `scripts/` — the node itself (this repository)
- `.env` — every setting, filled in for this network
- `keys/keys.secret.json` — your **private keys**: the operator key (`operator`), the
  node's BLS keys and its p2p identity. **Back this up and keep it secret.**
- `keys/secret-keys.txt`, `keys/network.env` — derived from the above; read by the node

---

## Onboard with your own operator key

Use this when your operator key lives where the dashboard can't reach it (AWS or
GCP KMS, Turnkey, a Ledger or Trezor, an encrypted keystore), or when you want
the node's keys generated on the node host. The operator key never comes near the
node or the dashboard: `scripts/register.sh` asks it for every signature through
Foundry's `cast`.

Before you start:

- The operator key's address holds a little native token for gas (under 0.01
  HYPE on HyperEVM) and the staking token you'll stake. You bring both.
- On a permissioned network, send that address to your Conduit contact and wait
  until it's whitelisted. `register.sh` checks, and stops before sending anything
  if it isn't.

**1. Download the bundle.** In the dashboard, click **Become an operator**, then
**Use your own operator key** (no wallet connection needed). You can enter your
operator address, your parent-chain RPC and a snapshot link now, or skip them:
the next step asks for anything left empty.

**2. Generate the node's keys**, on the node host, in the bundle folder:

```bash
unzip dvn-operator-*.zip && cd dvn-operator-*/
docker compose run --rm onboard
```

It asks for whatever `.env` left empty: your parent-chain RPC (checked against
the network), your operator address (`cast wallet address --aws` prints a KMS
key's; use your own signer flag), and the snapshot link (Enter skips it). It saves
them to `.env`, generates the node's keys, and writes:

| File | |
| ---- | - |
| `keys/keys.secret.json` | **Private.** The node's BLS keys and p2p key. Back it up; never share it. |
| `keys/secret-keys.txt` | **Private.** The relay sidecar's copy of the header BLS key and p2p key. |
| `keys/network.env` | This network's contract addresses. |
| `keys/registration.json` | Public: the node's public keys and their ownership proofs, bound to your operator address. |

Nothing needs uploading anywhere: the node reads these files where they are.
Re-running reuses the same keys. To run it without prompts, pass the values as
flags: `docker compose run --rm -T onboard --l1-rpc <url> --operator <address>
--snapshot-url <link>`.

**3. Register**, on the machine that holds your operator key, in the bundle folder:

```bash
./scripts/register.sh --aws
```

The flag says how to sign, and is passed to `cast` as-is:

| Signer | Flag |
| ------ | ---- |
| AWS KMS | `--aws` (with `AWS_KMS_KEY_ID` and your usual AWS credentials) |
| GCP KMS | `--gcp` (with `GCP_PROJECT_ID`, `GCP_LOCATION`, `GCP_KEY_RING`, `GCP_KEY_NAME`, `GCP_KEY_VERSION`) |
| Turnkey | `--turnkey` (with `TURNKEY_API_PRIVATE_KEY`, `TURNKEY_ORGANIZATION_ID`, `TURNKEY_ADDRESS`) |
| Ledger / Trezor | `--ledger` / `--trezor` (confirm each signature on the device) |
| Encrypted keystore | `--account <name>` or `--keystore <path>` |
| Browser wallet | `--browser` |

It asks who owns the stake and how much to stake, shows everything it will send,
and asks once. Then it signs one key-ownership message (your operator address is
also one of your registered keys, and proves it by signing) and sends the
transactions: three `setKey` calls, Symbiotic operator registration, the network
opt-in, joining the operator set (which creates your vault), the vault opt-in,
and approving and depositing your stake. Each step is read from the chain first,
so running it again after an interruption only sends what's missing.

- `--simulate` rehearses all of it on a local fork of the parent chain (needs
  Foundry's `anvil`): nothing is sent.
- `--stake <amount>` (in whole tokens) and `--stake-owner <address>` answer the
  questions in advance; `--yes` skips the confirmation.
- **Stake owner.** The operator pays for the stake, but it's deposited for the
  stake owner, which gets the vault shares: only it can withdraw. It defaults to
  the operator; it can be any address you control, such as another key, a hardware
  wallet or a Safe.

If the machine that signs isn't the node host, copy the bundle folder there
without `keys/keys.secret.json` and `keys/secret-keys.txt`: the script only needs
`.env`, `keys/registration.json` and `scripts/`.

**4. Start the node:** `docker compose up -d` (see [Step 2](#step-2--run-the-node)
for the snapshot and what to expect).

Later, from the same folder:

- `./scripts/register.sh status` — your keys, opt-ins, operator-set membership,
  vault and stake (`--stake-owner <address>` for that owner's stake and
  withdrawals).
- `./scripts/register.sh leave <signer>` — opt out and leave the operator set.
- `./scripts/register.sh withdraw <signer>` — run with the **stake owner's**
  signer: withdraws its stake. It prints when the stake can be claimed (the
  vault's withdrawal delay); then `./scripts/register.sh claim <signer>`.
- `./scripts/register.sh <signer>` again to rejoin after a removal: keys and
  stake are unchanged.

---

## Step 2 — Run the node

```bash
unzip dvn-operator-*.zip
cd dvn-operator-*/
docker compose up -d
```

**Start from a snapshot** if the DVN publishes one: it saves re-executing the chain
from genesis, which takes days on a long-lived chain. Before `docker compose up
-d`, either download it into the bundle's `snapshot/` folder (the DVN's full-node
snapshot is in a requester-pays bucket: you need a Google Cloud project with
billing), or use a link the DVN gave you (entered in the dashboard, or
`FOLLOWER_SNAPSHOT_URL` in `.env`):

```bash
gcloud storage cp gs://conduit-networks-snapshots/<chain>/full/latest.tar ./snapshot/ --billing-project=<your-project>
docker compose up -d
```

`docker compose up -d` then restores the snapshot into the follower's volume and
waits until that's done (from minutes for a local file, to an hour or two for a
link). Follow it from another terminal:

```bash
docker compose logs -f nitro-follower-restore
```

If you interrupt `up -d`, the restore carries on in the background; run
`docker compose up -d` again and it waits for it. See
[Start from a snapshot](#start-from-a-snapshot).

Check status:

```bash
docker compose logs -f
curl -s localhost:9090/health
```

The follower then catches up to the head of the L2 chain: from the snapshot's
block if you used one, otherwise from genesis, which can take days on a
long-lived chain. Your stake joins the validator set at the **next epoch
boundary**, so your node starts signing up to one epoch after you register; the
dashboard shows you as an operator from then on.

To stop:

```bash
docker compose down
```

### Managing your operator

Open the dashboard with the wallet that owns your stake, click **Become an
operator**, choose **Manage it with its keys.secret.json** and upload
`keys/keys.secret.json`. From there you can:

- **Leave and withdraw** — the operator key opts out and unregisters; your
  wallet withdraws its stake, and claims it once the vault's withdrawal delay
  has passed (come back and upload the file again to claim). Then
  `docker compose down`.
- **Rejoin** — if you were removed from the operator set (below) and are
  allowed back, one transaction re-registers you (plus any opt-ins you dropped).
  Your keys and stake are unchanged, so a node still running with them resumes
  signing from the next epoch.

If the operator key runs low on gas for these, the dashboard asks your wallet to
top it up first.

With your own operator key, use `scripts/register.sh` instead (`status`, `leave`,
`withdraw`, `claim`, or no command to rejoin): see
[Onboard with your own operator key](#onboard-with-your-own-operator-key).

### Removal from the operator set

Conduit can remove an operator from the set: jail it for a period, blacklist it,
or, on a permissioned network, take it off the whitelist. Removal unregisters
the operator at once and takes effect in the validator set at the next epoch.
It is not slashing: your stake stays in your vault, and your opt-ins and keys
are untouched. Nothing re-registers you
automatically: once a jail ends (or a blacklist is lifted), rejoin from the
dashboard, or with `./scripts/register.sh <signer>` if you onboarded with your own
operator key. You can withdraw your stake at any time, removed or not.

---

## STF (state-transition) verification

The bundle always runs a **co-located Nitro follower** that feed-follows the chain
and independently re-executes ArbOS. The node reads L2 from that follower (a node
_you_ control) and signs its post-state root into every attestation, so a quorum
becomes a proof that the operators agree on the computed state — not just on what
the sequencer reported. This is on by default; `docker compose up -d` starts it.

The `FOLLOWER_*` values (feed URL, chainInfo URL, DA mode and endpoint) come
filled in from the dashboard. If the parent chain has blobs (Ethereum, Sepolia),
the follower also needs a parent-chain beacon endpoint (`L1_BEACON_URL`); the
dashboard asks for it when it applies. HyperEVM has no blobs, so none is needed
there.

How it fits together:

- A one-shot `nitro-follower-init` container runs first: it fetches this chain's
  `chainInfo.json` from `FOLLOWER_CHAIN_INFO_URL` and unwraps it into a shared
  volume (a small `alpine`+`jq` image, so it doesn't depend on the Nitro image
  shipping jq). The follower waits for it via `service_completed_successfully`.
- The follower exposes JSON-RPC on `8449` and has a healthcheck (its RPC answering
  `eth_chainId`). The `vn-node` waits for the follower to be healthy
  (`depends_on: service_healthy`) before starting, so it never crash-restarts while
  the follower boots. The node dials `http://nitro-follower:8449` for L2.
- The follower's first sync re-executes history from the feed and can take a while
  depending on chain size, unless it starts from a snapshot (below).

### Start from a snapshot

Re-executing a chain from genesis takes days or weeks once it has run a while.
The DVN publishes a snapshot of a full node's database instead (refreshed
periodically: the DVN tells you how often), as a tar of the node's data
directory. The restore takes it from one of two places:

**A file in `snapshot/`.** The DVN's snapshots are in a Google Cloud Storage
bucket that's requester-pays: the download (~90 GB for a busy chain, ~$11 of
Google's egress) is billed to your own Google Cloud project. You need the
[`gcloud` CLI](https://cloud.google.com/sdk/docs/install), logged in
(`gcloud auth login`), and a project with billing enabled on which your account
has `roles/serviceusage.serviceUsageConsumer` (project Owners and Editors do).
From the bundle folder:

```bash
gcloud storage objects describe gs://conduit-networks-snapshots/<chain>/full/latest.tar   --billing-project=<your-project> --format="value(size,updated)"     # size, and when it was taken
gcloud storage cp gs://conduit-networks-snapshots/<chain>/full/latest.tar ./snapshot/ --billing-project=<your-project>
docker compose up -d
rm snapshot/latest.tar     # once the node is up: it isn't used again
```

`gcloud` downloads in parallel and checks the file against the bucket's checksum;
until it's done the file is `latest.tar_.gstmp`, and `docker compose up -d` stops
with a message rather than start the follower from genesis. A snapshot split into
parts (`snapshot_part_*.tar.part`, over 5 TB) works the same: download the parts
into `snapshot/`. This needs the snapshot's size free twice over until you delete
the file.

**A link** (a public URL, or a signed one the DVN sent you). Enter it in the
dashboard's **Keys** step, or set it in `.env`:

```bash
FOLLOWER_SNAPSHOT_URL=https://...
```

It's streamed straight into the volume (`curl | tar -x`), so it needs the
snapshot's size free only once. A file in `snapshot/` wins over a link.

Either way, on `docker compose up -d` the one-shot `nitro-follower-restore`
container checks the follower's volume. If it's empty, it extracts the snapshot
into it, hands the files to the follower's user, and records the snapshot's state
scheme. The follower then starts with that scheme (`path` for the DVN's
snapshots: Nitro refuses a database written with a different one) and catches up
only the blocks since the snapshot.

- **It runs only on an empty volume.** Once the follower has a database, a file
  left in `snapshot/` or a link left in `.env` (even an expired one) is ignored.
- **It checks first.** An unfinished download, an expired or wrong link, or a
  volume with too little free space fails at once with the reason.
- **It cleans up.** A failed link download is retried from the start
  (`FOLLOWER_SNAPSHOT_ATTEMPTS`, default 3); an interrupted restore is wiped and
  started over on the next `up -d`.
- **To start over** from a fresh snapshot: `docker compose down`, then
  `docker volume rm <project>_follower-data`, then `docker compose up -d`.
- **The follower image must be at least as new as the Nitro that wrote the
  snapshot** (v3.12 for the DVN's snapshots); the bundle's `NITRO_FOLLOWER_IMAGE`
  is.
- **A snapshot doesn't ask you to trust it.** Your follower re-executes every
  block after it, and your node signs the state roots it computes. A tampered
  snapshot would give state roots no other operator agrees with, so your
  signatures would never count toward a quorum: it can stall your node, not make
  it vouch for a bad state.

---

## Feed signatures

The follower gets new blocks from the chain's sequencer feed before they reach the
parent chain. The sequencer signs every feed message, and the follower accepts only
messages signed by a key the chain's SequencerInbox registers (as a sequencer or
batch poster). Nothing between the sequencer and your node — the relay, a proxy,
the network — can feed it a block the sequencer didn't produce. This is on by default
(`FOLLOWER_FEED_VERIFY=true` in `.env`).

- You hold no key for this: only the sequencer signs.
- The follower looks the signer up on the parent chain over `L1_RPC` when it first
  sees it, then caches the answer for an hour — not one call per block.
- The node's conflict watch applies the same rule: it compares only blocks the
  sequencer signed. If the sequencer signs a block that conflicts with one your node
  attested, the node keeps that signed message in `GET /v1/integrity`
  (`sequencerFeed.last.evidence`). With the L2 chain id, anyone can recover the
  signer from it and check that the sequencer offered two blocks at one height.
- `GET /v1/integrity` shows `sequencerFeed.signatures.verified` climbing while the
  feed is signed and checked.

Set `FOLLOWER_FEED_VERIFY=false` only on a chain whose sequencer doesn't sign its feed.
There, a follower that requires signatures drops the feed and advances only as batches
land on the parent chain.

### Signed feed archive (optional)

Most operators don't need this; it is off by default. Turn it on
(`FEED_ARCHIVE=true` in `.env`) if something you run reads the sequencer feed and
needs every block with the sequencer's signature, such as an enclave that trusts
nothing else.

A feed relay replays only what it still holds in memory, which Nitro trims each time a
batch lands on the parent chain. A reader that was away longer than that reconnects past
where it stopped. The blocks in between are on the parent chain, but without the
sequencer's signature. With the archive on, the node keeps every signed feed message
unchanged and serves them on `:9090`, the same way Nitro v3.12.1+ feed readers fill gaps:

| Endpoint | Returns |
|---|---|
| `GET /feed/v1/info` | `{"chainId", "feedVersion": 1, "chunkSize": 64}` |
| `GET /feed/v1/chunk/{start}` | `{"version": 1, "messages": [...]}`: the 64 messages from `start` (a multiple of 64), gzipped when the client accepts it |
| `GET /feed/v1/status` | what the archive holds, and any gaps |

Point a Nitro reader at it with
`--node.feed.input.rest.enable --node.feed.input.rest.url=http://<this host>:9090`.
A custom reader verifies each message's `signatureV2` exactly as it would on the
websocket.

- It keeps only messages signed by a key the SequencerInbox registers, and serves a chunk
  once all its blocks are on the parent chain and match your follower. A served chunk
  never changes.
- It holds messages from when you turned it on, for `FEED_ARCHIVE_RETENTION` (default
  `120h`, by L2 block time).
- If the node itself was down longer than the relay replays, it has a gap too.
  `FEED_ARCHIVE_UPSTREAM` names other archives to fill it from, such as the one the DVN
  publishes. Every message is checked against the sequencer's signature and your
  follower, so they needn't be trusted.
- `:9090` is published on `127.0.0.1` only. If the reader runs on another machine, put
  a GET-only reverse proxy in front of it (see [Ports](#ports)) rather than publishing
  the port.

---

## Ports

| Port   | Service        | Purpose                       | Exposed on         |
| ------ | -------------- | ----------------------------- | ------------------ |
| `8880` | relay-sidecar  | libp2p (peer connectivity)    | **all interfaces** |
| `8080` | relay-sidecar  | relay API                     | `127.0.0.1` only   |
| `9090` | vn-node        | attestation + health API (and `/feed/v1/*` with `FEED_ARCHIVE`) | `127.0.0.1` only   |
| `8449` | nitro-follower | follower JSON-RPC             | `127.0.0.1` only   |
| `8450` | nitro-follower | follower WebSocket (newHeads) | `127.0.0.1` only   |

Only `8880/tcp` needs to be reachable from outside; open it if you are behind
NAT or a firewall, or the node may struggle to join the relay network.

**Keep the others on `127.0.0.1`.** The relay API signs any message it is sent
with your node's BLS key — it has no authentication — so anyone who can reach
`8080` can make your node sign things you never verified. Docker publishes ports
around host firewalls such as `ufw`, so the bind address in `docker-compose.yml`
is what keeps these private. To serve the attestation API to other machines, put
an authenticated or GET-only reverse proxy in front of `127.0.0.1:9090` rather
than publishing the port.

---

## Upgrading

When the DVN announces a new release, bump `VN_NODE_TAG` (and `RELAY_TAG` if it
changes) in `.env` and update `docker-compose.yml` and `scripts/` from this
repository at the same tag, then:

```bash
docker compose pull
docker compose up -d
```

Your keys in `./keys/` are preserved across upgrades.

### Relay sidecar sync time

The relay sidecar keeps a rolling window of recent epochs (`RELAY_RETENTION_EPOCHS`, default 144).
On a **fresh** data volume it starts from the recent past rather than replaying the network's entire
history, so joining an established network takes minutes instead of hours.

This start-point optimisation only applies to an empty volume. A sidecar that already synced from
genesis keeps its history and just begins pruning. To reclaim that space and get the fast start:

```bash
docker compose down -v      # deletes the sidecar volume — keys in ./keys/ are NOT affected
docker compose up -d
```

Set `RELAY_RETENTION_EPOCHS=0` to keep full history instead (archive node). It cannot go below
**144**: the node signs attestations that can reference epochs up to 120 back, and if the sidecar
had pruned one, those signatures would never produce a proof — so the sidecar refuses to start.

That value only governs validator sets, which are tiny. Disk usage comes from proofs and signatures
(~3.5 KB per L2 block), bounded separately by `RELAY_DATA_RETENTION_EPOCHS`. The dashboard sets it to about
one day's worth for the network's epoch length, e.g. `24` at 1-hour epochs.

---

## Security notes

- `./keys/keys.secret.json` holds your private keys. Back it up securely; anyone
  with it controls your node's signing keys **and your operator**: they could
  change its registered keys or take it out of the set. It is git-ignored —
  never commit it.
- It **can't** move your stake: the vault shares belong to your wallet, and only
  your wallet can withdraw them.
- Your wallet's private key is never needed by, or given to, the node.
- With your own operator key, `keys/keys.secret.json` holds only the node's keys:
  anyone with it can sign as your node, but can't act as your operator or touch
  your stake. The operator key stays in your KMS, hardware wallet or keystore;
  `register.sh` only asks it for signatures. `keys/registration.json` is public.
- The `.env` contains your RPC URL (which may embed a provider key) but no
  private keys.

---
