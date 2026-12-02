#!/usr/bin/env bash
# register.sh — register this bundle's operator on-chain, signing with your
# operator key wherever it lives: AWS or GCP KMS, Turnkey, a Ledger or Trezor, an
# encrypted keystore, a browser wallet. The key never comes here: cast asks your
# signer for each signature.
#
# Run it from the bundle folder after `docker compose run --rm onboard`, which
# wrote keys/registration.json: your node's public keys and their ownership
# proofs, bound to your operator address. Re-running is safe: each step is read
# from the chain first and only what's missing is sent.
#
#   ./scripts/register.sh [join] <signer> [--stake <amount>] [--stake-owner <address>]
#        register your keys and operator, opt in, join the operator set, and stake
#   ./scripts/register.sh status [--stake-owner <address>]
#   ./scripts/register.sh leave <signer>       opt out and leave the operator set
#   ./scripts/register.sh withdraw <signer>    the stake owner withdraws its stake
#   ./scripts/register.sh claim <signer>       ...and claims it once it unlocks
#
# <signer> is passed to cast as-is:
#   --aws                  AWS KMS: AWS_KMS_KEY_ID, plus AWS credentials (env, profile or role)
#   --gcp                  GCP KMS: GCP_PROJECT_ID, GCP_LOCATION, GCP_KEY_RING, GCP_KEY_NAME, GCP_KEY_VERSION
#   --turnkey              Turnkey: TURNKEY_API_PRIVATE_KEY, TURNKEY_ORGANIZATION_ID, TURNKEY_ADDRESS
#   --ledger | --trezor    a hardware wallet (confirm each signature on the device)
#   --account <name>       an encrypted keystore in ~/.foundry/keystores (or --keystore <path>)
#   --browser              a browser wallet (MetaMask, Rabby, ...)
#   --private-key <hex>    a raw key: testing only
#
# Options:
#   --stake <amount>           tokens to stake, in whole tokens (e.g. 1000); asked for if not given.
#                              0 joins without stake (deposit into the operator's vault later).
#   --stake-owner <address>    who owns the stake: it gets the vault shares, and only it can withdraw.
#                              Default: the operator. The operator pays for the stake either way.
#   --rpc <url>                parent-chain RPC (default: L1_RPC in .env)
#   --simulate                 rehearse on a local fork of the parent chain (needs anvil): nothing is
#                              sent; your signer only signs the key-ownership message (no transaction)
#   --yes                      don't ask for confirmation
#
# Needs Foundry (cast; anvil for --simulate) and jq.

set -euo pipefail
export LC_ALL=C

BUNDLE="$(cd "$(dirname "$0")/.." && pwd)"
REG="$BUNDLE/keys/registration.json"
ZERO=0x0000000000000000000000000000000000000000

if [ -t 1 ]; then R=$'\033[31m' G=$'\033[32m' Y=$'\033[33m' B=$'\033[1m' N=$'\033[0m'; else R="" G="" Y="" B="" N=""; fi
die()  { echo "${R}✗${N} $*" >&2; exit 1; }
warn() { echo "${Y}⚠${N} $*" >&2; }
ok()   { echo "${G}✓${N} $*"; }

usage() {
    awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
    exit "${1:-0}"
}

# ── Arguments ─────────────────────────────────────────────────────────────────
CMD=join
case "${1:-}" in
    join | status | leave | withdraw | claim) CMD="$1"; shift ;;
    -h | --help | help) usage ;;
esac
SIGNER=()
STAKE="" OWNER="" RPC="" YES=false SIMULATE=false
while [ $# -gt 0 ]; do
    case "$1" in
        --stake) STAKE="${2:?--stake needs an amount}"; shift 2 ;;
        --stake=*) STAKE="${1#*=}"; shift ;;
        --stake-owner) OWNER="${2:?--stake-owner needs an address}"; shift 2 ;;
        --stake-owner=*) OWNER="${1#*=}"; shift ;;
        --rpc | --rpc-url) RPC="${2:?--rpc needs a URL}"; shift 2 ;;
        --rpc=* | --rpc-url=*) RPC="${1#*=}"; shift ;;
        --yes | -y) YES=true; shift ;;
        --simulate) SIMULATE=true; shift ;;
        -h | --help) usage ;;
        *) SIGNER+=("$1"); shift ;;
    esac
