#!/usr/bin/env bats
bats_require_minimum_version 1.5.0

setup() {
	root=$BATS_TEST_DIRNAME/..
	script=$root/scripts/repo-settings.sh
	export GH_STATE=$BATS_TEST_TMPDIR/state
	export REPO_SETTINGS_CONFIG=$BATS_TEST_TMPDIR/config
	mkdir -p "$GH_STATE" "$REPO_SETTINGS_CONFIG/repos" "$BATS_TEST_TMPDIR/bin"
	cp "$root/config/baseline.json" "$REPO_SETTINGS_CONFIG/"
	cp "$root/test/gh" "$BATS_TEST_TMPDIR/bin/gh"
	PATH=$BATS_TEST_TMPDIR/bin:$PATH
	echo '[]' >"$GH_STATE/repo-list"
	echo 0 >"$GH_STATE/projects"
	export REPO_SETTINGS_RETRY_DELAY=0
}

# A repo as GitHub creates it, with the given config file if any.
new_repo() {
	local dir=$GH_STATE/$1
	mkdir -p "$dir"
	[ -z "${3-}" ] || echo "$3" >"$REPO_SETTINGS_CONFIG/repos/$1.json"
	jq -n --arg v "$2" '{visibility: $v, allow_merge_commit: true, allow_rebase_merge: true,
		allow_squash_merge: true, allow_auto_merge: false, delete_branch_on_merge: false,
		has_wiki: true, has_projects: true, description: "x"}' >"$dir/repo"
	echo '{"enabled":true,"allowed_actions":"all","sha_pinning_required":false}' >"$dir/actions_permissions"
	echo '{"default_workflow_permissions":"write","can_approve_pull_request_reviews":true}' >"$dir/actions_permissions_workflow"
	echo '{"approval_policy":"first_time_contributors"}' >"$dir/actions_permissions_fork-pr-contributor-approval"
}

edit() {
	jq "$2" "$1" >"$BATS_TEST_TMPDIR/edited"
	mv "$BATS_TEST_TMPDIR/edited" "$1"
}

@test "the real config is valid" {
	REPO_SETTINGS_CONFIG=$root/config run "$script" --validate
	[ "$status" -eq 0 ]
}

@test "validate names unknown keys, wrong types and a missing check list" {
	echo '{"required_check":["a"],"auto_merge":"yes"}' >"$REPO_SETTINGS_CONFIG/repos/a.json"
	run "$script" --validate
	[ "$status" -eq 2 ]
	[[ $output == *"unknown key or wrong type: required_check"* ]]
	[[ $output == *"unknown key or wrong type: auto_merge"* ]]
	[[ $output == *"required_checks is missing"* ]]
}

@test "validate rejects empty files and several values" {
	for content in '' '[]' '{"required_checks":[]}{"required_checks":[]}' '{'; do
		printf '%s' "$content" >"$REPO_SETTINGS_CONFIG/repos/a.json"
		run "$script" --validate
		[ "$status" -eq 2 ]
	done
}

@test "check reports differences, exits 1 and writes nothing" {
	new_repo a public '{"required_checks":["ci"]}'
	run "$script" --check a
	[ "$status" -eq 1 ]
	[[ $output == *"a (public): differs"* ]]
	[[ $output == *"repo.allow_merge_commit: declared false, live true"* ]]
	[[ $output == *'ruleset: declared "present", live "missing"'* ]]
	[[ $output != *"security: "* ]]
	[[ $output == *"private_vulnerability_reporting: declared true, live false"* ]]
	[ ! -e "$GH_STATE/log" ]
}

@test "apply brings a new public repo to the declared state" {
	new_repo a public '{"required_checks":["b","a"],"auto_merge":true,"up_to_date":true}'
	run "$script" --apply a
	echo "$output"
	[ "$status" -eq 0 ]
	[[ $output == *"a (public): ok"* ]]
	run jq -c '.rules[] | select(.type == "required_status_checks").parameters' "$GH_STATE/a/ruleset-7"
	[[ $output == *'"strict_required_status_checks_policy":true'* ]]
	[[ $output == *'[{"context":"a","integration_id":15368},{"context":"b","integration_id":15368}]'* ]]
	[ "$(jq .allow_auto_merge "$GH_STATE/a/repo")" = true ]
	[ "$(jq -r .description "$GH_STATE/a/repo")" = x ]
}

@test "apply compares again when GitHub still returns the old settings" {
	new_repo a public '{"required_checks":["ci"]}'
	echo 3 >"$GH_STATE/stale"
	run "$script" --apply a
	echo "$output"
	[ "$status" -eq 0 ]
	[[ $output != *differs* ]]
}

@test "apply gives up on a difference that stays" {
	new_repo a public '{"required_checks":["ci"]}'
	echo 100 >"$GH_STATE/stale"
	run "$script" --apply a
	[ "$status" -eq 1 ]
	[ "$(grep -c differs <<<"$output")" -eq 1 ]
}

@test "apply updates the existing ruleset instead of adding one" {
	new_repo a public '{"required_checks":["ci"]}'
	echo '{"id":42,"name":"main","enforcement":"active","bypass_actors":[],"rules":[]}' >"$GH_STATE/a/ruleset-42"
	run "$script" --apply a
	[ "$status" -eq 0 ]
	grep -q '^PUT repos/curantes/a/rulesets/42 ' "$GH_STATE/log"
	[ ! -e "$GH_STATE/a/ruleset-7" ]
}

