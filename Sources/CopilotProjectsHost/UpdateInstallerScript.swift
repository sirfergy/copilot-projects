extension UpdateInstall {
    /// The installer. The app writes it beside the staged copy and /bin/sh runs it from
    /// there, so the installer itself runs from neither of the bundles it moves.
    static let script = #"""
    #!/bin/sh
    # Installs a verified copy of the app over the installed one, once the app has quit.
    #
    #   installer verify <app>    the signature and Gatekeeper checks, on one copy
    #   installer alone           whether the app, and nothing else, runs as its executable
    #   installer <helper>...     the install; the arguments are the helper apps' executables
    #
    # Every other value is in the environment the app gives it: APP (the installed bundle),
    # MAIN (its executable), APP_PID, STAGED (the verified copy), BACKUP, RESULT (what the
    # app reads afterwards), SESSIONS (the folder of its session servers' sockets), VERSION,
    # REQUIREMENT, the limits in seconds (QUIT_LIMIT, HELPER_LIMIT, SETTLE, START_LIMIT) and
    # the tools (CODESIGN, SPCTL, OPEN).
    set -u
    PATH=/usr/bin:/bin:/usr/sbin:/sbin

    # A valid signature, strict and with nested code, that satisfies the requirement of the
    # app that was running, and Gatekeeper's word that the copy is notarized. Prints why not.
    verify() {
        "$CODESIGN" --verify --deep --strict -R "=$REQUIREMENT" "$1" 2>&1 || return 1
        assessment=$("$SPCTL" --assess --type execute --verbose=2 "$1" 2>&1) || { printf '%s\n' "$assessment"; return 1; }
        case $assessment in
            *"source=Notarized Developer ID"*) ;;
            *) printf '%s\n' "$assessment"; return 1 ;;
        esac
    }

    # The ids of the processes that were started as exactly this path. awk reads the path from
    # its environment: as a variable of awk's, a backslash in it would be taken for an escape.
    running() {
        ps -axww -o pid=,comm= | path="$1" awk '{ pid = $1; sub(/^ *[0-9]+ /, ""); if ($0 == ENVIRON["path"]) print pid }'
    }

    case ${1-} in
        verify) verify "$2"; exit ;;
        # 1 where another copy runs as the executable. 2 where the app itself is not listed
        # under that path: the install could then not tell what runs from the bundle.
        alone) case " $(echo $(running "$MAIN")) " in " $APP_PID ") exit 0 ;; *" $APP_PID "*) exit 1 ;; esac; exit 2 ;;
    esac

    trap '' HUP INT TERM
    # Whatever happens, the copy that was not installed and this script do not stay behind.
    trap 'rm -rf "$STAGED" "$0"; rmdir "$(dirname "$0")" 2>/dev/null' EXIT
    lost=0

    # Whether none of these executables runs, $1 seconds from now at the latest.
    gone() {
        deadline=$(($(date +%s) + $1)); shift
        while :; do
            alive=
            for executable in "$@"; do alive=$alive$(running "$executable"); done
            [ -z "$alive" ] && return 0
            [ "$(date +%s)" -lt "$deadline" ] || return 1
            sleep 0.2
        done
    }

    # The app's session servers: every dtach that has a child of another name and whose
    # command names a socket in the app's sessions folder. Another program's dtach is not one.
    servers() {
        { ps -axww -o pid=,ppid=,comm=; echo; ps -axww -o pid=,command=; } | awk '
            !NF { commands = 1; next }
            !commands { pid = $1; parent[pid] = $2; sub(/^ *[0-9]+ +[0-9]+ /, ""); dtach[pid] = ($0 ~ /(^|\/)dtach$/); next }
            index($0, " " ENVIRON["SESSIONS"] "/") { ours[$1] = 1 }
            END { for (pid in parent) if (!dtach[pid] && dtach[parent[pid]] && ours[parent[pid]]) print parent[pid] }' | sort -un
    }

    # What the app reads afterwards, put in place whole: the app may read it at any moment.
    # A failure writes it before it opens an app.
    report() {
        printf 'status=%s\nversion=%s\nlost=%s\nreason=%s\n' "$1" "$VERSION" "$lost" "$(printf '%s' "$2" | tr '\n' ' ')" > "$RESULT.new" &&
            mv -f "$RESULT.new" "$RESULT"
    }

    # Opens the installed app, and never another copy of it that runs, with the few names every
    # login has for its environment and none of this process's ignored signals.
    open_app() {
        (
            trap - HUP INT TERM
            exec env -i HOME="$HOME" USER="${USER-}" LOGNAME="${LOGNAME-}" SHELL="${SHELL-/bin/zsh}" TMPDIR="${TMPDIR-/tmp}" \
                LANG="${LANG-en_US.UTF-8}" PATH="$PATH" "$OPEN" -n "$APP"
        )
    }

    # a. Wait for the app to quit; it detaches from its sessions first. If it does not quit, touch nothing.
    deadline=$(($(date +%s) + QUIT_LIMIT))
    while kill -0 "$APP_PID" 2>/dev/null; do
        [ "$(date +%s)" -lt "$deadline" ] || { report failed "Copilot Projects did not quit, so nothing was changed."; exit; }
        sleep 0.2
    done

    # b. Send the helper apps TERM and wait for them. None is sent KILL: if one stays, open
    # the app that is there.
    for helper in "$@"; do
        for pid in $(running "$helper"); do kill -TERM "$pid" 2>/dev/null; done
    done
    gone "$HELPER_LIMIT" "$@" || {
        report failed "A helper app of Copilot Projects did not quit, so nothing was changed."; open_app; exit
    }

    # c. Moving the bundle sooner after the app has quit has made macOS force-quit the session servers.
    sleep "$SETTLE"

    # d. The session servers, to count the ones this costs.
    before=$(servers)

    # e. Look again: if the app or a helper runs from the bundle now, touch nothing. If the app
    # itself is not among them, open it again.
    gone 0 "$MAIN" "$@" || {
        report failed "Copilot Projects or one of its helper apps started again before the update could be installed, so nothing was changed."
        [ -n "$(running "$MAIN")" ] || open_app
        exit
    }

    # f. Two renames on one volume. A rename onto an existing directory would move into it,
    # so each is made only where nothing is in its place.
    if [ -e "$BACKUP" ] || ! mv "$APP" "$BACKUP"; then
        report failed "The installed app could not be moved aside, so nothing was changed."; open_app; exit
    fi

    # From here a failure puts the previous version back and opens it, or says where it is
    # kept. A new version that was started, and the helper apps this version knows, are sent
    # TERM first, and a copy that failed is moved aside whole, never deleted where it is.
    restore() {
        reason=$1; shift
        late=$(for executable in "$MAIN" "$@"; do running "$executable"; done)
        for pid in $late; do kill -TERM "$pid" 2>/dev/null; done
        if gone "$HELPER_LIMIT" "$MAIN" "$@" && { [ -z "$late" ] || sleep "$SETTLE"; } &&
            { [ ! -e "$APP" ] || { rm -rf "$STAGED" && mv "$APP" "$STAGED"; }; } && mv "$BACKUP" "$APP"; then
            report failed "$reason The previous version was put back."
            open_app
        else
            report failed "$reason The previous version could not be put back; it is kept at $BACKUP."
        fi
        exit
    }

    [ ! -e "$APP" ] && mv "$STAGED" "$APP" || restore "The new version could not be moved into place." "$@"

    # g. The signature and Gatekeeper checks made before the app quit, again on what is installed.
    why=$(verify "$APP") || restore "The installed copy did not pass its checks: $why." "$@"

    # h. Open the new version and see it run as the installed executable.
    why=$(open_app 2>&1) || restore "The new version could not be opened: $why." "$@"
    deadline=$(($(date +%s) + START_LIMIT))
    until [ -n "$(running "$MAIN")" ]; do
        [ "$(date +%s)" -lt "$deadline" ] || restore "The new version did not start." "$@"
        sleep 0.2
    done

    # i. Count the session servers again; the previous version is no longer needed.
    after=$(servers)
    for pid in $before; do
        case " $(echo $after) " in *" $pid "*) ;; *) lost=$((lost + 1)) ;; esac
    done
    rm -rf "$BACKUP"
    report installed ""

    """#
}