done

command -v cast >/dev/null || die "cast not found: install Foundry (https://getfoundry.sh: curl -L https://foundry.paradigm.xyz | bash, then foundryup)"
command -v jq >/dev/null || die "jq not found: install it (apt install jq, brew install jq, ...)"

# ── Helpers ───────────────────────────────────────────────────────────────────
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
same_addr() { [ "$(lower "$1")" = "$(lower "$2")" ]; }
first_word() { awk '{print $1}'; }

# call <to> <signature> [args...]: a view call; prints the result, fails on revert.
call() { cast call --rpc-url "$RPC" "$@" 2>/dev/null; }
# A uint result without cast's " [1e21]" suffix (0 if the call fails).
uint() { local v; v=$(call "$@") || v=0; printf '%s' "$v" | first_word; }
# A bool result (false if the call fails).
bool() { local v; v=$(call "$@") || v=false; printf '%s' "$v"; }

# ge <a> <b>: a >= b for non-negative decimal integers of any size.
ge() {
    local a="${1#"${1%%[!0]*}"}" b="${2#"${2%%[!0]*}"}"
    a="${a:-0}" b="${b:-0}"
    if [ "${#a}" -ne "${#b}" ]; then [ "${#a}" -gt "${#b}" ]; return; fi
    [[ "$a" > "$b" || "$a" == "$b" ]]
}
is_zero() { [ -z "${1#"${1%%[!0]*}"}" ]; }

trim_units() { sed -E 's/(\.[0-9]*[1-9])0+$/\1/; s/\.0+$//'; }
tokens() { cast format-units "$1" "$DECIMALS" | trim_units; }
# Native amounts to 4 decimals ("<0.0001" for dust).
native() {
    cast format-units "$1" 18 | awk '{ if ($1 > 0 && $1 < 0.0001) print "<0.0001"; else printf "%.4f\n", $1 }' | trim_units
}
fmt_time() { date -u -d "@$1" '+%Y-%m-%d %H:%M UTC' 2>/dev/null || date -u -r "$1" '+%Y-%m-%d %H:%M UTC'; }

interactive() { [ -t 0 ] && [ "$YES" != true ]; }
confirm() {
    [ "$YES" = true ] && return 0
    [ "$SIMULATE" = true ] && return 0
    [ -t 0 ] || die "Not running in a terminal: pass --yes to send without confirming."
    local a
    read -r -p "$1 [y/N] " a
    case "$a" in y | Y | yes | YES) return 0 ;; *) echo "Nothing sent."; exit 0 ;; esac
}

# ── This operator and network ─────────────────────────────────────────────────
[ -f "$REG" ] || die "No keys/registration.json. On your node host, in this folder, run: docker compose run --rm onboard"
[ "$(jq -r .version "$REG")" = 1 ] || die "keys/registration.json has a version this script doesn't know: use the register.sh from the same bundle."
OPERATOR=$(jq -r .operator "$REG")
CHAIN_ID=$(jq -r .chainId "$REG")
contract() { jq -r ".contracts.$1" "$REG"; }
KEY_REGISTRY=$(contract KEY_REGISTRY)
VPP=$(contract VOTING_POWER_PROVIDER)
VSD=$(contract VAL_SET_DRIVER)
NETWORK=$(contract NETWORK)
TOKEN=$(contract STAKING_TOKEN)
OP_REGISTRY=$(contract OPERATOR_REGISTRY)
NET_OPTIN=$(contract OPERATOR_NETWORK_OPT_IN_SERVICE)
VAULT_OPTIN=$(contract OPERATOR_VAULT_OPT_IN_SERVICE)
NKEYS=$(jq '.keys | length' "$REG")

if [ -z "$RPC" ] && [ -f "$BUNDLE/.env" ]; then
    RPC=$(sed -n 's/^L1_RPC=//p' "$BUNDLE/.env" | tail -1 | tr -d "\"'")
