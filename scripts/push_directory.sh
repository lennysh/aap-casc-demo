#!/usr/bin/env bash
#
# Push every file and subfolder in a local directory to a Git repository you
# name, on GitHub or on another forge such as a self-hosted Gitea server. The
# directory is the YAML from an AAP export (for example filetree_version under
# orgs_vars/<workspace>/<env>/exports/...).
#
# The script asks for the repository. If that repository does not exist, it
# asks before creating it and does not push until it does.
#
# Both GitHub and Gitea authenticate HTTPS git with a personal access token.
# This script reads that token from a local file (mode 600, gitignored) and
# saves it there on the first run. The token is handed to git through
# GIT_ASKPASS and is not placed on the git command line or in a remote URL.
#
# GitHub is used when the repository is on github.com. Any other host is
# treated as Gitea unless --forge says otherwise. A self-hosted Gitea server
# is selected with --base-url (or a full --repo URL).
#
# Run this script. Do not source it: it exports the token for the push.
#
# Examples:
#   ./scripts/push_directory.sh orgs_vars/HomeLabTestingOrg/homelab/exports/homelabtestingorg_homelab_export_20261106_111722
#   ./scripts/push_directory.sh --repo github.com/khurley/configascode1 orgs_vars/HomeLabTestingOrg/homelab/exports/homelabtestingorg_homelab_export_20261106_111722
#   ./scripts/push_directory.sh --dry-run --repo khurley/configascode1 orgs_vars/HomeLabTestingOrg/homelab/exports/homelabtestingorg_homelab_export_20261106_111722
#   ./scripts/push_directory.sh --base-url http://localhost:3000 --repo khurley/homelab orgs_vars/HomeLabTestingOrg/homelab/exports/homelabtestingorg_homelab_export_20261106_111722

if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
    printf 'Error: run %s; do not source it.\n' "${BASH_SOURCE[0]}" >&2
    return 1
fi

set -euo pipefail

# git diff opens a pager when the file list is taller than the screen.
# Print the list and continue instead of waiting at that pager.
export GIT_PAGER=cat

message=""
branch=""
token_file=""
target=""
repo_spec=""
forge=""
forge_name=""
forge_host=""
base_url=""
api_base=""
insecure=false
dry_run=false

usage() {
    cat <<EOF
Usage: $0 [options] [<directory>]

Commit every file and subfolder in <directory> and push them to a Git
repository you name, on GitHub or on another forge such as Gitea.
<directory> is a folder of YAML from an export under:

  orgs_vars/<Organization>/<environment>/exports/<export folder>

The Organization is the first folder after orgs_vars, and the environment is
the second. Those two names become the path in the remote repository. For
orgs_vars/HomeLabTestingOrg/homelab/exports/homelabtestingorg_homelab_export_<timestamp>,
the files are stored at HomeLabTestingOrg/homelab/ in the remote repository.
Other organizations and environments already in that repository are left in place.
Files removed from this export are removed under that Organization/environment path.

With no <directory>, the script asks for the path. With no --repo, it asks
for the repository (owner/name, a repository name under your account, or a
URL such as https://github.com/owner/name or http://localhost:3000/owner/name).

If that repository does not exist, the script asks before creating it, and
it does not push until the repository exists.

Token files and vault password files (.vault_pass/, .vault_pass.txt) are
left out of the push.

Authentication:
  HTTPS git uses a personal access token. The script reads it from a local
  file and saves it there when the file is missing.

  Default file: <this tool repository>/.github_token for GitHub and
  <this tool repository>/.gitea_token for other forges (mode 600, gitignored).
  GITHUB_TOKEN, GH_TOKEN, GITEA_TOKEN, or FORGE_TOKEN, when set, is used for
  that run and is not written to disk. Delete the token file to be prompted
  for a new token.

  GitHub pushing needs Contents set to Read and write on the destination
  repository (fine-grained) or the repo scope (classic). Creating a repository
  needs permission to create repositories: the repo scope on a classic token,
  or repository administration on a fine-grained token.
    https://github.com/settings/personal-access-tokens/new
    https://github.com/settings/tokens/new

  Gitea pushing needs the write:repository scope. Creating a repository needs
  write:user for your account or write:organization for an organization.
  Create a token under <base-url>/user/settings/applications.

Options:
  --repo <owner/name|URL>  Repository that receives the files. A full URL
                           selects the forge and host automatically.
  --forge <github|gitea>   Forge type. Default: github.com is GitHub, any
                           other host is Gitea. forgejo is accepted as Gitea.
                           Use github with --base-url for GitHub Enterprise.
  --base-url <url>         Base URL of a self-hosted forge, for example
                           http://localhost:3000 or https://git.example.com.
  --api-url <url>          API base override. Default: https://api.github.com
                           for github.com, <base-url>/api/v1 for Gitea.
  --insecure               Skip TLS certificate verification. Use this for a
                           local server with a self-signed certificate.
  -m, --message <text>   Commit message. Default: "Update <Organization>/<environment> exported configuration".
  -b, --branch <name>    Branch to push. Default: the repository default branch, or main.
  --token-file <path>    Token file to read and, when missing, create.
  --dry-run              Show the directory, repository, and files. Do not create, commit, or push.
  -h, --help             Show this help.
EOF
}

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
info() { printf '%s\n' "$*" >&2; }

askpass_file=""
curl_config=""
body_file=""
header_file=""
request_file=""
workdir=""
api_code=""
echo_disabled=false
login=""
owner=""
repo=""
oauth_scopes=""
repo_private=false

cleanup() {
    if [[ "$echo_disabled" == true ]]; then
        stty echo 2>/dev/null || true
        echo_disabled=false
    fi
    [[ -n "$askpass_file" ]] && rm -f "$askpass_file"
    [[ -n "$curl_config" ]] && rm -f "$curl_config"
    [[ -n "$body_file" ]] && rm -f "$body_file"
    [[ -n "$header_file" ]] && rm -f "$header_file"
    [[ -n "$request_file" ]] && rm -f "$request_file"
    case "$workdir" in
        "${TMPDIR:-/tmp}"/aap-casc-push.*) rm -rf "$workdir" ;;
    esac
    unset GITHUB_TOKEN GH_TOKEN GITEA_TOKEN FORGE_TOKEN PUSH_TOKEN GIT_ASKPASS GIT_USERNAME || true
}
trap cleanup EXIT