@test "check sees drift in an applied ruleset" {
	new_repo a public '{"required_checks":["ci"]}'
	"$script" --apply a
	edit "$GH_STATE/a/ruleset-7" '.bypass_actors = [{"actor_id":5}]
		| .rules |= map(select(.type != "required_signatures")) + [{"type":"creation"}]
		| (.rules[] | select(.type == "pull_request").parameters.allowed_merge_methods) = ["merge"]
		| (.rules[] | select(.type == "required_status_checks").parameters.required_status_checks) = [{"context":"ci"}]'
	run "$script" a
	[ "$status" -eq 1 ]
	[[ $output == *'ruleset.bypass_actors: declared [], live [{"actor_id":5}]'* ]]
	[[ $output == *'required_signatures: declared "present", live not set'* ]]
	[[ $output == *'creation: declared not set, live "present"'* ]]
	[[ $output == *'allowed_merge_methods: declared ["squash"], live ["merge"]'* ]]
	[[ $output == *'live [{"context":"ci","integration_id":null}]'* ]]
}

@test "check reports a hidden bypass list, rulesets it doesn't know and ignores new parameters" {
	new_repo a public '{"required_checks":["ci"]}'
	"$script" --apply a
	edit "$GH_STATE/a/ruleset-7" '(.rules[] | select(.type == "pull_request").parameters.something_new) = true'
	"$script" a
	edit "$GH_STATE/a/ruleset-7" 'del(.bypass_actors)'
	echo '{"id":8,"name":"tags"}' >"$GH_STATE/a/ruleset-8"
	run "$script" a
	[ "$status" -eq 1 ]
	[[ $output == *"hidden (needs admin rights)"* ]]
	[[ $output == *'other_rulesets: declared [], live ["tags"]'* ]]
}

@test "signed_commits and actions_create_prs change the declared state" {
	new_repo a public '{"required_checks":["ci"],"signed_commits":false,"actions_create_prs":true}'
	run "$script" --apply a
	[ "$status" -eq 0 ]
	run ! grep -q required_signatures "$GH_STATE/a/ruleset-7"
	[ "$(jq .can_approve_pull_request_reviews "$GH_STATE/a/actions_permissions_workflow")" = true ]
}

@test "a private repo needs no config file and gets no public-only settings" {
	new_repo a private
	run "$script" --apply a
	echo "$output"
	[ "$status" -eq 0 ]
	[[ $output == *"a (private): ok"* ]]
	run ! grep -qE 'rulesets|security_and_analysis|fork-pr|private-vuln' "$GH_STATE/log"
	[ -e "$GH_STATE/a/alerts" ]
}

@test "projects stay on when some are linked or that can't be read" {
	new_repo a public '{"required_checks":["ci"]}'
	for state in 2 unreadable; do
		if [ "$state" = unreadable ]; then rm "$GH_STATE/projects"; else echo "$state" >"$GH_STATE/projects"; fi
		run "$script" --apply a
		[ "$status" -eq 1 ]
		[[ $output == *"Projects stay on"* ]]
		[[ $output == *"repo.has_projects: declared false, live true"* ]]
	done
}

@test "apply needs known repo names" {
	new_repo a public '{"required_checks":["ci"]}'
	run "$script" --apply
	[ "$status" -eq 2 ]
	run "$script" --apply a nope
	[ "$status" -eq 2 ]
	[ ! -e "$GH_STATE/log" ]
}

@test "check without names covers dotfile and private repos, and lists public ones without config" {
	new_repo .github public '{"required_checks":["ci"]}'
	new_repo secret private
	echo '[{"name":".github","visibility":"PUBLIC"},{"name":"secret","visibility":"PRIVATE"},{"name":"new-one","visibility":"PUBLIC"}]' >"$GH_STATE/repo-list"
	run "$script"
	echo "$output"
	[ "$status" -eq 1 ]
	[[ $output == *".github (public): differs"* ]]
	[[ $output == *"secret (private): differs"* ]]
	[[ $output != *"No config file: secret"* ]]
	[[ $output == *"No config file: new-one" ]]
}

@test "a config file that names a private repo is an error" {
	new_repo a public '{"required_checks":["ci"]}'
	new_repo secret private '{"required_checks":[]}'
	run "$script" secret
	[ "$status" -eq 2 ]
	[[ $output == *"names it in public"* ]]
	run "$script" --apply a secret
	[ "$status" -eq 2 ]
	[[ $output == *"names it in public"* ]]
	[ ! -e "$GH_STATE/log" ]
}

@test "a public repo without a config file is not touched" {
	new_repo a public
	run "$script" a
	[ "$status" -eq 2 ]
	run "$script" --apply a
	[ "$status" -eq 2 ]
	[[ $output == *"has no file in config/repos"* ]]
	[ ! -e "$GH_STATE/log" ]
}

@test "an API error is an error, not a difference" {
	new_repo a public '{"required_checks":["ci"]}'
	rm "$GH_STATE/a/actions_permissions"
	run "$script" a
	[ "$status" -eq 2 ]
	[[ $output == *"can't read the live settings"* ]]
}

@test "an unreadable repo doesn't hide the others" {
	new_repo a public '{"required_checks":["ci"]}'
	new_repo b public '{"required_checks":["ci"]}'
	echo "GET repos/curantes/a" >"$GH_STATE/fail"
	run "$script"
	[ "$status" -eq 2 ]
	[[ $output == *"a: can't read the repository"* ]]
	[[ $output == *"b (public): differs"* ]]
}

@test "a failed write is an error and stops the run" {
	new_repo a public '{"required_checks":["ci"]}'
	new_repo b public '{"required_checks":["ci"]}'
	for request in "PATCH repos/curantes/a" "PUT repos/curantes/a/vulnerability-alerts" "GET repos/curantes/a/rulesets"; do
		echo "$request" >"$GH_STATE/fail"
		run "$script" --apply a b
		[ "$status" -eq 2 ]
		[[ $output == *"may be half applied"* ]]
		run ! grep -q curantes/b "$GH_STATE/log"
	done
}
