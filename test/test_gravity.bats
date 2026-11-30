#!/usr/bin/env bats
# Gravity tests

load 'libs/bats-support/load'
load 'libs/bats-assert/load'
load 'libs/bats-file/load'
load 'bats_helper.bash'

FTL_BRANCH="development"

TICK="[✓]"
CROSS="[✗]"
INFO="[i]"

# Depending on the curl version, a specific error messages can be returned in case of failure
curlVersion=$(curl --version | awk '{print $2;exit}')

# Compare dotted versions semantically
version_ge() {
    [ "$(printf '%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]
}

if version_ge "${curlVersion}" "8.21.0"; then
    curl821=true
elif version_ge "${curlVersion}" "7.75.0"; then
    curl775=true
fi

# Really old curl versions miss a fix for using --etag-save and --etag-compare together (https://github.com/curl/curl/pull/5180)
# Fixed in curl 7.70.0 - April 29 2020
if version_ge "${curlVersion}" "7.70.0"; then
    curl_etag_support=true
fi

setup_file() {
    # Install required dependencies and create pihole user
    run bash -c "
        source /opt/pihole/basic-install.sh
        package_manager_detect
        update_package_cache
        build_dependency_package
        install_dependent_packages
        create_pihole_user
    "
    assert_success

    # Install pihole-FTL binary
    echo "${FTL_BRANCH}" > /etc/pihole/ftlbranch
    run bash -c "
        source /opt/pihole/basic-install.sh
        funcOutput=\$(get_binary_name)
        binary=\"pihole-FTL\${funcOutput##*pihole-FTL}\"
        theRest=\"\${funcOutput%pihole-FTL*}\"
        FTLdetect \"\${binary}\" \"\${theRest}\"
    "
    assert_success
}

teardown() {
    # Remove gravity database after each test
    rm -f /etc/pihole/gravity.db
}

@test "Gravity creates new database on first run" {
    run bash -c "
        pihole -g
    "
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    assert_line --partial "${INFO} No source list found, or it is empty"
    assert_line --partial "${INFO} Number of gravity domains: 0 (0 unique domains)"
    assert_line --partial "${TICK} Done."
}

@test "Recovery ignores the domains a deleted list leaves in gravity and antigravity" {
    # FTL keeps them until the next gravity run rebuilds both tables
    run bash -c "
        pihole -g > /dev/null &&
        pihole-FTL sqlite3 -ni /etc/pihole/gravity.db \"PRAGMA foreign_keys = OFF; INSERT INTO gravity (domain, adlist_id) VALUES ('orphan.example', 999); INSERT INTO antigravity (domain, adlist_id) VALUES ('orphan.example', 999);\" &&
        pihole -g -r recover
    "
    assert_success
    assert_line --partial "${TICK} Checking foreign keys of existing gravity database (this can take a while) - no errors found"
}

@test "Recovery still reports foreign key violations in other tables" {
    run bash -c "
        pihole -g > /dev/null &&
        pihole-FTL sqlite3 -ni /etc/pihole/gravity.db \"PRAGMA foreign_keys = OFF; INSERT INTO domainlist_by_group (domainlist_id, group_id) VALUES (999, 0);\" &&
        pihole -g -r recover
    "
    assert_line --partial "${CROSS} Checking foreign keys of existing gravity database (this can take a while) - errors found:"
    assert_line --partial "  - domainlist_by_group|"
}

@test "Default adlist is successfully added to gravity database" {
    run bash -c '
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist "https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts"
        pihole -g
    '
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    refute_line --partial "${INFO} No source list found, or it is empty"

    assert_line --partial "${TICK} Status: Retrieval successful"
    assert_line --regexp "Parsed [[:digit:]]+ exact domains and [[:digit:]]+ ABP-style domains.*"

    refute_line --partial "${INFO} Number of gravity domains: 0 (0 unique domains)"
    assert_line --regexp "Number of gravity domains: [[:digit:]]+ \([[:digit:]]+ unique domains\)"
    assert_line --partial "${TICK} Done."
    refute_output --partial "${CROSS}"

    run bash -c "
        pihole -g
    "
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    refute_line --partial "${INFO} No source list found, or it is empty"

    assert_line --partial "${INFO} Target: https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts"
    if [ "${curl_etag_support}" = true ]; then
        assert_line --partial "${TICK} Status: No changes detected"
    else
        assert_line --partial "${TICK} Status: Retrieval successful"
    fi
    assert_line --regexp "Parsed [[:digit:]]+ exact domains and [[:digit:]]+ ABP-style domains.*"

    refute_line --partial "${INFO} Number of gravity domains: 0 (0 unique domains)"
    assert_line --regexp "Number of gravity domains: [[:digit:]]+ \([[:digit:]]+ unique domains\)"
    assert_line --partial "${TICK} Done."
    refute_output --partial "${CROSS}"

}

@test "Local adlist is successfully added to gravity database" {
    run bash -c "
        echo -e 'badsite.com\nadsite.com\n||subdomain.domain.tld^\nstrange..domain..com' > /etc/pihole/localAdlist.txt
    "
    assert_success

    run bash -c "
        cat /etc/pihole/localAdlist.txt
    "
    assert_line --partial "badsite.com"
    assert_line --partial "adsite.com"
    assert_line --partial "||subdomain.domain.tld^"
    assert_line --partial "strange..domain..com"
    run bash -c '
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist "file:///etc/pihole/localAdlist.txt"
        pihole -g
    '
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    refute_line --partial "${INFO} No source list found, or it is empty"

    assert_line --partial "${INFO} Using local file /etc/pihole/localAdlist.txt"
    assert_line --partial "${TICK} Status: Retrieval successful"
    assert_line --partial "${TICK} Parsed 2 exact domains and 1 ABP-style domains (blocking, ignored 1 non-domain entries)"
    refute_output --partial "strange..domain..com"

    assert_line --partial "${INFO} Number of gravity domains: 3 (3 unique domains)"
    assert_line --partial "${TICK} Done."
    refute_output --partial "${CROSS}"
}

@test "Gravity fails to download invalid protocol" {
    run bash -c '
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist "dadfasdfsdafsf.com"
        pihole -g
    '
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    refute_line --partial "${INFO} No source list found, or it is empty"

    assert_line --partial "${CROSS} Status: Invalid protocol specified. Ignoring list."
    assert_line --partial "Ensure your URL starts with a valid protocol like http:// , https:// or file:// ."
    assert_line --partial "${CROSS} Status: Invalid protocol specified. Ignoring list."
    assert_line --partial "${CROSS} List download failed: no cached list available"

    refute_line --regexp "Parsed [[:digit:]]+ exact domains and [[:digit:]]+ ABP-style domains.*"
    refute_line --partial "Sample of non-domain entries:"
    assert_line --partial "${INFO} Number of gravity domains: 0 (0 unique domains)"
    assert_line --partial "${TICK} Done."
}

@test "Gravity fails to download invalid target" {
    run bash -c "
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist '<script>alert(0)</script>'
        pihole -g
    "
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    refute_line --partial "${INFO} No source list found, or it is empty"

    assert_line --partial "${INFO} Target: <script>alert(0)</script>"
    assert_line --partial "${CROSS} Invalid Target"

    refute_line --regexp "Parsed [[:digit:]]+ exact domains and [[:digit:]]+ ABP-style domains.*"
    refute_line --partial "Sample of non-domain entries:"
    assert_line --partial "${INFO} Number of gravity domains: 0 (0 unique domains)"
    assert_line --partial "${TICK} Done."
}

@test "Gravity fails to download non-resolvable host" {
    run bash -c "
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'https://raw.githubusercontent.df'
        pihole -g
    "
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    refute_line --partial "${INFO} No source list found, or it is empty"

    assert_line --partial "${INFO} Target: https://raw.githubusercontent.df"
    if [ "${curl775}" = true ] || [ "${curl821}" = true ]; then
        assert_line --partial "${CROSS} Status: Retrieval failed (exit_code=6 Msg: Could not resolve host: raw.githubusercontent.df"
    else
        assert_line --partial "${CROSS} Status: Retrieval failed (exit_code=6 Msg: No message available. Non supported curl version.)"
    fi

    assert_line --partial "${CROSS} List download failed: no cached list available"

    refute_line --regexp "Parsed [[:digit:]]+ exact domains and [[:digit:]]+ ABP-style domains.*"
    refute_line --partial "Sample of non-domain entries:"
    assert_line --partial "${INFO} Number of gravity domains: 0 (0 unique domains)"
    assert_line --partial "${TICK} Done."
}

@test "Gravity fails to download without host part in URL" {
    run bash -c "
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'http://'
        pihole -g
    "
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    refute_line --partial "${INFO} No source list found, or it is empty"

    assert_line --partial "${INFO} Target: http://"
    assert_line --partial "${CROSS} Status: Retrieval failed (exit_code=3 Msg:"
    assert_line --partial "${CROSS} List download failed: no cached list available"

    refute_line --regexp "Parsed [[:digit:]]+ exact domains and [[:digit:]]+ ABP-style domains.*"
    refute_line --partial "Sample of non-domain entries:"
    assert_line --partial "${INFO} Number of gravity domains: 0 (0 unique domains)"
    assert_line --partial "${TICK} Done."
}

@test "Gravity fails to connect to non-existing host (URL)" {
    run bash -c "
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'http://localhost:81/list'
        pihole -g
    "
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    refute_line --partial "${INFO} No source list found, or it is empty"

    assert_line --partial "${INFO} Target: http://localhost:81/list"
    if [ "${curl821}" = true ]; then
        assert_line --partial "${CROSS} Status: Retrieval failed (exit_code=7 Msg: Failed to connect to localhost:81"
    elif [ "${curl775}" = true ]; then
        assert_line --partial "${CROSS} Status: Retrieval failed (exit_code=7 Msg: Failed to connect to localhost port 81"
    else
        assert_line --partial "${CROSS} Status: Retrieval failed (exit_code=7 Msg: No message available. Non supported curl version.)"
    fi

    assert_line --partial "${CROSS} List download failed: no cached list available"

    refute_line --regexp "Parsed [[:digit:]]+ exact domains and [[:digit:]]+ ABP-style domains.*"
    refute_line --partial "Sample of non-domain entries:"
    assert_line --partial "${INFO} Number of gravity domains: 0 (0 unique domains)"
    assert_line --partial "${TICK} Done."
}

@test "Gravity fails to connect to non-existing host (IP)" {
    run bash -c "
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'http://10.0.0.1/list'
        pihole -g
    "
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    refute_line --partial "${INFO} No source list found, or it is empty"

    assert_line --partial "${INFO} Target: http://10.0.0.1/list"
    assert_line --partial "${CROSS} Status: Retrieval failed (exit_code=28 Msg:"
    assert_line --partial "${CROSS} List download failed: no cached list available"

    refute_line --regexp "Parsed [[:digit:]]+ exact domains and [[:digit:]]+ ABP-style domains.*"
    refute_line --partial "Sample of non-domain entries:"
    assert_line --partial "${INFO} Number of gravity domains: 0 (0 unique domains)"
    assert_line --partial "${TICK} Done."
}

@test "Gravity fails to connect to non-SSL host for HTTPS URL" {
    run bash -c "
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'https://localhost/list'
        pihole -g
    "
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    refute_line --partial "${INFO} No source list found, or it is empty"

    assert_line --partial "${INFO} Target: https://localhost/list"
    assert_line --partial "${CROSS} Status: Retrieval failed"
    assert_line --partial "${CROSS} List download failed: no cached list available"

    refute_line --regexp "Parsed [[:digit:]]+ exact domains and [[:digit:]]+ ABP-style domains.*"
    refute_line --partial "Sample of non-domain entries:"
    assert_line --partial "${INFO} Number of gravity domains: 0 (0 unique domains)"
    assert_line --partial "${TICK} Done."
}


@test "Gravity fails to read file not accessible by pihole user I" {
    assert_file_exists /etc/shadow

    run bash -c "
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'file:///etc/shadow'
        pihole -g
    "
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    refute_line --partial "${INFO} No source list found, or it is empty"

    assert_line --partial "${INFO} Target: file:///etc/shadow"
    assert_line --partial "${CROSS} Cannot read file (current user 'pihole' lacks read permission)"
    assert_line --partial "${CROSS} List download failed: no cached list available"

    refute_line --regexp "Parsed [[:digit:]]+ exact domains and [[:digit:]]+ ABP-style domains.*"
    refute_line --partial "Sample of non-domain entries:"
    assert_line --partial "${INFO} Number of gravity domains: 0 (0 unique domains)"
    assert_line --partial "${TICK} Done."
}


@test "Gravity fails to read file not accessible by pihole user II" {
    assert_file_exists /etc/shadow

    run bash -c "
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'file:/./etc/shadow'
        pihole -g
    "
    assert_success
    assert_line --partial "${INFO} Creating new gravity database"
    refute_line --partial "${INFO} No source list found, or it is empty"

    assert_line --partial "${INFO} Target: file:/./etc/shadow"
    assert_line --partial "${CROSS} Cannot read file (current user 'pihole' lacks read permission)"
    assert_line --partial "${CROSS} List download failed: no cached list available"

    refute_line --regexp "Parsed [[:digit:]]+ exact domains and [[:digit:]]+ ABP-style domains.*"
    refute_line --partial "Sample of non-domain entries:"
    assert_line --partial "${INFO} Number of gravity domains: 0 (0 unique domains)"
    assert_line --partial "${TICK} Done."
}


@test "Gravity reads local file the pihole user was checked against" {
    assert_file_exists /etc/shadow

    run bash -c "
        mkdir -p /lf/a/b /lf/etc
        ln -s /lf/a/b /lf/l
        echo 'decoy.example.com' >/lf/etc/shadow
        chmod 644 /lf/etc/shadow
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'file:///lf/l/../../etc/shadow'
        pihole -g
    "
    assert_success
    assert_line --partial "${INFO} Using local file /lf/l/../../etc/shadow"
    assert_line --partial "${TICK} Status: Retrieval successful"
    assert_line --partial "${TICK} Parsed 1 exact domains and 0 ABP-style domains (blocking, ignored 0 non-domain entries)"
    refute_line --partial "Sample of non-domain entries:"
    assert_line --partial "${INFO} Number of gravity domains: 1 (1 unique domains)"
    assert_line --partial "${TICK} Done."
}

@test "Gravity keeps list changes made while it runs" {
    # The second run waits for the connect timeout of its download, the lists are changed meanwhile
    run bash -c "
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'http://10.0.0.1/list'
        pihole -g >/dev/null
        pihole-FTL sqlite3 /etc/pihole/gravity.db \"INSERT INTO domainlist (type, domain) VALUES (1, 'removed.during.gravity'); UPDATE adlist SET number = 42, status = 0;\"
        pihole -g >/tmp/gravity.out 2>&1 &
        for i in \$(seq 1 100); do grep -q 'Target: http://10.0.0.1/list' /tmp/gravity.out && break; sleep 0.1; done
        pihole-FTL sqlite3 /etc/pihole/gravity.db \"INSERT INTO domainlist (type, domain) VALUES (1, 'added.during.gravity'); DELETE FROM domainlist WHERE domain = 'removed.during.gravity'; INSERT INTO [group] (name) VALUES ('added during gravity'); UPDATE adlist SET comment = 'changed during gravity';\"
        wait
        cat /tmp/gravity.out
        rm -f /tmp/gravity.out
    "
    assert_success
    assert_line --partial "${TICK} Done."
    refute_line --partial "Unable to take over list changes"

    run pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT domain FROM domainlist JOIN domainlist_by_group ON domainlist_id = id;"
    assert_output "added.during.gravity"

    run pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT name FROM [group] WHERE id > 0;"
    assert_output "added during gravity"

    # The comment is taken over, number and status are what this run found
    run pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT comment, number, status FROM adlist;"
    assert_output "changed during gravity|0|4"
}

@test "Gravity does not start while another gravity run holds the lock" {
    # Hold the lock on another file descriptor, like a concurrent gravity run would
    run bash -c "
        touch /etc/pihole/gravity.lock
        chown pihole:pihole /etc/pihole/gravity.lock
        (
            flock -n 9 || exit 99
            pihole -g
        ) 9>>/etc/pihole/gravity.lock
    "
    assert_failure 1
    assert_line --partial "${CROSS} Another gravity run is in progress, not starting a second one"
    refute_line --partial "Neutrino emissions detected"
    assert_file_not_exists /etc/pihole/gravity.db

    # The lock is released once the other run is gone
    run bash -c "
        pihole -g
    "
    assert_success
    assert_line --partial "${TICK} Done."
}

@test "Gravity restores the database from a backup if copying the old data fails" {
    # Create a client with a custom group, keep it in backup no. 1, then break the current database
    run bash -c "
        rm -rf /etc/pihole/gravity_backups
        pihole -g >/dev/null
        pihole-FTL sqlite3 /etc/pihole/gravity.db \"INSERT INTO [group] (name) VALUES ('restore test'); INSERT INTO client (ip) VALUES ('10.1.2.3'); INSERT INTO client_by_group (client_id, group_id) SELECT c.id, g.id FROM client c, [group] g WHERE c.ip = '10.1.2.3' AND g.name = 'restore test';\"
        pihole -g >/dev/null
        pihole-FTL sqlite3 /etc/pihole/gravity.db 'DROP TABLE client_by_group;'
        pihole -g
    "
    assert_success
    assert_line --partial "${CROSS} Unable to copy data from /etc/pihole/gravity.db to /etc/pihole/gravity.db_temp"
    assert_line --partial "${INFO} Attempting to restore previous database from backup no. 1"
    assert_line --partial "${TICK} Successfully restored from backup (/etc/pihole/gravity_backups/gravity.db.1 at"
    assert_line --partial "${TICK} Done."

    run pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT g.name FROM client_by_group cg JOIN client c ON c.id = cg.client_id JOIN [group] g ON g.id = cg.group_id WHERE c.ip = '10.1.2.3' AND g.id > 0;"
    assert_output "restore test"

    run pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT value FROM info WHERE property = 'gravity_restored';"
    refute_output "failed"
    assert_output --regexp "^[0-9]{4}-[0-9]{2}-[0-9]{2} "
}

@test "Gravity tries the next backup if restoring a backup fails" {
    # Keep the client in backups no. 1 and no. 2, then break the current database and backup no. 1
    run bash -c "
        rm -rf /etc/pihole/gravity_backups
        pihole -g >/dev/null
        pihole-FTL sqlite3 /etc/pihole/gravity.db \"INSERT INTO [group] (name) VALUES ('restore test'); INSERT INTO client (ip) VALUES ('10.1.2.3'); INSERT INTO client_by_group (client_id, group_id) SELECT c.id, g.id FROM client c, [group] g WHERE c.ip = '10.1.2.3' AND g.name = 'restore test';\"
        pihole -g >/dev/null
        pihole -g >/dev/null
        pihole-FTL sqlite3 /etc/pihole/gravity.db 'DROP TABLE client_by_group;'
        pihole-FTL sqlite3 /etc/pihole/gravity_backups/gravity.db.1 'DROP TABLE client_by_group;'
        pihole -g
    "
    assert_success
    assert_line --partial "${CROSS} Unable to copy data from /etc/pihole/gravity.db to /etc/pihole/gravity.db_temp"
    assert_line --partial "${INFO} Attempting to restore previous database from backup no. 1"
    assert_line --partial "${CROSS} Unable to copy data from backup no. 1 to /etc/pihole/gravity.db_temp"
    assert_line --partial "${INFO} Attempting to restore previous database from backup no. 2"
    assert_line --partial "${TICK} Successfully restored from backup (/etc/pihole/gravity_backups/gravity.db.2 at"
    assert_line --partial "${TICK} Done."

    run pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT g.name FROM client_by_group cg JOIN client c ON c.id = cg.client_id JOIN [group] g ON g.id = cg.group_id WHERE c.ip = '10.1.2.3' AND g.id > 0;"
    assert_output "restore test"
}

@test "Gravity reports a failed upstream lookup for a blocked list domain" {
    # A fake dig reports the list's domain as blocked (0.0.0.0) and fails the
    # lookup through the upstream server the way the real dig does: error text
    # on stdout and exit code 9
    run bash -c "
        mkdir -p /tmp/fakedig
        printf '%s\n' '#!/bin/bash' \
            'if [[ \"\$1\" == @* ]]; then echo \";; no servers could be reached\"; exit 9; fi' \
            'echo 0.0.0.0' > /tmp/fakedig/dig
        chmod 755 /tmp/fakedig /tmp/fakedig/dig
        source /opt/pihole/utils.sh
        setFTLConfigValue 'dns.upstreams' '[\"192.0.2.1\"]' > /dev/null
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'https://blocked.example.com/list.txt'
        PATH=\"/tmp/fakedig:\${PATH}\" pihole -g
    "
    rm -rf /tmp/fakedig
    assert_success
    assert_line --partial "${CROSS} Status: blocked.example.com is blocked by one of your lists. Using DNS server 192.0.2.1 instead"
    assert_line --partial "${CROSS} Status: Unable to resolve blocked.example.com using DNS server 192.0.2.1"
    refute_line --partial "Retrieval failed"
    refute_line --partial "curl:"
    assert_line --partial "${CROSS} List download failed: no cached list available"
    assert_line --partial "${TICK} Done."
}

@test "Gravity checks only once whether the domain shared by several lists is blocked" {
    # The same fake dig as above, logging every call
    run bash -c "
        mkdir -p /tmp/fakedig
        printf '%s\n' '#!/bin/bash' \
            'echo \"\$*\" >> /tmp/fakedig/calls' \
            'if [[ \"\$1\" == @* ]]; then echo \";; no servers could be reached\"; exit 9; fi' \
            'echo 0.0.0.0' > /tmp/fakedig/dig
        chmod 755 /tmp/fakedig /tmp/fakedig/dig
        # gravity runs as the pihole user, which has to be able to log the calls
        touch /tmp/fakedig/calls
        chmod 666 /tmp/fakedig/calls
        source /opt/pihole/utils.sh
        setFTLConfigValue 'dns.upstreams' '[\"192.0.2.1\"]' > /dev/null
        /opt/pihole/gravity.sh --newdb
        /opt/pihole/gravity.sh --addadlist 'https://blocked.example.com/list1.txt'
        pihole-FTL sqlite3 /etc/pihole/gravity.db \"INSERT INTO adlist (address, enabled) VALUES ('https://blocked.example.com/list2.txt', 1);\"
        PATH=\"/tmp/fakedig:\${PATH}\" pihole -g
    "
    local checks upstream_lookups
    # Checks of the domain itself (the lookups through the upstream server start with @)
    checks="$(grep -c '^blocked.example.com ' /tmp/fakedig/calls)"
    upstream_lookups="$(grep -c '^@192.0.2.1 ' /tmp/fakedig/calls)"
    rm -rf /tmp/fakedig
    assert_success
    # Both lists are reported as blocked, but the domain is only checked once
    assert_equal "$(grep -c "blocked.example.com is blocked by one of your lists" <<<"${output}")" 2
    assert_equal "${checks}" 1
    assert_equal "${upstream_lookups}" 2
}

# A local web server that answers every request after a delay. Each list contains
# one domain named after it. Usage: start_slow_server <delay in seconds>
start_slow_server() {
    cat > /tmp/slowsrv.py <<'PY'
import sys, time
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
delay = float(sys.argv[2])
class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        time.sleep(delay)
        body = ("%s.example\n" % self.path.strip("/").replace(".txt", "")).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass
ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
PY
    python3 /tmp/slowsrv.py 18080 "${1}" > /dev/null 2>&1 3>&- &
    echo $! > /tmp/slowsrv.pid
    # Wait until the server answers
    for _ in $(seq 1 50); do
        (exec 3<>/dev/tcp/127.0.0.1/18080) 2>/dev/null && return 0
        sleep 0.2
    done
    return 1
}

stop_slow_server() {
    kill "$(cat /tmp/slowsrv.pid 2>/dev/null)" 2>/dev/null
    rm -f /tmp/slowsrv.py /tmp/slowsrv.pid
}

# Create a new gravity database with ${1} lists on the local web server
create_local_lists() {
    run bash -c "
        source /opt/pihole/utils.sh
        /opt/pihole/gravity.sh --newdb
        pihole-FTL sqlite3 /etc/pihole/gravity.db \"DELETE FROM adlist;\"
        for n in \$(seq 1 ${1}); do
            pihole-FTL sqlite3 /etc/pihole/gravity.db \"INSERT INTO adlist (address, enabled) VALUES ('http://127.0.0.1:18080/list\${n}.txt', 1);\"
        done
    "
    assert_success
}

# Run gravity with ${1} downloads at the same time, the output goes to ${2} and
# the number of seconds it took to ${3}
run_gravity_with() {
    local start end
    start=$(date +%s.%N)
    GRAVITY_PARALLEL_DOWNLOADS="${1}" pihole -g > "${2}" 2>&1
    end=$(date +%s.%N)
    printf '%s\n' "$(echo "${end} - ${start}" | bc)" > "${3}"
}

@test "Gravity downloads several lists at the same time with the same result" {
    command -v python3 > /dev/null || skip "python3 is not installed in this test image"
    start_slow_server 2
    create_local_lists 6

    run_gravity_with 1 /tmp/gravity-seq.out /tmp/gravity-seq.time
    seq_lists="$(pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT id, status, number FROM adlist ORDER BY id;")"
    seq_domains="$(pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT domain FROM gravity ORDER BY domain;")"

    # The cached lists of the previous run would be reported as unchanged, start over
    rm -rf /etc/pihole/gravity.db /etc/pihole/listsCache
    create_local_lists 6
    run_gravity_with 3 /tmp/gravity-par.out /tmp/gravity-par.time
    par_lists="$(pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT id, status, number FROM adlist ORDER BY id;")"
    par_domains="$(pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT domain FROM gravity ORDER BY domain;")"

    seq_time="$(cat /tmp/gravity-seq.time)"
    par_time="$(cat /tmp/gravity-par.time)"
    echo "sequential: ${seq_time}s, 3 at a time: ${par_time}s" >&3
    stop_slow_server

    # Same lists and domains in the database
    assert_equal "${par_lists}" "${seq_lists}"
    assert_equal "${par_domains}" "${seq_domains}"
    assert_equal "$(grep -c "list[0-9]*.txt" /tmp/gravity-par.out)" 6
    # The targets are shown in the order of the lists
    assert_equal "$(grep -o "list[0-9].txt" /tmp/gravity-par.out | tr '\n' ' ')" "list1.txt list2.txt list3.txt list4.txt list5.txt list6.txt "
    run grep -c "Retrieval successful" /tmp/gravity-par.out
    assert_output 6
    # Six lists of two seconds take at least 12 seconds one after the other
    assert [ "$(echo "${seq_time} > 11" | bc)" = 1 ]
    assert [ "$(echo "${par_time} < ${seq_time} - 4" | bc)" = 1 ]
    rm -f /tmp/gravity-seq.* /tmp/gravity-par.*
}