trim() {
    local s=$1
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

ask_yes() {
    local answer
    read -r -p "$1" answer
    case "$(printf '%s' "$answer" | tr '[:upper:]' '[:lower:]')" in
        y|yes) return 0 ;;
        *) return 1 ;;
    esac
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        -m|--message)
            [[ -n "${2:-}" ]] || die "--message needs a value."
            message=$2
            shift 2
            ;;
        -b|--branch)
            [[ -n "${2:-}" ]] || die "--branch needs a value."
            branch=$2
            shift 2
            ;;
        --repo)
            [[ -n "${2:-}" ]] || die "--repo needs owner/name or a repository URL."
            repo_spec=$2
            shift 2
            ;;
        --forge)
            [[ -n "${2:-}" ]] || die "--forge needs github or gitea."
            forge=$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')
            [[ "$forge" == forgejo ]] && forge=gitea
            [[ "$forge" == github || "$forge" == gitea ]] \
                || die "Unknown forge '$2'. Use github or gitea."
            shift 2
            ;;
        --base-url)
            [[ -n "${2:-}" ]] || die "--base-url needs a URL."
            base_url=$2
            shift 2
            ;;
        --api-url)
            [[ -n "${2:-}" ]] || die "--api-url needs a URL."
            api_base=$2
            shift 2
            ;;
        --insecure) insecure=true; shift ;;
        --token-file)
            [[ -n "${2:-}" ]] || die "--token-file needs a value."
            token_file=$2
            shift 2
            ;;
        --dry-run) dry_run=true; shift ;;
        --) shift; break ;;
        -*) die "Unknown option: $1" ;;
        *)
            [[ -z "$target" ]] || die "Only one directory can be given."
            target=$1
            shift
            ;;
    esac
done
[[ $# -eq 0 ]] || die "Only one directory can be given."

script_dir=$(dirname "$(readlink -f "$0")")
tool_root=$(git -C "$script_dir" rev-parse --show-toplevel 2>/dev/null) \
    || die "This script must stay inside the configuration-as-code clone."
tool_root=$(cd "$tool_root" && pwd -P)

if [[ -z "$target" ]]; then
    [[ -t 0 ]] || die "Pass the directory that holds the exported YAML."
    read -r -p "Directory of exported YAML files: " target
    target=$(trim "$target")
    [[ -n "$target" ]] || die "No directory given."
fi
target=${target/#\~/$HOME}
[[ -d "$target" ]] || die "Directory not found: $target"
target=$(cd "$target" && pwd -P)
# orgs_vars/<Organization>/<environment>/... (org_vars is accepted too).
# Sets org_name and env_name from the directory's own path.
extract_org_env() {
    local path=$1 segment lower state=seek
    org_name=""
    env_name=""
    path=${path#/}
    while [[ -n "$path" ]]; do
        segment=${path%%/*}
        if [[ "$path" == */* ]]; then
            path=${path#*/}
        else
            path=""
        fi
        lower=$(printf '%s' "$segment" | tr '[:upper:]' '[:lower:]')
        case "$state" in
            seek)
                if [[ "$lower" == "orgs_vars" || "$lower" == "org_vars" ]]; then
                    state=org
                fi
                ;;
            org) org_name=$segment; state=env ;;
            env) env_name=$segment; state=done ;;
        esac
        [[ "$state" == done ]] && break
    done
    [[ -n "$org_name" && -n "$env_name" ]] || return 1
    case "$org_name" in .|..) return 1 ;; esac
    case "$env_name" in .|..) return 1 ;; esac
    case "${org_name}${env_name}" in
        *[!A-Za-z0-9._-]*) return 1 ;;
    esac
    return 0
}
extract_org_env "$target" \
    || die "Could not find the Organization and environment in ${target}.
