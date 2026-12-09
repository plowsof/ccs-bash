#!/usr/bin/env bash
# update-pins.sh [step]...: move this repository's pins to upstream's newest, each checked as when
# pinned by hand. The same file in ccs-bash, ccs-front-bash and ccs-front-hugo: a step that has
# nothing to pin in a repository says so and does nothing. Default: every step but tor-keys.
#   images      container/images to StageX's latest; their signatures stored and checked (two or
#               more maintainers each: update-sigs.sh, verify-images.sh)
#   dockerfiles the Dockerfiles' "FROM stagex/...@sha256:" to container/images' digests; any other
#               "FROM image:tag@sha256:" to its tag's digest, which nothing here can check (said so)
#   tor         Tor's newest release (container/sources.lock): its .sha256sum signed by two of the
#               signers in container/tor-keys.asc
#   monero      the wallet-rpc image and the regtest to getmonero.org's hashes.txt, signed by
#               binaryFate's key (the fingerprint and the key file's sum the Dockerfile pins)
#   releases    only reports newer ccs-front-bash and ccs-front-hugo releases than the regtest uses
#   tor-keys    refresh tor-keys.asc from the fingerprints in sources.lock (keys.openpgp.org); a new
#               fingerprint in the diff is a new signer: check it with Tor first
# Versions written in the docs: container/pin-docs lists where; the bot updates them there.
# The upstream workflow runs it weekly and opens a pull request with the diff: nothing moves
# without review. A Markdown report goes to $PINS_SUMMARY (default: stdout), progress to stderr.
# Each step stands alone: one whose check fails is undone (its files as they were) and listed
# under "Needs a person", the others kept, and it exits 1, so the run goes red and GitHub emails.
# Needs docker (buildx imagetools only: no image is pulled), gpg, jq, curl.
set -euo pipefail
here=$(dirname "$(readlink -f "$0")")
repo=$(git -C "$here" rev-parse --show-toplevel)
summary=${PINS_SUMMARY:-/dev/stdout}
exec 3>&1
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

say() { echo "$*" >&2; }
note() { printf '%s\n' "$@" >> "$summary"; }
# die MESSAGE: stop this step; MESSAGE goes under "Needs a person"
die() { echo "error: $*" >&2; printf -- '- %s\n' "$*" >> "$tmp/problems"; exit 1; }
# heads_up MESSAGE: not a failure, but for a person to see (the report, and a warning on the run)
heads_up() {
    say "note: $*"; printf -- '- %s\n' "$*" >> "$tmp/heads-up"
    # to fd 3, the script's own stdout: GitHub reads it there even from inside a $(...)
    if [[ ${GITHUB_ACTIONS:-} == true ]]; then echo "::warning title=update-pins::$*" >&3; fi
}
# newer A B: true if version B sorts after A
newer() { [[ $1 != "$2" && $(printf '%s\n' "$1" "$2" | sort -V | tail -n 1) == "$2" ]]; }
# replace FILE OLD NEW [LINE-REGEX]: replace the literal OLD with NEW (on lines matching LINE-REGEX
# only, if given); fails if nothing was replaced
replace() {
    [[ -n $2 ]] || return 1
    old=$2 new=$3 only=${4:-} awk '
        BEGIN { old = ENVIRON["old"]; new = ENVIRON["new"]; only = ENVIRON["only"] }
        (only == "" || $0 ~ only) && (i = index($0, old)) {
            out = ""
            while (i) { out = out substr($0, 1, i - 1) new; $0 = substr($0, i + length(old)); i = index($0, old) }
            $0 = out $0; n++
        }
        { print }
        END { exit n ? 0 : 1 }
    ' "$1" > "$tmp/replaced" || return 1
    cat "$tmp/replaced" > "$1"
}
# keyring NAME KEYS: a fresh GNUPGHOME with KEYS imported; the fingerprints listed at the top of
# KEYS ("#   <fingerprint> ...") into $tmp/NAME.trusted
keyring() {
    export GNUPGHOME=$tmp/$1.gnupg
    install -d -m 700 "$GNUPGHOME"
    gpg -q --batch --import "$2" 2> /dev/null
    sed -nE 's/^#   ([0-9A-F]{40}) .*/\1/p' "$2" > "$tmp/$1.trusted"
    [[ -s $tmp/$1.trusted ]] || die "$2 lists no fingerprints"
}