fi
[ -n "$RPC" ] || die "No parent-chain RPC: set L1_RPC in .env (onboard does) or pass --rpc <url>."
got=$(cast chain-id --rpc-url "$RPC" 2>/dev/null) || die "Can't reach the parent-chain RPC ($RPC)."
[ "$got" = "$CHAIN_ID" ] || die "That RPC serves chain $got, but this operator's network is on chain $CHAIN_ID."
case "$CHAIN_ID" in 998 | 999) NATIVE=HYPE ;; *) NATIVE=ETH ;; esac
SYMBOL=$(call "$TOKEN" "symbol()(string)" | tr -d '"') || SYMBOL="tokens"
DECIMALS=$(uint "$TOKEN" "decimals()(uint8)")

if [ "$SIMULATE" = true ]; then
    command -v anvil >/dev/null || die "--simulate needs anvil (part of Foundry)."
    port=8546
    while cast chain-id --rpc-url "http://127.0.0.1:$port" >/dev/null 2>&1; do port=$((port + 1)); done
    anvil --fork-url "$RPC" --port "$port" --auto-impersonate --silent >/dev/null 2>&1 &
    ANVIL_PID=$!
    trap 'kill "$ANVIL_PID" 2>/dev/null || true' EXIT
    for _ in $(seq 1 60); do
        cast chain-id --rpc-url "http://127.0.0.1:$port" >/dev/null 2>&1 && break
        sleep 0.5
    done
    RPC="http://127.0.0.1:$port"
    cast chain-id --rpc-url "$RPC" >/dev/null 2>&1 || die "The local fork didn't start (anvil --fork-url ... --port $port)."
    warn "Simulating on a local fork of chain $CHAIN_ID: nothing is sent to the real chain."
fi

SIGNER_ADDR=""
need_signer() {
    [ "${#SIGNER[@]}" -gt 0 ] || die "Say how to sign: e.g. --aws, --ledger or --account <name> (see ./scripts/register.sh --help)."
    local a
    a=$(cast wallet address "${SIGNER[@]}") || die "Couldn't get your signer's address (cast wallet address ${SIGNER[*]})."
    SIGNER_ADDR=$(cast to-check-sum-address "$a")
}
need_operator_signer() {
    need_signer
    same_addr "$SIGNER_ADDR" "$OPERATOR" || die "Your signer is $SIGNER_ADDR, but keys/registration.json is for operator $OPERATOR.
  Sign with the operator's key, or, if $SIGNER_ADDR is meant to be the operator, re-run onboard on the node host with
  --operator $SIGNER_ADDR (it keeps the node keys and redoes their proofs), then bring the new registration.json here."
}

BLOCK_GAS=""
# send <label> <to> <signature> [args...]: one transaction from the signer.
send() {
    local label="$1" to="$2" gas out status hash tries=0
    shift 2
    [ -n "$BLOCK_GAS" ] || BLOCK_GAS=$(cast block latest --field gasLimit --rpc-url "$RPC")
    echo "→ $label"
    while ! out=$(cast estimate --rpc-url "$RPC" --from "$SIGNER_ADDR" "$to" "$@" 2>&1); do
        # Symbiotic refuses an opt-out in the same second as the opt-in.
        if [[ "$out" == *OptOutCooldown* ]] && [ "$tries" -lt 5 ]; then
            tries=$((tries + 1))
            sleep 2
            continue
        fi
        echo "$out" >&2
        die "$label would revert (above). Nothing more was sent."
    done
    # Headroom: Symbiotic's contracts write time-keyed checkpoints, so a call
    # estimated in one second can cost more when it lands in the next.
    gas=$((out * 3 / 2))
    [ "$gas" -ge $((out + 150000)) ] || gas=$((out + 150000))
    [ "$gas" -le "$BLOCK_GAS" ] || gas="$BLOCK_GAS"
    if [ "$SIMULATE" = true ]; then
        out=$(cast send --rpc-url "$RPC" --unlocked --from "$SIGNER_ADDR" --gas-limit "$gas" --json "$to" "$@") || die "$label failed (above)."
    else
        out=$(cast send --rpc-url "$RPC" "${SIGNER[@]}" --gas-limit "$gas" --json "$to" "$@") || die "$label failed (above)."
    fi
    status=$(printf '%s' "$out" | jq -r '.status // empty' 2>/dev/null || true)
    hash=$(printf '%s' "$out" | jq -r '.transactionHash // empty' 2>/dev/null || true)
    [ "$status" = "0x1" ] || [ "$status" = "1" ] || die "$label reverted (tx ${hash:-unknown})."
    echo "  ${G}✓${N} $hash"
}