Use a directory under orgs_vars/<Organization>/<environment>/, for example:
  orgs_vars/HomeLabTestingOrg/homelab/exports/homelabtestingorg_homelab_export_<timestamp>"
remote_root="${org_name}/${env_name}"

if [[ -n "$branch" ]]; then
    case "$branch" in
        *[!A-Za-z0-9._/-]*) die "Branch name '$branch' has characters this script will not push." ;;
        -*) die "Branch name '$branch' is not safe to push." ;;
    esac
fi

lower() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

# Print the host from a URL, without credentials or a path. Return 1 otherwise.
url_host_from() {
    local url=$1 host
    case "$url" in
        *://*)
            host=${url#*://}
            host=${host%%/*}
            host=${host##*@}
            printf '%s' "$host"
            ;;
        *) return 1 ;;
    esac
}

# Print "scheme host owner repo" for a Git remote URL, or return 1.
parse_repo_url() {
    local url=$1 scheme host rest owner_part repo_part
    url=${url%%\?*}
    url=${url%%#*}
    url=${url%.git}
    url=${url%/}
    case "$url" in
        *://*)
            scheme=${url%%://*}
            rest=${url#*://}
            rest=${rest#*@}
            host=${rest%%/*}
            rest=${rest#*/}
            ;;
        *@*:*)
            # scp-like syntax: git@host:owner/repo
            scheme=ssh
            host=${url%%:*}
            host=${host#*@}
            rest=${url#*:}
            ;;
        *:*)
            scheme=ssh
            host=${url%%:*}
            rest=${url#*:}
            ;;
        *) return 1 ;;
    esac
    case "$scheme" in
        http|https|ssh|git) ;;
        *) return 1 ;;
    esac
    owner_part=${rest%%/*}
    rest=${rest#*/}
    repo_part=${rest%%/*}
    [[ -n "$host" && -n "$owner_part" && -n "$repo_part" && "$rest" == "$repo_part" ]] || return 1
    printf '%s %s %s %s\n' "$scheme" "$host" "$owner_part" "$repo_part"
}

# Decide the forge, base URL, and API base from --forge, --base-url,
# --api-url, and the repository value.
resolve_forge() {
    local spec=$1 parsed scheme host base_host inferred host_lower _owner _repo
    base_url=${base_url%/}
    api_base=${api_base%/}

    case "$spec" in
        *://*|*@*:*) parsed=$(parse_repo_url "$spec" 2>/dev/null || true) ;;
        */*/*) parsed=$(parse_repo_url "https://${spec}" 2>/dev/null || true) ;;
    esac

    if [[ -n "${parsed:-}" ]]; then
        read -r scheme host _owner _repo <<< "$parsed"
        host_lower=$(lower "$host")
        case "$host_lower" in
            github.com|www.github.com) inferred=github ;;
            *) inferred=gitea ;;
        esac
        if [[ -z "$forge" ]]; then
            forge=$inferred
        elif [[ "$forge" != "$inferred" ]]; then
            # An explicit --forge is allowed when --base-url names the same
            # host, for example GitHub Enterprise Server.
            base_host=$(url_host_from "$base_url" 2>/dev/null || true)
            if [[ -z "$base_url" || "$(lower "$base_host")" != "$host_lower" ]]; then
                die "--forge ${forge} does not match the host '${host}' in the repository value."
            fi
        fi
        if [[ -z "$base_url" ]]; then
            case "$scheme" in
                http|https) base_url="${scheme}://${host}" ;;
                *) base_url="https://${host}" ;;
            esac
        else
            base_host=$(url_host_from "$base_url") || base_host=""
            if [[ "$(lower "$base_host")" != "$host_lower" ]]; then
                die "--base-url host '${base_host}' does not match the repository host '${host}'."
            fi
        fi
    fi

    if [[ -z "$forge" ]]; then
        if [[ -n "$base_url" ]]; then
            base_host=$(url_host_from "$base_url") || base_host=""
            case "$(lower "$base_host")" in
                github.com|www.github.com) forge=github ;;
                *) forge=gitea ;;
            esac
        else
            forge=github
        fi
    fi

    case "$forge" in
        github)
            forge_name=GitHub
            [[ -n "$base_url" ]] || base_url="https://github.com"
            if [[ -z "$api_base" ]]; then
                if [[ "$(lower "$(url_host_from "$base_url" || true)")" == github.com ]]; then
                    api_base="https://api.github.com"
                else
                    # GitHub Enterprise Server
                    api_base="${base_url%/}/api/v3"
                fi
            fi
            ;;
        gitea)
            forge_name=Gitea
            [[ -n "$base_url" ]] \
                || die "A Gitea server needs --base-url (for example --base-url http://localhost:3000) or a full --repo URL."
            [[ -n "$api_base" ]] || api_base="${base_url%/}/api/v1"
            ;;
        *) die "Unknown forge '${forge}'. Use github or gitea." ;;
    esac

    base_url=${base_url%/}
    api_base=${api_base%/}
    forge_host=$(url_host_from "$base_url") || forge_host=""
    [[ -n "$forge_host" ]] || die "Could not read a host from ${base_url}."
    if [[ "$insecure" == true ]]; then
        info "TLS certificate verification is disabled (--insecure)."
    fi
}

# Pick the token file now that the forge is known, and note whether the token
# lives inside the directory being pushed.
resolve_token_file() {
    if [[ -z "$token_file" ]]; then
        if [[ "$forge" == github ]]; then
            token_file="$tool_root/.github_token"
        else
            token_file="$tool_root/.gitea_token"
        fi
    elif [[ "$token_file" != /* ]]; then
        token_file="$(pwd)/$token_file"
    fi
    token_rel=""
    case "$token_file/" in
        "$tool_root"/*) token_rel=${token_file#"$tool_root"/} ;;
    esac
    token_in_tree=""
    case "$token_file/" in
        "$target"/*) token_in_tree=${token_file#"$target"/} ;;
    esac
}

valid_repo_name() {
    local name=$1
    [[ ${#name} -ge 1 && ${#name} -le 100 ]] || return 1
    case "$name" in
        .*) return 1 ;;
    esac
    case "$name" in
        *[!A-Za-z0-9._-]*) return 1 ;;
    esac
    return 0
}

# First JSON string value for a key. GitHub sends this on one line, so the
# match cannot require the key to start the line.
json_string() {
    local file=$1 key=$2 value
    value=$(grep -o "\"${key}\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" "$file" 2>/dev/null \
        | head -n 1 \
        | sed 's/.*"\([^"]*\)"$/\1/' || true)
    printf '%s' "$value"
}

file_owner() {
    stat -f '%Su' "$1" 2>/dev/null || stat -c '%U' "$1"
}

# Sets the global owner and repo from owner/name, a bare name, or a repository
# URL on any host.
apply_repo_spec() {
    local spec=$1 parsed scheme host rest
    spec=$(trim "$spec")
    spec=${spec%.git}
    spec=${spec%/}
    [[ -n "$spec" ]] || die "No repository given."
    case "$spec" in
        *://*|*@*:*|*:*)
            parsed=$(parse_repo_url "$spec") \
                || die "That is not a repository URL: $spec"
            read -r scheme host owner repo <<< "$parsed"
            ;;
        */*/*)
            # host/owner/name without a scheme
            parsed=$(parse_repo_url "https://${spec}") \
                || die "That is not a repository URL: $spec"
            read -r scheme host owner repo <<< "$parsed"
            ;;
        */*)
            owner=${spec%%/*}
            rest=${spec#*/}
            [[ "$rest" != */* ]] || die "Use owner/name, not '$spec'."
            repo=$rest
            ;;
        *)
            [[ -n "$login" ]] \
                || die "Use owner/name for the repository. A bare name needs a saved token so the owner can be your login."
            owner=$login
            repo=$spec
            ;;
    esac
    valid_repo_name "$owner" \
        || die "Repository owner '$owner' has characters this script will not use."
    valid_repo_name "$repo" \
        || die "Repository name '$repo' has characters this script will not use."
}

list_export_files() {
    (
        cd "$target" && find . -type f \
            ! -path './.git/*' \
            ! -path '*/.git/*' \
            ! -name '.github_token' \
            ! -name '.gitea_token' \
            ! -path './.vault_pass/*' \
            ! -path '*/.vault_pass/*' \
            ! -name '.vault_pass.txt' \
            | sed 's|^\./||' \
            | sort
    )
}

if [[ -z "$repo_spec" ]]; then
    [[ -t 0 ]] || die "Pass --repo <owner/name|URL> for the repository that should receive these files."
    read -r -p "Repository to push to (owner/name or URL): " repo_spec
    repo_spec=$(trim "$repo_spec")
    [[ -n "$repo_spec" ]] || die "No repository given."
fi

# The forge and token file are known before the first network call.
resolve_forge "$repo_spec"
resolve_token_file

if [[ -n "$token_rel" ]]; then
    if git -C "$tool_root" ls-files --error-unmatch -- "$token_rel" >/dev/null 2>&1; then
        die "${token_rel} is tracked by git. Remove it from the index before storing a token there."
    fi
    if ! git -C "$tool_root" check-ignore -q -- "$token_rel"; then
        die "${token_rel} is not listed in .gitignore. Add it before storing a token there."
    fi
fi

file_mode() {
    local mode
    mode=$(stat -f '%OLp' "$1" 2>/dev/null) || mode=$(stat -c '%a' "$1")
    printf '%s' "$mode"
}

# Prints a single personal access token, or exits.
normalize_token() {
    local value=$1
    value=${value#Bearer }
    value=${value#bearer }
    value=${value#token }
    value=${value%$'\r'}
    case "$value" in
        *[[:space:]]*) die "The token must be a single line with no spaces." ;;
        *[!A-Za-z0-9_-]*) die "That does not look like a personal access token." ;;
    esac
    [[ ${#value} -ge 20 ]] || die "That does not look like a personal access token."
    printf '%s' "$value"
}

# Print the token help for the selected forge.
token_help() {
    case "$forge" in
        github)
            cat <<'EOF'
Fine-grained token: Contents set to Read and write on the destination repository.
  https://github.com/settings/personal-access-tokens/new
Classic token: the repo scope.
  https://github.com/settings/tokens/new
EOF
            ;;
        *)
            cat <<EOF
Create an access token under ${base_url}/user/settings/applications
with the write:repository scope. Add write:user (or write:organization
for an organization) if the script should create the repository.
EOF
            ;;
    esac
}

token=""
token_from_env=false
wrote_token=false
have_token=false

load_token() {
    local mode first second env_name env_value env_order
    env_name=""
    env_value=""
    if [[ "$forge" == github ]]; then
        env_order=(GITHUB_TOKEN GH_TOKEN FORGE_TOKEN GITEA_TOKEN)
    else
        env_order=(GITEA_TOKEN FORGE_TOKEN GITHUB_TOKEN GH_TOKEN)
    fi
    for env_name in "${env_order[@]}"; do
        case "$env_name" in
            GITHUB_TOKEN) env_value=${GITHUB_TOKEN:-} ;;
            GH_TOKEN) env_value=${GH_TOKEN:-} ;;
            GITEA_TOKEN) env_value=${GITEA_TOKEN:-} ;;
            FORGE_TOKEN) env_value=${FORGE_TOKEN:-} ;;
        esac
        [[ -n "$env_value" ]] && break
        env_name=""
    done
    if [[ -n "$env_name" ]]; then
        if [[ -f "$token_file" ]]; then
            info "Using ${env_name} from the environment. ${token_rel:-$token_file} is not used for this run."
        fi
        token=$(normalize_token "$env_value")
        unset env_value
        token_from_env=true
    elif [[ -f "$token_file" || -L "$token_file" ]]; then
        [[ -L "$token_file" ]] && die "Refusing to read a symlinked token file (${token_file})."
        if [[ ! -r "$token_file" ]]; then
            die "Cannot read ${token_file} as user $(id -un). The file is owned by $(file_owner "$token_file") with mode $(file_mode "$token_file"). A mode 600 token file is readable only by its owner, so save the token while logged in as $(id -un), or pass --token-file with a path this account can read."
        fi
        mode=$(file_mode "$token_file")
        if [[ "$mode" != "600" ]]; then
            chmod 600 "$token_file" \
                || die "Could not restrict ${token_file} to mode 600 as user $(id -un). The file is owned by $(file_owner "$token_file")."
            info "Restricted ${token_rel:-$token_file} to mode 600."
        fi
        token=$(head -n 1 "$token_file" || true)
        [[ -n "$token" ]] || die "Token file is empty: ${token_file}"
        token=$(normalize_token "$token")
    elif [[ "$dry_run" == true ]]; then
        return 0
    else
        [[ -t 0 ]] || die "No ${forge_name} token available. Save one to ${token_file} (mode 600), or set GITHUB_TOKEN, GH_TOKEN, GITEA_TOKEN, or FORGE_TOKEN, then run this script again.
$(token_help)"
        info "${forge_name} authenticates this push with a personal access token."
        token_help >&2
        info "The token will be saved to ${token_rel:-$token_file} (mode 600)."
        # Hide both entries for the whole prompt. read -s restores echo between
        # the two prompts, so a paste into the confirmation can flash on screen.
        stty -echo || die "Could not hide token input."
        echo_disabled=true
        read -r -p "${forge_name} personal access token: " first
        printf '\n' >&2
        read -r -p "Confirm token: " second
        printf '\n' >&2
        stty echo
        echo_disabled=false
        [[ "$first" == "$second" ]] || die "The two entries did not match."
        unset second
        token=$(normalize_token "$first")
        unset first
        [[ -L "$token_file" ]] && die "Refusing to write a symlinked token file (${token_file})."
        mkdir -p -m 700 "$(dirname "$token_file")"
        (umask 077; printf '%s\n' "$token" > "$token_file")
        chmod 600 "$token_file"
        wrote_token=true
        info "Saved the token to ${token_rel:-$token_file}."
    fi
    have_token=true
}

load_token

forge_api() {
    local method=$1 path=$2 data_file=${3:-} auth_scheme url
    rm -f "$curl_config" "$body_file" "$header_file"
    curl_config=$(umask 077; mktemp "${TMPDIR:-/tmp}/forge-token.XXXXXX")
    body_file=$(umask 077; mktemp "${TMPDIR:-/tmp}/forge-body.XXXXXX")
    header_file=$(umask 077; mktemp "${TMPDIR:-/tmp}/forge-headers.XXXXXX")
    # The token stays in this mode-600 config file. curl reads it from the
    # file, so the token is not one of curl's arguments.
    auth_scheme=Bearer
    [[ "$forge" == github ]] || auth_scheme=token
    cat > "$curl_config" <<EOF
header = "Authorization: ${auth_scheme} ${token}"
header = "User-Agent: aap-casc-push-directory"
silent
show-error
connect-timeout = 15
max-time = 60
EOF
    if [[ "$forge" == github ]]; then
        cat >> "$curl_config" <<'EOF'
header = "Accept: application/vnd.github+json"
header = "X-GitHub-Api-Version: 2026-03-10"
EOF
    else
        printf 'header = "Accept: application/json"\n' >> "$curl_config"
    fi
    if [[ "$insecure" == true ]]; then
        printf 'insecure\n' >> "$curl_config"
    fi
    url="${api_base}${path}"
    if [[ -n "$data_file" ]]; then
        api_code=$(curl --config "$curl_config" -D "$header_file" -X "$method" \
            -H "Content-Type: application/json" \
            --data-binary "@${data_file}" \
            -o "$body_file" -w '%{http_code}' \
            "$url") || die "Could not reach ${url}."
    else
        api_code=$(curl --config "$curl_config" -D "$header_file" -X "$method" \
            -o "$body_file" -w '%{http_code}' \
            "$url") || die "Could not reach ${url}."
    fi
}

api_message() {
    sed -n 's/.*"message":[[:space:]]*"\([^"]*\)".*/\1/p' "$body_file" | head -n 1
}

drop_rejected_token() {
    if [[ "$wrote_token" == true ]]; then
        rm -f "$token_file"
        die "$1
The token just saved was removed. Run the script again to store a new one."
    fi
    if [[ "$token_from_env" == true ]]; then
        die "$1"
    fi
    die "$1
The saved file was left in place. Replace ${token_rel:-$token_file} and run the script again."
}

if [[ "$have_token" == true ]]; then
    forge_api GET /user
    case "$api_code" in
        200) ;;
        401) drop_rejected_token "${forge_name} rejected the token (HTTP 401)." ;;
        *) drop_rejected_token "${forge_name} token check failed (HTTP ${api_code}): $(api_message)" ;;
    esac
    login=$(json_string "$body_file" login)
    [[ -n "$login" ]] || die "${forge_name} accepted the token but the response had no username. $(api_message)"
    oauth_scopes=$(tr -d '\r' < "$header_file" | awk 'tolower($1)=="x-oauth-scopes:" { sub(/^[^:]*:[[:space:]]*/, ""); print; exit }')
    oauth_scopes=$(trim "$oauth_scopes")
    case "$login" in
        *[!A-Za-z0-9._-]*)
            if [[ "$forge" == github ]]; then
                login="x-access-token"
            else
                die "${forge_name} returned a username this script cannot use in a URL: $login"
            fi
            ;;
    esac