# ---- versions in the docs: container/pin-docs, "<name> <file> <regex of the line>" ----
# doc_rows NAME: the "<file> <regex>" of each line pin-docs gives NAME
doc_rows() {
    local line
    [[ -f $here/pin-docs ]] || return 0
    while IFS= read -r line; do
        [[ $line == "$1 "* ]] && printf '%s\n' "${line#"$1 "}"
    done < "$here/pin-docs"
    return 0
}
# doc_version NAME OLD NEW: NEW for OLD on each line pin-docs gives NAME. A line that gives
# another version (the docs were behind) and only that one is set to NEW too; else a heads-up.
doc_version() {
    local row file regex was
    while IFS= read -r row; do
        file=${row%% *} regex=${row#* }
        replace "$repo/$file" "$2" "$3" "$regex" && continue
        was=$(grep -E "$regex" "$repo/$file" | grep -oE '[0-9]+(\.[0-9]+)+(p[0-9]+)?' | sort -u) || was=''
        if [[ -n $was && $was != *$'\n'* ]] && replace "$repo/$file" "$was" "$3" "$regex"; then
            heads_up "$file said $1 $was, not $2 as pinned: now $3"
        else
            heads_up "$file: $1 $2 isn't on its line ($regex); put in $3 by hand"
        fi
    done < <(doc_rows "$1")
}
# the files pin-docs names (a step that updates versions in them may change them)
doc_files() {
    [[ -f $here/pin-docs ]] || return 0
    awk '!/^#/ && NF >= 3 { print $2 }' "$here/pin-docs" | sort -u
}

# ---- StageX images ----
# hub_tags IMAGE: Docker Hub's newest tags of IMAGE (stagex/...), "<tag> <digest>" lines; empty if
# Hub doesn't answer (the versions are only for the report and the docs)
hub_tags() {
    local f=$tmp/tags-${1//\//_}
    [[ -f $f ]] || curl -fsS --max-time 60 "https://hub.docker.com/v2/repositories/$1/tags?page_size=100&ordering=last_updated" \
        | jq -r '.results[] | "\(.name) \(.digest)"' > "$f" 2> /dev/null || : > "$f"
    cat "$f"
}
# version_of IMAGE DIGEST: the package version StageX tagged DIGEST with (empty if none: a rebuild
# of the same version moves the tag to the new digest)
version_of() { hub_tags "$1" | awk -v d="$2" '$2 == d && $1 != "latest" && $1 !~ /^sx/ { print $1; exit }'; }
# release_of IMAGE DIGEST: the newest StageX release (sxYYYY.MM.N) that has DIGEST
release_of() { hub_tags "$1" | awk -v d="$2" '$2 == d && $1 ~ /^sx[0-9]{4}\./ { print $1 }' | sort -V | tail -n 1; }

images() {
    local line name ref image old new moved=() v_old v_new release='' row file regex was
    while IFS= read -r line; do
        if [[ $line == \#* || -z $line ]]; then printf '%s\n' "$line"; continue; fi
        read -r name ref <<< "$line"
        image=${ref%@*} old=${ref#*@}
        new=$(docker buildx imagetools inspect "$image:latest" | awk '/^Digest:/ { print $2 }')
        [[ $new =~ ^sha256:[0-9a-f]{64}$ ]] || die "$name: no digest for $image:latest"
        [[ $new == "$old" ]] || moved+=("$name $image $old $new")
        printf '%s\n' "${line/"$old"/"$new"}"
    done < "$here/images" > "$tmp/images"
    if ((${#moved[@]} == 0)); then say "images: every pin is StageX's latest"; return; fi
    cat "$tmp/images" > "$here/images"
    touch "$tmp/moved"
    say "images: ${#moved[@]} moved; storing and checking their signatures"
    # also records them in sigs-verified (verify-images.sh --record)
    "$here/update-sigs.sh" || die "images: StageX's signatures couldn't be fetched or recorded; none of the ${#moved[@]} moved"
    "$here/verify-images.sh" || die "images: not every image is signed by two StageX maintainers; none of the ${#moved[@]} moved"

    note "### StageX images (container/images)" "" "Each signed by two or more StageX maintainers (\`verify-images.sh\`)." ""
    note "| image | from | to |" "|---|---|---|"
    for line in "${moved[@]}"; do
        read -r name image old new <<< "$line"
        v_old=$(version_of "$image" "$old") v_new=$(version_of "$image" "$new")
        note "| $name | ${v_old:+$v_old }($(release_of "$image" "$old")) \`${old:7:12}\` | ${v_new:+**$v_new** }($(release_of "$image" "$new")) \`${new:7:12}\` |"
        [[ $(release_of "$image" "$new") > $release ]] && release=$(release_of "$image" "$new")
        if [[ -n $v_old && -n $v_new && $v_old != "$v_new" ]]; then doc_version "$name" "$v_old" "$v_new"; fi
    done
    note ""
    # "stagex-release" lines name StageX's release (sxYYYY.MM.N) the pins are from
    [[ -n $release ]] || return 0
    while IFS= read -r row; do
        file=${row%% *} regex=${row#* }
        was=$(grep -E "$regex" "$repo/$file" | grep -oE 'sx[0-9]{4}\.[0-9]+\.[0-9]+' | head -n 1) || was=''
        [[ $was == "$release" ]] || replace "$repo/$file" "$was" "$release" "$regex" \
            || heads_up "$file: set the StageX release to $release by hand ($regex)"
    done < <(doc_rows stagex-release)
}

# ---- the Dockerfiles' own FROM pins ----
dockerfiles() {
    local f ref image old new lines=()
    declare -A pin=()
    while read -r _ ref; do pin[${ref%@*}]=${ref#*@}; done < <(grep -Ev '^(#|$)' "$here/images")
    while IFS= read -r f; do
        while IFS= read -r ref; do
            image=${ref%@*} old=${ref#*@}
            if [[ $image == stagex/* ]]; then
                new=${pin[$image]:-}
                [[ -n $new ]] || { heads_up "$f: $image isn't in container/images, so it isn't checked or moved"; continue; }
                [[ $new != "$old" ]] || continue
                lines+=("- \`$f\`: $image, as \`container/images\` pins it now (\`${new:7:12}\`)")
            elif [[ $image == *:* ]]; then
                new=$(docker buildx imagetools inspect "$image" | awk '/^Digest:/ { print $2 }')
                [[ $new =~ ^sha256:[0-9a-f]{64}$ ]] || die "$f: no digest for $image"
                [[ $new != "$old" ]] || continue
                lines+=("- \`$f\`: $image \`${old:7:12}\` → \`${new:7:12}\`: **not signature-checked** (not StageX): review it")
            else
                continue   # pinned by digest alone: nothing to follow
            fi
            replace "$repo/$f" "$ref" "$image@$new"
        done < <(grep -oE '^FROM +[^ ]+@sha256:[0-9a-f]{64}' "$repo/$f" | awk '{ print $2 }')
    done < <(git -C "$repo" ls-files | grep -E '(^|/)([^/]*\.)?Dockerfile$')
    if ((${#lines[@]} == 0)); then say "dockerfiles: every FROM pin is current"; return; fi
    touch "$tmp/moved"
    say "dockerfiles: ${#lines[@]} moved"
    note "### Dockerfiles' FROM pins" "" "${lines[@]}" ""
}

# ---- Tor ----
tor() {
    local sum size url1 pinned newest d=$tmp/tor signers
    if ! grep -qE '/tor-[0-9.]+\.tar\.gz ' "$here/sources.lock" 2> /dev/null; then say "tor: not pinned here"; return; fi
    read -r sum size url1 _ < <(grep -E '/tor-[0-9.]+\.tar\.gz ' "$here/sources.lock")
    pinned=${url1##*/tor-} pinned=${pinned%.tar.gz}
    newest=$(curl -fsS --max-time 60 https://dist.torproject.org/ | grep -o 'tor-0\.[0-9.]*[0-9]\.tar\.gz' \
        | sed 's/^tor-//; s/\.tar\.gz$//' | sort -uV | tail -n 1)
    [[ $newest =~ ^[0-9]+(\.[0-9]+)+$ ]] || die "tor: no release found on dist.torproject.org"
    if ! newer "$pinned" "$newest"; then say "tor: $pinned is the newest"; return; fi
    say "tor: $pinned -> $newest"
    touch "$tmp/moved"
    mkdir "$d"
    for f in "tor-$newest.tar.gz" "tor-$newest.tar.gz.sha256sum" "tor-$newest.tar.gz.sha256sum.asc"; do
        curl -fsS --max-time 300 -o "$d/$f" "https://dist.torproject.org/$f"
    done
    keyring tor "$here/tor-keys.asc"
    gpg --batch --status-file "$d/status" --verify "$d/tor-$newest.tar.gz.sha256sum.asc" "$d/tor-$newest.tar.gz.sha256sum" 2> /dev/null || true
    # Each good signature: the key that made it (VALIDSIG's field 3) and its primary key (field 12).
    # It counts if either is listed (sources.lock lists one signer's signing subkey), once a person.
    signers=$(awk 'NR == FNR { t[$1] = 1; next } $2 == "VALIDSIG" && ($3 in t || $12 in t) { print $12 }' \
        "$tmp/tor.trusted" "$d/status" | sort -u | wc -l)
    ((signers >= 2)) || die "tor: $newest's .sha256sum is signed by $signers of the signers in tor-keys.asc, not 2"
    grep -qxE "[0-9a-f]{64}  tor-$newest\.tar\.gz" "$d/tor-$newest.tar.gz.sha256sum" || die "tor: unexpected .sha256sum"
    (cd "$d" && sha256sum -c --quiet "tor-$newest.tar.gz.sha256sum") || die "tor: the tarball isn't the signed sum's"
    sum=$(cut -d' ' -f1 "$d/tor-$newest.tar.gz.sha256sum") size=$(stat -c %s "$d/tor-$newest.tar.gz")
    replace "$here/sources.lock" "$(grep -E '/tor-[0-9.]+\.tar\.gz ' "$here/sources.lock")" \
        "$sum $size https://dist.torproject.org/tor-$newest.tar.gz https://archive.torproject.org/tor-package-archive/tor-$newest.tar.gz"
    replace "$here/gate.Dockerfile" "tor-$pinned" "tor-$newest" || die "tor: tor-$pinned isn't in gate.Dockerfile"
    doc_version tor "$pinned" "$newest"
    note "### Tor (container/sources.lock)" "" \
        "$pinned → **$newest**: its \`.sha256sum\` signed by $signers of the signers in \`tor-keys.asc\`, the tarball checked against it." ""
}

# ---- Monero (the wallet-rpc image, the regtest) ----
monero() {
    local df=$repo/contrib/docker/backend/wallet-rpc/Dockerfile d=$tmp/monero pinned keysum fpr v sha url
    if [[ ! -f $df ]]; then say "monero: not pinned here"; return; fi
    pinned=$(sed -n 's/^ARG MONERO_VERSION=//p' "$df")
    keysum=$(grep -B1 'gpg_keys/binaryfate\.asc' "$df" | grep -o 'checksum=sha256:[0-9a-f]\{64\}' | cut -d: -f2)
    fpr=$(grep -o 'VALIDSIG [0-9A-F]\{40\}' "$df" | cut -d' ' -f2)
    [[ $pinned =~ ^v[0-9.]+$ && $keysum =~ ^[0-9a-f]{64}$ && $fpr =~ ^[0-9A-F]{40}$ ]] || die "monero: can't read the Dockerfile's pins"
    mkdir "$d"
    curl -fsS --max-time 60 -o "$d/hashes.txt" https://www.getmonero.org/downloads/hashes.txt
    url=https://raw.githubusercontent.com/monero-project/monero/master/utils/gpg_keys/binaryfate.asc
    curl -fsS --max-time 60 -o "$d/binaryfate.asc" "$url"
    [[ $(sha256sum < "$d/binaryfate.asc" | cut -d' ' -f1) == "$keysum" ]] \
        || die "monero: binaryfate.asc isn't the one the Dockerfile pins (sha256 $keysum): a changed key, check it by hand"
    export GNUPGHOME=$d/gnupg
    install -d -m 700 "$GNUPGHOME"
    gpg -q --batch --import "$d/binaryfate.asc" 2> /dev/null
    gpg --batch --status-file "$d/status" --decrypt "$d/hashes.txt" > "$d/signed" 2> /dev/null || die "monero: hashes.txt's signature doesn't verify"
    if [[ $(grep -c '^\[GNUPG:\] NEWSIG' "$d/status") != 1 ]] || ! grep -q "^\[GNUPG:\] VALIDSIG $fpr " "$d/status"; then
        die "monero: hashes.txt isn't signed by $fpr alone"
    fi
    # the version and sum from the signed text only, never from lines around it
    v=$(grep -oE 'monero-linux-x64-v[0-9]+(\.[0-9]+)+\.tar\.bz2' "$d/signed" | head -n 1 | sed 's/^monero-linux-x64-//; s/\.tar\.bz2$//')
    sha=$(awk -v f="monero-linux-x64-$v.tar.bz2" '$2 == f { print $1 }' "$d/signed")
    [[ $v =~ ^v[0-9.]+$ && $sha =~ ^[0-9a-f]{64}$ ]] || die "monero: no linux-x64 line in the signed hashes.txt"
    if ! newer "${pinned#v}" "${v#v}"; then say "monero: $pinned is the newest"; return; fi
    # the image fetches the key at the release's tag: it must be the same file there
    curl -fsS --max-time 60 -o "$d/binaryfate-tag.asc" "${url/\/master\//\/$v\/}"
    cmp -s "$d/binaryfate.asc" "$d/binaryfate-tag.asc" || die "monero: binaryfate.asc at $v isn't master's"
    say "monero: $pinned -> $v"
    touch "$tmp/moved"
    replace "$df" "ARG MONERO_VERSION=$pinned" "ARG MONERO_VERSION=$v"
    replace "$df" "$(grep '^ARG MONERO_SHA256=' "$df")" "ARG MONERO_SHA256=$sha"
    cp "$d/hashes.txt" "$repo/contrib/docker/backend/wallet-rpc/hashes.txt"
    replace "$repo/tests/regtest.sh" "$(grep '^MONERO_V=' "$repo/tests/regtest.sh")" "MONERO_V=$v"
    replace "$repo/tests/regtest.sh" "$(grep '^MONERO_SHA=' "$repo/tests/regtest.sh")" "MONERO_SHA=$sha"
    note "### Monero (wallet-rpc image, regtest)" "" \
        "$pinned → **$v**: \`hashes.txt\` signed by \`$fpr\` alone, its linux-x64 sum \`$sha\`." "" \
        "CI runs the regtest on it but doesn't build the wallet's image: after the release, rebuild it on the backend (docs/docker.md, Upgrading)." ""
}

# ---- the front ends' releases the regtest uses: reported, not moved ----
releases() {
    local latest pinned
    if ! grep -q '^HUGO_V=' "$repo/tests/regtest.sh" 2> /dev/null; then say "releases: no regtest here"; return; fi
    # GitHub refuses most anonymous API calls from Actions' runners: the run's token, when there is one
    gh_latest() {
        local auth=()
        if [[ -n ${GH_TOKEN:-} ]]; then auth=(-H "Authorization: Bearer $GH_TOKEN"); fi
        curl -fsS --max-time 60 "${auth[@]}" "https://api.github.com/repos/plowsof/$1/releases/latest" | jq -re .tag_name \
            || { heads_up "couldn't look up $1's newest release (GitHub's API): check it by hand"; return 1; }
    }
    pinned=$(sed -n 's/^HUGO_V=//p' "$repo/tests/regtest.sh")
    latest=$(gh_latest ccs-front-hugo) || latest=''
    [[ -n $latest ]] && newer "${pinned#v}" "${latest#v}" && heads_up "ccs-front-hugo $latest is out; tests/regtest.sh tests with $pinned"
    pinned=$(grep -o 'clone -q --depth 1 -b v[0-9.]*[0-9]' "$repo/.github/workflows/check.yml" | grep -o 'v[0-9.]*$') || pinned=''
    latest=$(gh_latest ccs-front-bash) || latest=''
    [[ -n $latest && -n $pinned ]] && newer "${pinned#v}" "${latest#v}" && heads_up "ccs-front-bash $latest is out; the regtest (check.yml) runs $pinned"
    pinned=$(grep -v '^#' "$repo/vendor/ccs-front-bash/RELEASE" 2> /dev/null | cut -d' ' -f1) || pinned=''
    [[ -n $latest && -n $pinned ]] && newer "${pinned#v}" "${latest#v}" && heads_up "ccs-front-bash $latest is out; vendor/ccs-front-bash is $pinned (contrib/vendor-front-bash $latest)"
    return 0
}

# ---- Tor's signers' keys ----
tor_keys() {
    local fpr out=$here/tor-keys.asc
    if ! grep -qE '/tor-[0-9.]+\.tar\.gz ' "$here/sources.lock" 2> /dev/null; then say "tor-keys: Tor isn't pinned here"; return; fi
    export GNUPGHOME=$tmp/tor-keys.gnupg
    install -d -m 700 "$GNUPGHOME"
    mapfile -t fprs < <(sed -n '/^#/p' "$here/sources.lock" | grep -oE '\b[0-9A-F]{40}\b')
    ((${#fprs[@]} >= 2)) || die "sources.lock's comment lists ${#fprs[@]} Tor signers"
    for fpr in "${fprs[@]}"; do
        curl -fsSL --max-time 60 "https://keys.openpgp.org/vks/v1/by-fingerprint/$fpr" -o "$tmp/$fpr.asc"
        gpg -q --batch --import "$tmp/$fpr.asc" 2> /dev/null
        gpg --batch --with-colons --fingerprint "$fpr" | grep -q "^fpr:::::::::$fpr:" || die "keys.openpgp.org gave another key for $fpr"
    done
    {
        echo "# Tor's release signers' public keys, from container/update-pins.sh tor-keys. Fingerprints (as sources.lock lists them):"
        for fpr in "${fprs[@]}"; do
            printf '#   %s %s\n' "$fpr" "$(gpg --batch --with-colons --list-keys "$fpr" | awk -F: '$1 == "uid" { print $10; exit }')"
        done
        gpg --batch --armor --export-options export-minimal --export "${fprs[@]}"
    } > "$out"
    git -C "$here" diff --stat -- tor-keys.asc >&2
}

# The files each step may change: put back as they were if it fails
docs=$(doc_files | tr '\n' ' ')
declare -A touches=(
    [images]="container/images container/sigs container/sigs-verified $docs"
    [dockerfiles]="$(git -C "$repo" ls-files | grep -E '(^|/)([^/]*\.)?Dockerfile$' | tr '\n' ' ')"
    [tor]="container/sources.lock container/gate.Dockerfile $docs"
    [monero]="contrib/docker/backend/wallet-rpc tests/regtest.sh"
    [releases]="" [tor-keys]="container/tor-keys.asc"
)
(($#)) || set -- images dockerfiles tor monero releases
failed=0
: > "$tmp/problems"
for step in "$@"; do
    [[ -v touches[$step] ]] || die "unknown step: $step (images, dockerfiles, tor, monero, releases, tor-keys)"
    paths=()
    for p in ${touches[$step]}; do [[ -e $repo/$p ]] && paths+=("$p"); done
    if ((${#paths[@]})); then tar -C "$repo" -cf "$tmp/before.tar" "${paths[@]}"; fi
    # Not "if ! (step)": bash turns set -e off inside an if's condition, and the step would go on
    # past a failed check. As a plain command, set -e stops the subshell at the first failure.
    problems=$(wc -l < "$tmp/problems")
    set +e
    (
        case $step in
            images) images ;;
            dockerfiles) dockerfiles ;;
            tor) tor ;;
            monero) monero ;;
            releases) releases ;;
            tor-keys) tor_keys ;;
        esac
    )
    rc=$?
    set -e
    if ((rc != 0)); then
        failed=1
        (($(wc -l < "$tmp/problems") > problems)) || printf -- '- %s: failed (see the run log)\n' "$step" >> "$tmp/problems"
        if ((${#paths[@]})); then (cd "$repo" && rm -rf "${paths[@]}" && tar -xf "$tmp/before.tar"); fi
        say "$step: failed, its files put back"
    fi
done

if [[ -s $tmp/problems ]]; then
    note "### Needs a person" "" "These checks failed, so nothing of theirs is in this change (the run's log has the details):" ""
    cat "$tmp/problems" >> "$summary"; note ""
fi
if [[ -s $tmp/heads-up ]]; then note "### For a person to look at" ""; cat "$tmp/heads-up" >> "$summary"; note ""; fi
if [[ " $* " =~ \ (images|dockerfiles|tor|monero)\  && ! -e $tmp/moved && ! -s $tmp/problems ]]; then note "Every pin is upstream's newest."; fi
exit "$failed"