vault_of() {
    local v
    v=$(call "$VPP" "getAutoDeployedVault(address)(address)" "$1") || v="$ZERO"
    printf '%s' "$v"
}

next_epoch() {
    local t
    t=$(uint "$VSD" "getNextEpochStart()(uint48)")
    is_zero "$t" || echo "$(fmt_time "$t")"
}

# ── status ────────────────────────────────────────────────────────────────────
cmd_status() {
    local i tag type key cur vault owner
    echo "${B}Operator $OPERATOR${N} (chain $CHAIN_ID)"
    for i in $(seq 0 $((NKEYS - 1))); do
        tag=$(jq -r ".keys[$i].tag" "$REG") type=$(jq -r ".keys[$i].type" "$REG") key=$(jq -r ".keys[$i].key" "$REG")
        cur=$(call "$KEY_REGISTRY" "getKey(address,uint8)(bytes)" "$OPERATOR" "$tag" || echo 0x)
        if same_addr "$cur" "$key"; then s="registered (this node's key)"
        elif [[ "$cur" =~ [1-9a-fA-F] ]]; then s="${Y}a different key is registered${N}"
        else s="not registered"; fi
        printf '  key tag %-3s %-8s %s\n' "$tag" "($(echo "$type" | tr '[:lower:]' '[:upper:]'))" "$s"
    done
    printf '  Symbiotic operator     %s\n' "$(bool "$OP_REGISTRY" "isEntity(address)(bool)" "$OPERATOR")"
    printf '  network opt-in         %s\n' "$(bool "$NET_OPTIN" "isOptedIn(address,address)(bool)" "$OPERATOR" "$NETWORK")"
    printf '  in the operator set    %s\n' "$(bool "$VPP" "isOperatorRegistered(address)(bool)" "$OPERATOR")"
    if [ "$(bool "$VPP" "isWhitelistEnabled()(bool)")" = true ]; then
        printf '  whitelisted            %s\n' "$(bool "$VPP" "isOperatorWhitelisted(address)(bool)" "$OPERATOR")"
    fi
    local jailed
    jailed=$(uint "$VPP" "getOperatorJailedUntil(address)(uint48)" "$OPERATOR")
    if ! is_zero "$jailed" && [ "$jailed" -gt "$(date +%s)" ]; then printf '  jailed until           %s\n' "$(fmt_time "$jailed")"; fi
    if [ "$(bool "$VPP" "isOperatorBlacklisted(address)(bool)" "$OPERATOR")" = true ]; then printf '  %sblacklisted%s\n' "$R" "$N"; fi
    vault=$(vault_of "$OPERATOR")
    if same_addr "$vault" "$ZERO"; then
        echo "  vault                  none yet (created when it joins the operator set)"
    else
        printf '  vault                  %s (opted in: %s)\n' "$vault" "$(bool "$VAULT_OPTIN" "isOptedIn(address,address)(bool)" "$OPERATOR" "$vault")"
        printf '  total stake            %s %s\n' "$(tokens "$(uint "$vault" "activeStake()(uint256)")")" "$SYMBOL"
        owner="${OWNER:-$OPERATOR}"
        printf '  staked by %s  %s %s\n' "$owner" "$(tokens "$(uint "$vault" "activeBalanceOf(address)(uint256)" "$owner")")" "$SYMBOL"
        pending_withdrawals "$vault" "$owner" print
    fi
    local next
    next=$(next_epoch)
    [ -z "$next" ] || echo "  next validator-set capture: $next"
}