fi

apply_repo_spec "$repo_spec"

files=$(list_export_files || true)
if [[ -n "$token_in_tree" && -n "$files" ]]; then
    files=$(printf '%s\n' "$files" | grep -vxF "$token_in_tree" || true)
fi
if [[ -z "$files" ]]; then
    die "No files to push in ${target}."
fi
file_count=$(printf '%s\n' "$files" | wc -l | tr -d ' ')

info "Directory: ${target}"
info "Repository: ${owner}/${repo}"
info "Forge: ${forge_name} (${base_url})"
info "Remote path: ${remote_root}/"
info "Files: ${file_count}"
if [[ -e "$target/.github_token" || -e "$target/.gitea_token" || -d "$target/.vault_pass" || -f "$target/.vault_pass.txt" ]]; then
    info "Leaving out token files and vault password files."
fi

if [[ "$dry_run" == true ]]; then
    info "Would push:"
    printf '%s\n' "$files" | sed "s|^|${remote_root}/|" >&2
    if [[ "$have_token" != true ]]; then
        info "Dry run: no token loaded, so ${forge_name} was not contacted."
        exit 0
    fi
    forge_api GET "/repos/${owner}/${repo}"
    case "$api_code" in
        200) info "Repository ${owner}/${repo} already exists." ;;
        404) info "Repository ${owner}/${repo} does not exist. A real run would ask before creating it." ;;
        401) drop_rejected_token "${forge_name} rejected the token (HTTP 401)." ;;
        *) info "Could not read ${owner}/${repo} (HTTP ${api_code}): $(api_message)" ;;
    esac
    info "Dry run: nothing was created, committed, or pushed."
    exit 0
