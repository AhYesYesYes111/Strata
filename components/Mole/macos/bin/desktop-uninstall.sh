#!/bin/bash
# Strata's graphical review of a single, exact installed app. The desktop sends
# the preview's SHA-256 and selected personal paths back when the user confirms.
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/uninstall.sh"

# The CLI's exit trap restores a terminal cursor and always writes a session
# end marker. Desktop previews have no terminal and open no removal session.
desktop_uninstall_cleanup() {
    if [[ "${_MOLE_OPLOG_RUN_COMMAND:-}" == uninstall ]]; then
        log_operation_session_end uninstall "${files_cleaned:-0}" "${total_size_cleaned:-0}" || true
    fi
    cleanup_temp_files
}
trap desktop_uninstall_cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

desktop_json_strings() {
    local path comma=""
    printf '['
    while IFS= read -r path; do
        [[ -n "$path" ]] || continue
        [[ ! "$path" =~ [[:cntrl:]] ]] || return 1
        printf '%s"%s"' "$comma" "$(uninstall_list_json_escape "$path")"
        comma=,
    done <<< "$1"
    printf ']'
}

# Keep a data directory reached through a redirected ancestor out of the
# removal plan. The home itself may use macOS's /var alias.
desktop_reviewable_data_path() {
    local path="$1" parent="${1%/*}" physical_parent
    [[ "$path" == "$HOME/"* && "$parent" != "$HOME" ]] || return 1
    case "$path" in
        "$HOME/Library/Group Containers/"*) return 1 ;;
    esac
    physical_parent=$(cd -P "$parent" && pwd -P) || return 1
    [[ "$physical_parent" == "$home_root${parent#"$HOME"}" ]]
}