# ── join ──────────────────────────────────────────────────────────────────────
cmd_join() {
    need_operator_signer

    # Anything that would stop the operator joining, before signing anything.
    local registered jailed
    registered=$(bool "$VPP" "isOperatorRegistered(address)(bool)" "$OPERATOR")
    if [ "$registered" != true ]; then
        [ "$(bool "$VPP" "isOperatorBlacklisted(address)(bool)" "$OPERATOR")" != true ] \
            || die "$OPERATOR is blacklisted on this network: it can't join until the DVN lifts that."
        jailed=$(uint "$VPP" "getOperatorJailedUntil(address)(uint48)" "$OPERATOR")
        if ! is_zero "$jailed" && [ "$jailed" -gt "$(date +%s)" ]; then
            die "$OPERATOR is jailed until $(fmt_time "$jailed"): it can rejoin after that."
        fi
        if [ "$(bool "$VPP" "isWhitelistEnabled()(bool)")" = true ] \
            && [ "$(bool "$VPP" "isOperatorWhitelisted(address)(bool)" "$OPERATOR")" != true ]; then
            die "This network is permissioned and $OPERATOR isn't whitelisted yet: send it to the DVN, and run this again once they confirm."
        fi
    fi

    # What's missing.
    local steps=() labels=() i tag type key cur
    for i in $(seq 0 $((NKEYS - 1))); do
        tag=$(jq -r ".keys[$i].tag" "$REG") type=$(jq -r ".keys[$i].type" "$REG") key=$(jq -r ".keys[$i].key" "$REG")
        cur=$(call "$KEY_REGISTRY" "getKey(address,uint8)(bytes)" "$OPERATOR" "$tag" || echo 0x)
        if ! same_addr "$cur" "$key"; then
            steps+=("key:$i")
            labels+=("Register the $(echo "$type" | tr '[:lower:]' '[:upper:]') key (tag $tag)")
        fi
    done
    [ "$(bool "$OP_REGISTRY" "isEntity(address)(bool)" "$OPERATOR")" = true ] \
        || { steps+=(entity); labels+=("Register in the Symbiotic operator registry"); }
    [ "$(bool "$NET_OPTIN" "isOptedIn(address,address)(bool)" "$OPERATOR" "$NETWORK")" = true ] \
        || { steps+=(network); labels+=("Opt in to the network"); }
    local vault
    vault=$(vault_of "$OPERATOR")
    if [ "$registered" != true ]; then
        steps+=(join)
        if same_addr "$vault" "$ZERO"; then labels+=("Join the operator set (creates the operator's vault)")
        else labels+=("Rejoin the operator set (same vault and stake)"); fi
    fi
    if same_addr "$vault" "$ZERO" || [ "$(bool "$VAULT_OPTIN" "isOptedIn(address,address)(bool)" "$OPERATOR" "$vault")" != true ]; then
        steps+=(vault); labels+=("Opt in to the operator's vault")
    fi

    # A re-run (or a rejoin) with the stake already in the vault: nothing to ask.
    local vault_stake=0
    same_addr "$vault" "$ZERO" || vault_stake=$(uint "$vault" "activeStake()(uint256)")
    if [ "${#steps[@]}" -eq 0 ] && [ -z "$STAKE" ] && ! is_zero "$vault_stake"; then
        ok "Nothing to send: $OPERATOR is registered, opted in and in the operator set. (--stake <amount> adds stake.)"
        cmd_status
        return
    fi

    # The stake: who owns it, and how much the operator deposits for them.
    if [ -z "$OWNER" ]; then
        OWNER="$OPERATOR"
        if interactive; then
            local a
            read -r -p "Who should own the stake? It gets the vault shares; only it can withdraw. [Enter = the operator] " a
            OWNER="${a:-$OPERATOR}"
        fi
    fi
    OWNER=$(cast to-check-sum-address "$OWNER" 2>/dev/null) || die "The stake owner isn't an address: $OWNER"
    local owned=0 opbal amount_wei
    same_addr "$vault" "$ZERO" || owned=$(uint "$vault" "activeBalanceOf(address)(uint256)" "$OWNER")
    opbal=$(uint "$TOKEN" "balanceOf(address)(uint256)" "$OPERATOR")
    if [ -z "$STAKE" ]; then
        if ! is_zero "$vault_stake"; then
            STAKE=0
            interactive && read -r -p "The vault already holds $(tokens "$vault_stake") $SYMBOL ($(tokens "$owned") owned by $OWNER). Stake more? [0] " STAKE
            STAKE="${STAKE:-0}"
        elif interactive; then
            while [ -z "$STAKE" ]; do
                read -r -p "How much $SYMBOL to stake? (the operator holds $(tokens "$opbal")) " STAKE
            done
        else
            die "Pass --stake <amount> (in $SYMBOL; 0 to join without stake)."
        fi
    fi
    amount_wei=$(cast parse-units "$STAKE" "$DECIMALS" 2>/dev/null) || die "Not an amount: $STAKE"
    if ! is_zero "$amount_wei"; then
        ge "$opbal" "$amount_wei" || die "Staking $(tokens "$amount_wei") $SYMBOL needs that much in the operator ($OPERATOR), which holds $(tokens "$opbal"). Send it the $SYMBOL first."
        local allowance=0
        same_addr "$vault" "$ZERO" || allowance=$(uint "$TOKEN" "allowance(address,address)(uint256)" "$OPERATOR" "$vault")
        ge "$allowance" "$amount_wei" || { steps+=(approve); labels+=("Approve $(tokens "$amount_wei") $SYMBOL for the vault"); }
        steps+=(deposit); labels+=("Deposit $(tokens "$amount_wei") $SYMBOL, owned by $OWNER")
    fi

    if [ "${#steps[@]}" -eq 0 ]; then
        ok "Nothing to send: $OPERATOR is registered, opted in and in the operator set."
        cmd_status
        return
    fi

    # Gas: a rough upper bound per step at today's gas price, doubled: a node
    # only accepts a transaction the sender can pay its whole gas limit for at
    # the max fee, which is more than it ends up costing.
    local gas_total=0 s
    for s in "${steps[@]}"; do
        case "$s" in
            key:*) gas_total=$((gas_total + 450000)) ;;
            join) gas_total=$((gas_total + 1600000)) ;;
            deposit) gas_total=$((gas_total + 250000)) ;;
            *) gas_total=$((gas_total + 150000)) ;;
        esac
    done
    local price need have
    price=$(cast gas-price --rpc-url "$RPC")
    need=$((price * gas_total * 2))
    have=$(cast balance "$OPERATOR" --rpc-url "$RPC")
    ge "$have" "$need" || die "The operator ($OPERATOR) has $(native "$have") $NATIVE; these transactions can cost up to about $(native "$need") $NATIVE. Send it some $NATIVE first."

    echo
    echo "${B}Operator${N}  $OPERATOR (your signer)"
    if is_zero "$amount_wei"; then
        if is_zero "$vault_stake"; then
            warn "No stake: the operator joins the set but has no voting power until something is deposited into its vault."
        fi
    else
        echo "${B}Stake${N}     $(tokens "$amount_wei") $SYMBOL from the operator, owned by $OWNER$(same_addr "$OWNER" "$OPERATOR" && echo " (the operator)")"
    fi
    echo "${B}Gas${N}       up to about $(native "$need") $NATIVE (the operator has $(native "$have"))"
    echo "${B}To send${N}   (each signed by your signer)"
    for i in "${!labels[@]}"; do echo "  $((i + 1)). ${labels[$i]}"; done
    confirm "Sign and send?"
    echo

    local idx extra sig f
    for i in "${!steps[@]}"; do
        case "${steps[$i]}" in
            key:*)
                idx="${steps[$i]#key:}"
                tag=$(jq -r ".keys[$idx].tag" "$REG") type=$(jq -r ".keys[$idx].type" "$REG")
                key=$(jq -r ".keys[$idx].key" "$REG") extra=$(jq -r ".keys[$idx].extraData" "$REG")
                if [ "$type" = ecdsa ]; then
                    # The ECDSA key is the operator's own address: it proves it by
                    # signing the KeyOwnership message (EIP-712). No transaction.
                    echo "→ Sign the key-ownership message for tag $tag"
                    f=$(mktemp)
                    jq -c ".keys[$idx].typedData" "$REG" >"$f"
                    sig=$(cast wallet sign --data --from-file "$f" "${SIGNER[@]}") || { rm -f "$f"; die "Your signer didn't sign the key-ownership message."; }
                    rm -f "$f"
                    case "${sig#"${sig%??}"}" in 00) sig="${sig%??}1b" ;; 01) sig="${sig%??}1c" ;; esac
                    cast call --rpc-url "$RPC" --from "$OPERATOR" "$KEY_REGISTRY" "setKey(uint8,bytes,bytes,bytes)" \
                        "$tag" "$key" "$sig" "$extra" >/dev/null 2>&1 \
                        || die "The KeyRegistry rejects that signature for tag $tag: is your signer really $OPERATOR?"
                    echo "  ${G}✓${N} signed"
                else
                    sig=$(jq -r ".keys[$idx].signature" "$REG")
                fi
                send "${labels[$i]}" "$KEY_REGISTRY" "setKey(uint8,bytes,bytes,bytes)" "$tag" "$key" "$sig" "$extra"
                ;;
            entity) send "${labels[$i]}" "$OP_REGISTRY" "registerOperator()" ;;
            network) send "${labels[$i]}" "$NET_OPTIN" "optIn(address)" "$NETWORK" ;;
            join)
                send "${labels[$i]}" "$VPP" "registerOperator()"
                vault=$(vault_of "$OPERATOR")
                same_addr "$vault" "$ZERO" && die "Joining the operator set didn't create a vault for $OPERATOR."
                ;;
            vault) send "${labels[$i]}" "$VAULT_OPTIN" "optIn(address)" "$vault" ;;
            approve) send "${labels[$i]}" "$TOKEN" "approve(address,uint256)" "$vault" "$amount_wei" ;;
            deposit) send "${labels[$i]}" "$vault" "deposit(address,uint256)" "$OWNER" "$amount_wei" ;;
        esac
    done

    echo
    local next
    next=$(next_epoch)
    if [ "$SIMULATE" = true ]; then
        ok "Rehearsal complete: all ${#steps[@]} steps succeeded on the fork. Run again without --simulate to send them."
    else
        ok "Operator $OPERATOR is in the operator set (vault $vault)."
        [ -z "$next" ] || echo "  It joins the validator set at the next epoch boundary: $next."
        echo "  Start your node if it isn't running: docker compose up -d"
    fi
}