fi

[[ "$have_token" == true ]] || die "No ${forge_name} token available."

require_push_permission() {
    local perm
    if grep -q '"private"[[:space:]]*:[[:space:]]*true' "$body_file"; then
        repo_private=true
    else
        repo_private=false
    fi
    perm=$(tr -d '\n[:space:]' < "$body_file" | sed -n 's/.*"permissions":{\([^}]*\)}.*/\1/p')
    case "$perm" in
        *'"push":true'*) ;;
        '')
            info "${forge_name} did not report push permission. The push will still be attempted."
            ;;
        *)
            if [[ "$forge" == github ]]; then
                die "This token can read ${owner}/${repo} but cannot push. Set Contents to Read and write (fine-grained) or grant the repo scope (classic)."
            fi
            die "This token can read ${owner}/${repo} but cannot push. Grant the token the write:repository scope."
            ;;
    esac
}

scope_has() {
    local wanted=$1 item
    local IFS=','
    for item in $oauth_scopes; do
        item=$(trim "$item")
        [[ "$item" == "$wanted" ]] && return 0
    done
    return 1
}

write_access_help() {
    if [[ "$forge" == github ]]; then
        cat >&2 <<EOF
Error: GitHub did not grant write access to ${owner}/${repo}.
The token can see the repository. It cannot push commits to it.

Fine-grained personal access token:
  Repository access has to include ${owner}/${repo}.
  A token limited to selected repositories does not include one created after the token.
  Add ${owner}/${repo}, or choose All repositories.
  Set Contents to Read and write.
  https://github.com/settings/personal-access-tokens

Classic personal access token:
  A private repository needs the repo scope.
  https://github.com/settings/tokens

Run this script again after updating the token. The export files are still only on this machine, and ${owner}/${repo} is still empty if this was the first push.
EOF
        return
    fi
    cat >&2 <<EOF
Error: ${forge_name} did not grant write access to ${owner}/${repo}.
The token can see the repository. It cannot push commits to it.

${forge_name} access token:
  Create the token under ${base_url}/user/settings/applications.
  Grant the write:repository scope.
  If the token is limited to specific repositories, include ${owner}/${repo}.

Run this script again after updating the token. The export files are still only on this machine, and ${owner}/${repo} is still empty if this was the first push.
EOF
}