@test "Gravity leaves nothing behind when it is stopped while lists are downloading" {
    command -v python3 > /dev/null || skip "python3 is not installed in this test image"
    start_slow_server 30
    create_local_lists 4

    # Start gravity and stop it with Ctrl-C once the first download is running
    GRAVITY_PARALLEL_DOWNLOADS=3 pihole -g > /tmp/gravity-int.out 2>&1 3>&- &
    gravity_pid=$!
    for _ in $(seq 1 100); do
        grep -q "Target: http://127.0.0.1:18080/list1.txt" /tmp/gravity-int.out 2>/dev/null && break
        sleep 0.2
    done
    sleep 1
    # Gravity (not the shell that started it) has to get the signal
    pkill -INT -f "/opt/pihole/gravity.sh -g" || kill -INT "${gravity_pid}"
    wait "${gravity_pid}" || true
    sleep 1

    # (the [c] keeps pgrep from matching its own command line)
    run bash -c "ps -eo pid,args | grep '[c]url.*127.0.0.1:18080' || true"
    assert_output ""
    run bash -c "ls /tmp/*.phgpb /tmp/gravity.worker.* 2>/dev/null || true"
    assert_output ""
    # The lock is released: a new run can start
    stop_slow_server
    start_slow_server 0
    run pihole -g
    refute_line --partial "Another gravity run is in progress"
    stop_slow_server
    rm -f /tmp/gravity-int.out
}
