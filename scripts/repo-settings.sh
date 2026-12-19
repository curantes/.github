#!/usr/bin/env bash
# Compare GitHub repository settings with config/, or apply them.
#
#   repo-settings.sh [--check] [repo...]   compare (default: every repo in config/repos,
#                                          and every private repo)
#   repo-settings.sh --apply repo...       apply, then compare
#   repo-settings.sh --validate            check the config files, offline
#
# Needs gh, logged in with admin rights on the repos, and jq.
# Exit status: 0 all as declared, 1 something differs, 2 error.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
owner=${REPO_SETTINGS_OWNER:-curantes}
config=${REPO_SETTINGS_CONFIG:-$root/config}
# Required checks must come from GitHub Actions, not from any app that can
# report a status.
actions_app_id=15368

die() {
	echo "error: $*" >&2
	exit 2
}

usage() {
	sed -n '2,10s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"
}

# config/baseline.json with the repo's own file applied, reduced to what
# GitHub Free supports for the repo's visibility. Private repos have no
# file, because config/ is public: they get the baseline.
declared() {
	local repo=$1 visibility=$2 own='{}'
	if has_config "$repo"; then
		own=$(<"$config/repos/$repo.json")
	fi
	jq -n --slurpfile base "$config/baseline.json" --argjson own "$own" \
		--arg visibility "$visibility" --argjson app "$actions_app_id" '
		({required_checks: [], up_to_date: false, signed_commits: true,
		  auto_merge: false, actions_create_prs: false} + $own) as $own
		| $base[0]
		| .repo.allow_auto_merge = $own.auto_merge
		| .workflow.can_approve_pull_request_reviews = $own.actions_create_prs
		| .ruleset.rules |= map(
			if .type == "required_signatures" then select($own.signed_commits)
			elif .type == "required_status_checks" then
				select($own.required_checks | length > 0)
				| .parameters.strict_required_status_checks_policy = $own.up_to_date
				| .parameters.required_status_checks =
					($own.required_checks | sort | map({context: ., integration_id: $app}))
			else . end)
		| if $visibility == "public" then . else
			del(.security, .fork_prs, .private_vulnerability_reporting, .other_rulesets, .ruleset)
		  end'
}

# true or false for endpoints that answer 204 (on) or 404 (off).
toggle_state() {
	local err
	if err=$(gh api "$1" 2>&1 >/dev/null); then
		echo true
	elif [[ $err == *"HTTP 404"* ]]; then
		echo false
	else
		echo "$err" >&2
		return 1
	fi
}

# Answers with a body, or with 404 while Dependabot alerts are off.
update_prs_state() {
	local out
	if out=$(gh api "$1" 2>&1); then
		jq .enabled <<<"$out"
	elif [[ $out == *"HTTP 404"* ]]; then
		echo false
	else
		echo "$out" >&2
		return 1
	fi
}