# Classic tokens list scopes. Fine-grained tokens leave the list empty, so
# their Contents permission is only visible when the push is refused.
check_classic_write_scope() {
    [[ -n "$oauth_scopes" ]] || return 0
    if scope_has repo; then
        return 0
    fi
    if [[ "$repo_private" == false ]] && scope_has public_repo; then
        return 0
    fi
    write_access_help
    exit 1
}

wait_until_repo_exists() {
    local attempt
    info "Create a repository named ${owner}/${repo}."
    info "Files are stored at ${remote_root}/ and other organizations and environments stay in place."
    if [[ "$forge" == github ]]; then
        if [[ "$owner" == "$login" ]]; then
            info "https://github.com/new"
        else
            info "https://github.com/organizations/${owner}/repositories/new"
        fi
    else
        info "Open ${base_url} and create ${owner}/${repo} in the web interface."
    fi
    read -r -p "Press Enter after ${owner}/${repo} exists on ${forge_name}. " _
    attempt=1
    while [[ "$attempt" -le 3 ]]; do
        forge_api GET "/repos/${owner}/${repo}"
        [[ "$api_code" == "200" ]] && return 0
        attempt=$((attempt + 1))
        sleep 2
    done
    die "${forge_name} still has no repository named ${owner}/${repo}."
}