# ── leave ─────────────────────────────────────────────────────────────────────
cmd_leave() {
    need_operator_signer
    local steps=() labels=() vault i
    vault=$(vault_of "$OPERATOR")
    if [ "$(bool "$NET_OPTIN" "isOptedIn(address,address)(bool)" "$OPERATOR" "$NETWORK")" = true ]; then
        steps+=(network); labels+=("Opt out of the network")
    fi
    if ! same_addr "$vault" "$ZERO" && [ "$(bool "$VAULT_OPTIN" "isOptedIn(address,address)(bool)" "$OPERATOR" "$vault")" = true ]; then
        steps+=(vault); labels+=("Opt out of the operator's vault")
    fi
    if [ "$(bool "$VPP" "isOperatorRegistered(address)(bool)" "$OPERATOR")" = true ]; then
        steps+=(leave); labels+=("Leave the operator set")
    fi
    if [ "${#steps[@]}" -eq 0 ]; then
        ok "Nothing to send: $OPERATOR isn't in the operator set or opted in."
        return
    fi
    echo "${B}Operator${N}  $OPERATOR leaves; its stake stays in its vault until the owner withdraws it."
    for i in "${!labels[@]}"; do echo "  $((i + 1)). ${labels[$i]}"; done
    confirm "Sign and send?"
    for i in "${!steps[@]}"; do
        case "${steps[$i]}" in
            network) send "${labels[$i]}" "$NET_OPTIN" "optOut(address)" "$NETWORK" ;;
            vault) send "${labels[$i]}" "$VAULT_OPTIN" "optOut(address)" "$vault" ;;
            leave) send "${labels[$i]}" "$VPP" "unregisterOperator()" ;;
        esac
    done
    echo
    ok "$OPERATOR has left the operator set; it drops out of the validator set at the next epoch boundary."
    echo "  The stake owner withdraws with: ./scripts/register.sh withdraw <the owner's signer>"
    echo "  Then stop the node: docker compose down"
}