# The live settings in the shape of config/baseline.json.
live() {
	local path=$1 visibility=$2
	local repo actions workflow alerts updates
	local forks=null reports=null rulesets='[]' ruleset=null id
	repo=$(gh api "$path") || return 1
	actions=$(gh api "$path/actions/permissions") || return 1
	workflow=$(gh api "$path/actions/permissions/workflow") || return 1
	alerts=$(toggle_state "$path/vulnerability-alerts") || return 1
	updates=$(update_prs_state "$path/automated-security-fixes") || return 1
	if [[ $visibility == public ]]; then
		forks=$(gh api "$path/actions/permissions/fork-pr-contributor-approval") || return 1
		reports=$(gh api "$path/private-vulnerability-reporting") || return 1
		rulesets=$(gh api "$path/rulesets?includes_parents=false&per_page=100") || return 1
		id=$(ruleset_id "$rulesets") || return 1
		if [[ -n $id ]]; then
			ruleset=$(gh api "$path/rulesets/$id") || return 1
		fi
	fi
	jq -n --argjson repo "$repo" --argjson actions "$actions" --argjson workflow "$workflow" \
		--argjson alerts "$alerts" --argjson updates "$updates" --argjson forks "$forks" \
		--argjson reports "$reports" --argjson rulesets "$rulesets" --argjson ruleset "$ruleset" \
		--arg name "$(ruleset_name)" --arg visibility "$visibility" '
		{
			$repo, $actions, $workflow,
			dependabot_alerts: $alerts,
			dependabot_update_prs: $updates
		}
		| if $visibility != "public" then . else . + {
			security: (($repo.security_and_analysis // {}) | map_values(.status?)),
			fork_prs: $forks,
			private_vulnerability_reporting: $reports.enabled,
			other_rulesets: [$rulesets[].name | select(. != $name)],
			$ruleset
		  } end'
}

ruleset_name() {
	jq -r .ruleset.name "$config/baseline.json"
}

ruleset_id() {
	jq -r --arg name "$(ruleset_name)" 'first(.[] | select(.name == $name) | .id) // empty' <<<"$1"
}

# One line per setting that differs. Only settings named in the baseline are
# compared, plus live rules and rulesets the baseline doesn't have.
differences() {
	jq -rn --argjson want "$1" --argjson have "$2" '
		def flat($path):
			if type == "object" and length > 0
			then to_entries[] | .key as $k | .value | flat($path + [$k])
			elif . == {} and ($path | length) == 1 then empty
			else {($path | join(".")): .} end;
		# Keep only the keys of $like.
		def only($like): with_entries(select(.key as $k | $like | has($k)));
		def by_type: map({(.type): (.parameters // {})}) | add // {};
		def checks: if has("required_status_checks") then
			.required_status_checks |= (map({context, integration_id}) | sort_by(.context)) else . end;

		($want | if has("ruleset") then .ruleset.rules |= by_type else . end) as $want
		| ($have | only($want)
			| .repo |= only($want.repo)
			| .actions |= only($want.actions)
			| .workflow |= only($want.workflow)
			| if has("security") then .security |= only($want.security) else . end
			| if has("fork_prs") then .fork_prs |= only($want.fork_prs) else . end
			| if .ruleset != null then
				(.ruleset.bypass_actors // "hidden (needs admin rights)") as $bypass
				| .ruleset |= only($want.ruleset)
				| .ruleset.bypass_actors = $bypass
				| .ruleset.rules |= (by_type | with_entries(
					.key as $type
					| if $want.ruleset.rules | has($type)
					  then .value |= (only($want.ruleset.rules[$type]) | checks)
					  else . end))
			  else . end) as $have
		# Report a missing ruleset or rule as one line, not one per parameter.
		| (if ($want | has("ruleset")) and $have.ruleset == null
		   then [($want | .ruleset = "present"), ($have | .ruleset = "missing")]
		   elif $want | has("ruleset") then
			(($want.ruleset.rules | keys) - ($have.ruleset.rules | keys)) as $missing
			| (($have.ruleset.rules | keys) - ($want.ruleset.rules | keys)) as $extra
			| [reduce $missing[] as $t ($want; .ruleset.rules[$t] = "present"),
			   reduce $extra[] as $t ($have; .ruleset.rules[$t] = "present")]
		   else [$want, $have] end)
		| map([flat([])] | add) as [$w, $h]
		| def show($from; $key): if $from | has($key) then $from[$key] | tojson else "not set" end;
		(($w | keys) + ($h | keys) | unique[]) as $key
		| select(show($w; $key) != show($h; $key))
		| "  \($key): declared \(show($w; $key)), live \(show($h; $key))"'
}

send() {
	local method=$1 path=$2 body=$3
	gh api -X "$method" "$path" --silent --input - <<<"$body" ||
		die "$method $path failed; the repository may be half applied"
}

has_config() {
	[[ -f $config/repos/$1.json ]]
}

# Public repos need a config file, private ones must not have one.
config_fits() {
	if [[ $2 == public ]]; then
		has_config "$1" && return 0
		echo "error: $1 is public and has no file in config/repos" >&2
	else
		has_config "$1" || return 0
		echo "error: $1 is private, but config/repos/$1.json names it in public: remove the file" >&2
	fi
	return 1
}

visibility_of() {
	gh api "repos/$owner/$1" | jq -er .visibility
}

check_repo() {
	local repo=$1 visibility want have diff
	visibility=$(visibility_of "$repo") || die "$repo: can't read the repository"
	config_fits "$repo" "$visibility" || exit 2
	want=$(declared "$repo" "$visibility") || die "$repo: can't build the declared settings"
	have=$(live "repos/$owner/$repo" "$visibility") || die "$repo: can't read the live settings"
	diff=$(differences "$want" "$have") || die "$repo: can't compare the settings"
	if [[ -z $diff ]]; then
		echo "$repo ($visibility): ok"
		return 0
	fi
	printf '%s (%s): differs\n%s\n' "$repo" "$visibility" "$diff"
	return 1
}

# True when it is known that no project is linked to the repo.
no_projects() {
	local count
	# shellcheck disable=SC2016 # GraphQL variables
	count=$(gh api graphql -F owner="$owner" -F name="$1" -f query='
		query($owner: String!, $name: String!) {
			repository(owner: $owner, name: $name) { projectsV2 { totalCount } }
		}' 2>/dev/null | jq -er .data.repository.projectsV2.totalCount) && [[ $count == 0 ]]
}

apply_repo() {
	local repo=$1 path=repos/$owner/$1 visibility want body now rulesets id
	visibility=$(visibility_of "$repo") || die "$repo: can't read the repository"
	want=$(declared "$repo" "$visibility") || die "$repo: can't build the declared settings"
	echo "Applying to $owner/$repo ($visibility)"

	body=$(jq -c .repo <<<"$want")
	now=$(gh api "$path") || die "$repo: can't read the repository"
	if [[ $(jq .has_projects <<<"$now") != false ]] && ! no_projects "$repo"; then
		echo "  Projects stay on: some are linked, or gh lacks the read:project scope." >&2
		echo "  See https://github.com/$owner/$repo/projects and turn them off by hand." >&2
		body=$(jq -c 'del(.has_projects)' <<<"$body")
	fi
	send PATCH "$path" "$body"
	send PUT "$path/actions/permissions" "$(jq -c .actions <<<"$want")"
	send PUT "$path/actions/permissions/workflow" "$(jq -c .workflow <<<"$want")"
	toggle "$path/vulnerability-alerts" "$(jq .dependabot_alerts <<<"$want")"
	toggle "$path/automated-security-fixes" "$(jq .dependabot_update_prs <<<"$want")"

	if [[ $visibility == public ]]; then
		send PATCH "$path" "$(jq -c '{security_and_analysis: (.security | map_values({status: .}))}' <<<"$want")"
		send PUT "$path/actions/permissions/fork-pr-contributor-approval" "$(jq -c .fork_prs <<<"$want")"
		toggle "$path/private-vulnerability-reporting" "$(jq .private_vulnerability_reporting <<<"$want")"
		# Matched by name: update the existing ruleset, or create it.
		rulesets=$(gh api "$path/rulesets?includes_parents=false&per_page=100") ||
			die "$repo: can't read the rulesets; the repository may be half applied"
		id=$(ruleset_id "$rulesets") || die "$repo: can't read the rulesets"
		if [[ -n $id ]]; then
			send PUT "$path/rulesets/$id" "$(jq -c .ruleset <<<"$want")"
		else
			send POST "$path/rulesets" "$(jq -c .ruleset <<<"$want")"
		fi
	fi
}

toggle() {
	local method=DELETE
	[[ $2 == true ]] && method=PUT
	gh api -X "$method" "$1" --silent ||
		die "$method $1 failed; the repository may be half applied"
}

validate() {
	local file bad=0 problems
	jq -e 'has("repo") and has("ruleset")' "$config/baseline.json" >/dev/null || die "config/baseline.json is not usable"
	for file in "$config"/repos/*.json; do
		problems=$(jq -rs '
			if length != 1 or (.[0] | type) != "object" then "must hold one JSON object" else .[0] |
			{note: "string", required_checks: "array", up_to_date: "boolean",
			 signed_commits: "boolean", auto_merge: "boolean", actions_create_prs: "boolean"} as $types
			| (to_entries[] | select($types[.key] != (.value | type))
				| "unknown key or wrong type: \(.key)"),
			  (if has("required_checks") then empty else "required_checks is missing" end),
			  (if (.required_checks | type) == "array" and any(.required_checks[]; type != "string" or . == "")
			   then "required_checks must be a list of names" else empty end)
			end' "$file") || problems="not valid JSON"
		[[ -z $problems ]] && continue
		bad=1
		while IFS= read -r problem; do
			echo "${file#"$config"/}: $problem" >&2
		done <<<"$problems"
	done
	[[ $bad == 0 ]] || exit 2
}

configured_repos() {
	local file
	for file in "$config"/repos/*.json; do
		basename "$file" .json
	done
}

# Names of the repos in $1 (from `gh repo list`) that are private, or public.
names_of() {
	jq -r --arg visibility "$2" '
		map(select((.visibility == "PUBLIC") == ($visibility == "public")) | .name) | sort[]' <<<"$1"
}

# Check one repo in a subshell, so an error there doesn't stop the others,
# and keep the worst result in main's $status.
check() {
	local result=0
	(check_repo "$1") || result=$?
	((result <= status)) || status=$result
}

# GitHub can answer with the old settings for a few seconds after a change,
# so compare again before reporting a difference.
check_applied() {
	local try out result
	for try in 1 2 3 4; do
		result=0
		out=$(check_repo "$1") || result=$?
		[[ $result == 1 && $try != 4 ]] || break
		sleep "${REPO_SETTINGS_RETRY_DELAY:-5}"
	done
	[[ -z $out ]] || echo "$out"
	((result <= status)) || status=$result
}

main() {
	local mode=check repo status=0 visibility all='[]'
	local -a repos=()
	while (($#)); do
		case $1 in
		--check) mode=check ;;
		--apply) mode=apply ;;
		--validate) mode=validate ;;
		-h | --help)
			usage
			return 0
			;;
		-*) die "unknown option $1 (see --help)" ;;
		*) repos+=("$1") ;;
		esac
		shift
	done

	# Dotfiles count: the repo .github has a config file too.
	shopt -s dotglob nullglob
	validate
	if [[ $mode == validate ]]; then
		echo "config ok"
		return 0
	fi
	if [[ $mode == apply ]]; then
		((${#repos[@]})) || die "--apply needs the names of the repos"
		# Before the first write to any of them.
		for repo in "${repos[@]}"; do
			visibility=$(visibility_of "$repo") || die "$repo: can't read the repository"
			config_fits "$repo" "$visibility" || exit 2
		done
		for repo in "${repos[@]}"; do
			apply_repo "$repo"
			check_applied "$repo"
		done
		return "$status"
	fi
	if ((!${#repos[@]})); then
		# Own repos that are neither archived nor forks.
		all=$(gh repo list "$owner" --source --no-archived --limit 1000 --json name,visibility) ||
			die "can't list the repositories of $owner"
		mapfile -t repos < <({ configured_repos && names_of "$all" private; } | awk '!seen[$0]++')
	fi
	for repo in "${repos[@]}"; do
		check "$repo"
	done
	# Public repos that nobody decided about.
	while IFS= read -r repo; do
		[[ -z $repo ]] || has_config "$repo" || echo "No config file: $repo"
	done < <(names_of "$all" public)
	return "$status"
}

main "$@"