forge_api GET "/repos/${owner}/${repo}"
case "$api_code" in
    200)
        info "Repository ${owner}/${repo} exists."
        require_push_permission
        ;;
    404)
        [[ -t 0 ]] || die "Repository ${owner}/${repo} does not exist. Create it on ${forge_name}, then run this script again.
${base_url}"
        if ask_yes "Repository ${owner}/${repo} does not exist. Create it on ${forge_name} now with your saved token? [y/N] "; then
            private_answer=""
            read -r -p "Create it as a private repository? [Y/n] " private_answer
            case "$(printf '%s' "$private_answer" | tr '[:upper:]' '[:lower:]')" in
                n|no) private_json=false ;;
                *) private_json=true ;;
            esac
            request_file=$(umask 077; mktemp "${TMPDIR:-/tmp}/forge-create.XXXXXX")
            printf '{"name":"%s","private":%s,"auto_init":false,"description":"AAP configuration exported as YAML"}\n' \
                "$repo" "$private_json" > "$request_file"
            if [[ "$owner" == "$login" ]]; then
                forge_api POST /user/repos "$request_file"
            else
                forge_api POST "/orgs/${owner}/repos" "$request_file"
            fi
            case "$api_code" in
                201)
                    info "Created ${base_url}/${owner}/${repo}"
                    ;;
                409|422)
                    die "A repository named ${owner}/${repo} already exists, but this token cannot open it. Grant the token access, then run this script again."
                    ;;
                401)
                    drop_rejected_token "${forge_name} rejected the token (HTTP 401)."
                    ;;
                *)
                    info "${forge_name} did not create ${owner}/${repo} (HTTP ${api_code}): $(api_message)"
                    info "Create it in the browser instead. The token needs permission to create repositories."
                    wait_until_repo_exists
                    ;;
            esac
        elif ask_yes "Create ${owner}/${repo} yourself on ${forge_name}, then continue? [y/N] "; then
            wait_until_repo_exists
        else
            die "Stopped. Create ${owner}/${repo} on ${forge_name}, then run this script again."
        fi
        repo_ready=false
        attempt=1
        while [[ "$attempt" -le 3 ]]; do
            forge_api GET "/repos/${owner}/${repo}"
            if [[ "$api_code" == "200" ]]; then
                repo_ready=true
                break
            fi
            attempt=$((attempt + 1))
            sleep 2
        done
        [[ "$repo_ready" == true ]] \
            || die "Repository ${owner}/${repo} is not available yet (HTTP ${api_code})."
        require_push_permission
        ;;
    401) drop_rejected_token "${forge_name} rejected the token (HTTP 401)." ;;
    *) die "Could not read ${owner}/${repo} (HTTP ${api_code}): $(api_message)" ;;