desktop_review_plan() {
    # Mole's discovery and classification helpers fill these caller-owned
    # arrays. Only the terminal workflow runs its process, login and Dock
    # teardown. The graphical confirmation covers the displayed Trash moves.
    local -a running_apps=() sudo_apps=() brew_cask_apps=() blocked_apps=()
    local -a manual_removal_apps=() leftover_notes=() app_details=()
    local total_estimated_size=0 _batch_scan_stage="" _batch_scan_app_name=""
    _batch_scan_app_details || return 1
    [[ ${#app_details[@]} -eq 1 ]] || return 1
    if [[ ${#brew_cask_apps[@]} -gt 0 ]]; then
        desktop_error=managed
        return 1
    fi
    if [[ ${#sudo_apps[@]} -gt 0 ]]; then
        desktop_error=permissions
        return 1
    fi
    if [[ ${#running_apps[@]} -gt 0 ]]; then
        desktop_error=running
        return 1
    fi

    local -a _review_original_details=("${app_details[@]}")
    local -a _review_auto_files=() _review_personal_files=() _review_app_sizes=()
    local -a _review_personal_paths=() _review_selected_paths=()
    _uninstall_prepare_data_review classify-only || return 1

    local name bundle_id removal_metadata system_paths sibling_guard app_identity original_id info_identity selector
    IFS='|' read -r name _ bundle_id _ _ removal_metadata <<< "${_review_original_details[0]}"
    IFS='|' read -r _ _ _ _ _ _ system_paths _ sibling_guard app_identity original_id _ info_identity selector <<< "$removal_metadata"
    if [[ "$original_id" != "$app_id" ]]; then
        desktop_error=changed
        return 1
    fi
    local info_hash
    info_hash=$(mole_file_sha256 "$desktop_path/Contents/Info.plist") || return 1
    local review_only token automatic="" personal="" identities="" path identity
    review_only=$(decode_file_list "$system_paths" "$name") || return 1
    _review_personal_paths=()
    local category files
    for category in automatic personal; do
        files="${_review_auto_files[0]}"
        [[ "$category" == automatic ]] || files="${_review_personal_files[0]}"
        while IFS= read -r path; do
            [[ -n "$path" ]] || continue
            [[ ! "$path" =~ [[:cntrl:]] ]] || return 1
            if ! desktop_reviewable_data_path "$path"; then
                review_only=$(append_line "$review_only" "$path")
                continue
            fi
            identity=$(mole_deletion_identity "$path") || { desktop_error=changed; return 1; }
            identities=$(append_line "$identities" "$identity $path")
            if [[ "$category" == automatic ]]; then
                automatic=$(append_line "$automatic" "$path")
            else
                personal=$(append_line "$personal" "$path")
                _review_personal_paths+=("$path")
            fi
        done <<< "$files"
    done
    token=$(printf '%s\0' "$desktop_path" "$info_hash" "$bundle_id" "$removal_metadata" "$automatic" "$personal" "$review_only" "$identities" |
        /usr/bin/shasum -a 256 | awk '{print $1}') || return 1
    if [[ "$desktop_action" == preview ]]; then
        local notes="" note
        [[ "$sibling_guard" == none ]] || notes=shared
        for note in "${leftover_notes[@]+"${leftover_notes[@]}"}"; do
            if [[ "$note" == *'Leftovers kept (scan timed out)' ]]; then notes=$(append_line "$notes" scanIncomplete); fi
        done
        if uninstall_app_is_steam_launcher "$desktop_path"; then notes=$(append_line "$notes" steam); fi
        local automatic_json personal_json review_json notes_json
        automatic_json=$(desktop_json_strings "$automatic") || return 1
        personal_json=$(desktop_json_strings "$personal") || return 1
        review_json=$(desktop_json_strings "$review_only") || return 1
        notes_json=$(desktop_json_strings "$notes") || return 1
        printf '{"token":"%s","application":"%s","automatic":%s,"personal":%s,"reviewOnly":%s,"notes":%s}\n' \
            "$token" "$(uninstall_list_json_escape "$desktop_path")" \
            "$automatic_json" "$personal_json" "$review_json" "$notes_json" >&3
        desktop_reviewed=true
        return 0
    fi

    if [[ "$token" != "$desktop_token" ]]; then
        desktop_error=changed
        return 1
    fi
    desktop_removals="$automatic"
    local choice
    for choice in "${desktop_choices[@]+"${desktop_choices[@]}"}"; do
        if ! mole_identity_in_list "$choice" "${_review_personal_paths[@]+"${_review_personal_paths[@]}"}" ||
            mole_identity_in_list "$choice" "${_review_selected_paths[@]+"${_review_selected_paths[@]}"}"; then
            desktop_error=selection
            return 1
        fi
        _review_selected_paths+=("$choice")
        desktop_removals=$(append_line "$desktop_removals" "$choice")
    done
    local current_info_hash
    if ! _batch_selected_app_plan_matches "$desktop_path" "$app_identity" "$info_identity" ||
        ! current_info_hash=$(mole_file_sha256 "$desktop_path/Contents/Info.plist") ||
        [[ "$current_info_hash" != "$info_hash" ]]; then
        desktop_error=changed
        return 1
    fi
    desktop_reviewed=true
    export MOLE_UNINSTALL_MODE=1
    log_operation_session_start uninstall || true
    local move_rc=0
    mole_delete "$desktop_path" false "$app_identity" "" "" true || move_rc=$?
    if [[ $move_rc -ne 0 ]]; then
        case "$move_rc" in
            "$MOLE_ERR_APP_RUNNING") desktop_error=running ;;
            "$MOLE_ERR_PROCESS_STATE") desktop_error=processState ;;
        esac
        return 1
    fi
    desktop_error=partial
    [[ ! -e "$desktop_path" && ! -L "$desktop_path" ]] || return 1
    files_cleaned=1
    total_size_cleaned=${_review_app_sizes[0]}
    # Per-file safeguards below verify shared owners again after moving the
    # bundle. Pass the same identities that went into the confirmation token.
    if [[ -n "$desktop_removals" ]]; then
        # The selected bundle has moved. Keep the reviewed JetBrains selector
        # available to the owner check just as the terminal path does.
        local _MOLE_UNINSTALL_SELECTOR_APP="$desktop_path" _MOLE_UNINSTALL_SELECTED_SELECTOR="$selector"
        local expected=0 moved
        while IFS= read -r path; do
            [[ -z "$path" ]] || expected=$((expected + 1))
        done <<< "$desktop_removals"
        moved=$(remove_file_list "$desktop_removals" false "$app_id" "$desktop_path" "$identities") || return 1
        [[ "${moved##*$'\n'}" == "$expected" ]] || return 1
    fi
    return 0
}

desktop_uninstall_main() {
    local desktop_action="${1:-}" desktop_path="${2:-}" desktop_token="${3:-}"
    local desktop_error=failed desktop_reviewed=false desktop_removals=""
    local -a desktop_choices=()
    case "$desktop_action" in
        preview) [[ $# -eq 2 ]] || { echo 'STRATA_UNINSTALL_ERROR selection' >&2; return 1; } ;;
        apply)
            [[ $# -ge 3 && "$desktop_token" =~ ^[0-9a-f]{64}$ ]] || { echo 'STRATA_UNINSTALL_ERROR changed' >&2; return 1; }
            shift 3
            desktop_choices=("$@")
            ;;
        *) echo 'STRATA_UNINSTALL_ERROR selection' >&2; return 1 ;;
    esac
    # Only the inventory's app roots can supply removable apps. macOS can
    # spell the same home with either /var or /private/var. Canonicalize that
    # prefix alone; a symlink below the home must not redirect this operation.
    local parent="${desktop_path%/*}" expected_parent physical_parent home_root
    home_root=$(cd -P "$HOME" && pwd -P) || return 1
    case "$desktop_path" in
        "$HOME"/Applications/*.[aA][pP][pP]) expected_parent="$home_root${parent#"$HOME"}" ;;
        /Applications/*.[aA][pP][pP] | "$home_root"/Applications/*.[aA][pP][pP]) expected_parent="$parent" ;;
        *) echo 'STRATA_UNINSTALL_ERROR protected' >&2; return 1 ;;
    esac
    local app_id name="${desktop_path##*/}"
    physical_parent=$(cd -P "$parent" 2>/dev/null && pwd -P) || physical_parent=""
    if [[ ! -d "$desktop_path" && "$desktop_action" == apply ]]; then
        echo 'STRATA_UNINSTALL_ERROR changed' >&2
        return 1
    fi
    if [[ -L "$desktop_path" || ! -d "$desktop_path" || "$expected_parent" != "$physical_parent" ||
        "$desktop_path" =~ [[:cntrl:]] || "$desktop_path" == *'|'* ]] ||
        uninstall_should_skip_app_path "$desktop_path" ||
        ! app_id=$(uninstall_resolve_eligible_bundle_id "$desktop_path" "") ||
        ! mole_is_reverse_dns_bundle_id "$app_id" ||
        [[ "$app_id" == local.strata.DiskWorkspace ]] ||
        ! MOLE_UNINSTALL_MODE=1 validate_path_for_deletion "$desktop_path" >&2; then
        echo 'STRATA_UNINSTALL_ERROR protected' >&2
        return 1
    fi
    name="${name%.[aA][pP][pP]}"
    if official_uninstaller_vendor "$app_id" "$name" "$desktop_path" >/dev/null; then
        echo 'STRATA_UNINSTALL_ERROR vendor' >&2
        return 1
    fi
    if [[ ! -w "$parent" ]]; then echo 'STRATA_UNINSTALL_ERROR permissions' >&2; return 1; fi

    local MOLE_UNINSTALL_WITH_DATA=0 _MOLE_STRATA_GUI=1
    local -x MOLE_DRY_RUN=0 MOLE_DELETE_MODE=trash MOLE_CURRENT_COMMAND=uninstall
    [[ "$desktop_action" != preview ]] || MOLE_DRY_RUN=1
    local -a selected_apps=("0|$desktop_path|$name|$app_id|0|0|0")
    local rc=0 path
    desktop_review_plan 3>&1 >&2 || rc=$?
    if [[ "$desktop_action" == apply && "$desktop_reviewed" == true ]]; then
        if [[ -e "$desktop_path" || -L "$desktop_path" ]]; then
            rc=1
        else
            while IFS= read -r path; do
                [[ -n "$path" ]] || continue
                if [[ -e "$path" || -L "$path" ]]; then
                    rc=1
                    break
                fi
            done <<< "$desktop_removals"
        fi
    fi
    if [[ $rc -ne 0 || "$desktop_reviewed" != true ]]; then
        echo "STRATA_UNINSTALL_ERROR $desktop_error" >&2
        return 1
    fi
    return 0
}

[[ "${BASH_SOURCE[0]}" != "$0" ]] || desktop_uninstall_main "$@"