# ── withdraw / claim (the stake owner) ────────────────────────────────────────
owner_vault() {
    local vault
    vault=$(vault_of "$OPERATOR")
    same_addr "$vault" "$ZERO" && die "Operator $OPERATOR has no vault: nothing is staked with it."
    printf '%s' "$vault"
}

# pending_withdrawals <vault> <account> <print|claim>: withdrawals not yet
# claimed. A withdrawal is booked into the vault's next epoch and unlocks when
# that epoch ends.
CLAIMABLE=()
pending_withdrawals() {
    local vault="$1" account="$2" mode="$3" cur dur init e from amt
    cur=$(uint "$vault" "currentEpoch()(uint256)")
    dur=$(uint "$vault" "epochDuration()(uint48)")
    init=$(uint "$vault" "epochDurationInit()(uint48)")
    from=$((cur > 8 ? cur - 8 : 0))
    CLAIMABLE=()
    for e in $(seq "$from" $((cur + 1))); do
        amt=$(uint "$vault" "withdrawalsOf(uint256,address)(uint256)" "$e" "$account")
        if is_zero "$amt"; then continue; fi
        if [ "$(bool "$vault" "isWithdrawalsClaimed(uint256,address)(bool)" "$e" "$account")" = true ]; then continue; fi
        if [ "$e" -lt "$cur" ]; then
            CLAIMABLE+=("$e")
            if [ "$mode" = print ]; then
                printf '  withdrawal             %s %s, claimable now\n' "$(tokens "$amt")" "$SYMBOL"
            fi
        else
            printf '  withdrawal             %s %s, claimable from %s\n' "$(tokens "$amt")" "$SYMBOL" "$(fmt_time $((init + (e + 1) * dur)))"
        fi
    done
    return 0
}