esac

if [[ -z "$message" ]]; then
    message="Update ${remote_root} exported configuration"
fi

askpass_file=$(umask 077; mktemp "${TMPDIR:-/tmp}/git-askpass.XXXXXX")
cat > "$askpass_file" <<'EOF'
#!/bin/sh
case "$1" in
    *[Uu]sername*) printf '%s\n' "$GIT_USERNAME" ;;
    *) printf '%s\n' "$PUSH_TOKEN" ;;
esac
EOF
chmod 700 "$askpass_file"
export GIT_ASKPASS="$askpass_file"
export GIT_ASKPASS_REQUIRE=force
export GIT_TERMINAL_PROMPT=0
export GIT_USERNAME="$login"
export PUSH_TOKEN="$token"

workdir=$(mktemp -d "${TMPDIR:-/tmp}/aap-casc-push.XXXXXX")
clone_url="${base_url}/${owner}/${repo}.git"
case "$clone_url" in
    *://*) clone_url="${clone_url%%://*}://${login}@${clone_url#*://}" ;;
esac
info "Cloning ${base_url}/${owner}/${repo}"
check_classic_write_scope
git_opts=(-c credential.helper=)
[[ "$insecure" == true ]] && git_opts+=(-c http.sslVerify=false)
git "${git_opts[@]}" clone "$clone_url" "$workdir"

if [[ -n "$branch" ]]; then
    if git -C "$workdir" show-ref --verify --quiet "refs/remotes/origin/${branch}"; then
        git -C "$workdir" checkout -B "$branch" "origin/${branch}"
    else
        git -C "$workdir" checkout -B "$branch"
    fi
else
    branch=$(git -C "$workdir" symbolic-ref --short HEAD 2>/dev/null || true)
    if [[ -z "$branch" ]]; then
        branch=main
        git -C "$workdir" checkout -B main
    fi
fi

case "$workdir" in
    "${TMPDIR:-/tmp}"/aap-casc-push.*) ;;
    *) die "Internal error: unexpected work directory." ;;
esac
# Replace only this Organization/environment. Other folders in the repository stay.
rm -rf "${workdir}/${remote_root}"
mkdir -p "${workdir}/${remote_root}"
tar_excludes=(--exclude '.git' --exclude '.github_token' --exclude '.gitea_token' --exclude '.vault_pass' --exclude '.vault_pass.txt')
if [[ -n "$token_in_tree" ]]; then
    tar_excludes+=(--exclude "$token_in_tree")
fi
tar -C "$target" -cf - "${tar_excludes[@]}" . | tar -C "${workdir}/${remote_root}" -xf -
if [[ -n "$token_in_tree" && -e "${workdir}/${remote_root}/${token_in_tree}" ]]; then
    die "Refusing to push the token file at ${token_in_tree}."
fi

git -C "$workdir" add -A -- "$remote_root"
if git -C "$workdir" diff --cached --name-only | grep -E '(^|/)\.(github|gitea)_token$|(^|/)\.vault_pass(/|$)|(^|/)\.vault_pass\.txt$' | grep -q .; then
    die "Refusing to push credential files."
fi

if git -C "$workdir" diff --cached --quiet; then
    info "${forge_name} already matches ${remote_root}. Nothing to commit."
    exit 0
fi

git_name=$(git -C "$workdir" config --get user.name || true)
git_email=$(git -C "$workdir" config --get user.email || true)
[[ -n "$git_name" && -n "$git_email" ]] \
    || die "Set git user.name and user.email, then run this script again."

info "Committing:"
git -C "$workdir" diff --cached --name-status
git -C "$workdir" commit -m "$message"

info "Pushing ${branch} to ${owner}/${repo}."
# An empty credential.helper drops the system helper (for example osxkeychain)
# so this push reads the token from the local file via GIT_ASKPASS.
if ! git -C "$workdir" "${git_opts[@]}" push -u origin "HEAD:refs/heads/${branch}"; then
    write_access_help
    exit 1
fi
info "Pushed ${branch} to ${base_url}/${owner}/${repo}"
