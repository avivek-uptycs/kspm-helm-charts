# shellcheck shell=bash
# =============================================================================
# lib/github-list.sh – gh_list <url> <what>: read ONE GitHub API list for pr-watch.sh / merge-watch.sh.
#   Sets PULLS to the answer body (return 0), or prints a plain reason with the next step on stderr and exits 2
#   ("could not list <what> from <url> (nothing started, state unchanged): <reason>"). Call it directly (no $(...)):
#   gh_list "$url" "open PRs"; [ -z "$GH_NOTE" ] || echo "# WARNING: $GH_NOTE"
#   GH_NOTE is set when the token was refused (401: expired / revoked) and the list was read WITHOUT login instead – PR
#   runs keep starting, the job turns yellow and says to renew the token (an expired token must never stop them).
# Env: GH_READ_TOKEN – optional. Jenkins passes the credential helm-bot-github-token by name (Watch PRs / Watch merges):
#        GitHub then allows 5000 requests an hour instead of 60 per IP address (the 60 ran out on 2026-12-21). It goes
#        to curl on stdin as a config line – never on the command line, never in a log. Characters no GitHub token has
#        -> not sent, exit 2.
#      CURL – the curl to use (default curl; the tests use a stand-in).
# =============================================================================
# shellcheck disable=SC2034  # PULLS and GH_NOTE are set here for the calling script to read
gh_list() {
  local url=$1 what=$2 tmp code rc=0 how left reset when msg
  GH_NOTE=""
  tmp=$(mktemp -d) || { echo "ERROR: could not list $what: cannot make a temp folder" >&2; exit 2; }
  local args=(-sS --max-time 30 --retry 2 --retry-delay 5 -D "$tmp/h" -o "$tmp/b" -w '%{http_code}'
              -H 'Accept: application/vnd.github+json')
  if [ -n "${GH_READ_TOKEN:-}" ]; then
    if ! [[ "$GH_READ_TOKEN" =~ ^[A-Za-z0-9_]+$ ]]; then
      rm -rf "$tmp"
      echo "ERROR: could not list $what from $url (nothing started, state unchanged): GH_READ_TOKEN has characters no GitHub token has – it was NOT sent; check the Jenkins credential helm-bot-github-token" >&2
      exit 2
    fi
    how="with the token helm-bot-github-token (5000 requests an hour)"
    code=$(printf 'header = "Authorization: Bearer %s"\n' "$GH_READ_TOKEN" | "${CURL:-curl}" "${args[@]}" --config - "$url" 2>"$tmp/e") || rc=$?
  else
    how="without login (60 requests an hour per IP address)"
    code=$("${CURL:-curl}" "${args[@]}" "$url" 2>"$tmp/e") || rc=$?
  fi
  if [ "$rc" = 0 ] && [[ "$code" =~ ^2[0-9][0-9]$ ]]; then
    PULLS=$(cat "$tmp/b"); rm -rf "$tmp"; return 0
  fi
  if [ "$rc" != 0 ]; then
    msg="could not reach GitHub (curl exit $rc: $(head -c 200 "$tmp/e" | tr '\n' ' ')) – network problem; the next run tries again"
  else
    left=$(tr -d '\r' < "$tmp/h" 2>/dev/null | awk -F': *' 'tolower($1) == "x-ratelimit-remaining" { v = $2 } END { print v }')
    reset=$(tr -d '\r' < "$tmp/h" 2>/dev/null | awk -F': *' 'tolower($1) == "x-ratelimit-reset" { v = $2 } END { print v }')
    if { [ "$code" = 403 ] || [ "$code" = 429 ]; } && [ "$left" = 0 ]; then
      when=""; [[ "$reset" =~ ^[0-9]{1,12}$ ]] && when=$(date -u -d "@$reset" +%H:%M 2>/dev/null)
      msg="GitHub's hourly limit for requests $how is used up – it refills at ${when:-the full hour} UTC; the next run (or Build Now after that) works again"
    elif [ "$code" = 401 ] && [ -n "${GH_READ_TOKEN:-}" ]; then
      rm -rf "$tmp"
      GH_READ_TOKEN="" gh_list "$url" "$what"       # read again without login (exits 2 itself if that fails too)
      GH_NOTE="GitHub refused the read token (HTTP 401: wrong, expired or revoked) – the $what were read without login instead (60 requests an hour); renew the Jenkins credential helm-bot-github-token (ci/JENKINS_SETUP.md 11a)"
      return 0
    elif [ "$code" = 401 ]; then
      msg="HTTP 401 although no token was sent: $(head -c 200 "$tmp/b" | tr '\n' ' ')"
    else
      msg="HTTP ${code:-none}: $(head -c 300 "$tmp/b" | tr '\n' ' ')"
    fi
  fi
  rm -rf "$tmp"
  echo "ERROR: could not list $what from $url (nothing started, state unchanged): $msg" >&2
  exit 2
}