cmd_withdraw() {
    need_signer
    local vault shares balance cur dur init
    vault=$(owner_vault)
    shares=$(uint "$vault" "activeSharesOf(address)(uint256)" "$SIGNER_ADDR")
    is_zero "$shares" && die "$SIGNER_ADDR has no stake in operator $OPERATOR's vault (the stake belongs to the address it was deposited for)."
    balance=$(uint "$vault" "activeBalanceOf(address)(uint256)" "$SIGNER_ADDR")
    cur=$(uint "$vault" "currentEpoch()(uint256)")
    dur=$(uint "$vault" "epochDuration()(uint48)")
    init=$(uint "$vault" "epochDurationInit()(uint48)")
    echo "${B}Withdraw${N}  all $(tokens "$balance") $SYMBOL that $SIGNER_ADDR has staked with operator $OPERATOR."
    echo "  It stops counting at once, and can be claimed from $(fmt_time $((init + (cur + 2) * dur)))."
    confirm "Sign and send?"
    send "Withdraw $(tokens "$balance") $SYMBOL" "$vault" "redeem(address,uint256)" "$SIGNER_ADDR" "$shares"
    echo
    ok "Withdrawal requested. From $(fmt_time $((init + (cur + 2) * dur))): ./scripts/register.sh claim <this signer>"
}

cmd_claim() {
    need_signer
    local vault e
    vault=$(owner_vault)
    pending_withdrawals "$vault" "$SIGNER_ADDR" claim
    if [ "${#CLAIMABLE[@]}" -eq 0 ]; then
        ok "Nothing to claim now for $SIGNER_ADDR."
        return
    fi
    confirm "Claim ${#CLAIMABLE[@]} withdrawal(s) to $SIGNER_ADDR?"
    for e in "${CLAIMABLE[@]}"; do
        send "Claim the withdrawal from vault epoch $e" "$vault" "claim(address,uint256)" "$SIGNER_ADDR" "$e"
    done
    ok "Claimed: the $SYMBOL is back in $SIGNER_ADDR."
}

case "$CMD" in
    join) cmd_join ;;
    status) cmd_status ;;
    leave) cmd_leave ;;
    withdraw) cmd_withdraw ;;
    claim) cmd_claim ;;
esac
