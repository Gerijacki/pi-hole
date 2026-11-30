#!/usr/bin/env bats
# Tests for theme.sh (pihole theme)

load 'libs/bats-support/load'
load 'libs/bats-assert/load'
load 'libs/bats-file/load'
load 'bats_helper.bash'

# The packages are made by fixtures/themes/make_fixtures.py
FIXTURES="${BATS_TEST_DIRNAME}/fixtures/themes"
THEMES="/etc/pihole/themes"

setup_file() {
    # Install the required dependencies (unzip) and create the pihole user
    run bash -c "
        source /opt/pihole/basic-install.sh
        package_manager_detect
        update_package_cache
        build_dependency_package
        install_dependent_packages
        create_pihole_user
    "
    assert_success
}

setup() {
    # /etc/pihole belongs to the pihole user on an installed system
    mkdir -p /etc/pihole
    chown pihole:pihole /etc/pihole
    # A directory the pihole user can read and write, for the files of the tests
    TEST_DIR="$(mktemp -d /tmp/theme-test.XXXXXX)"
    chmod 777 "${TEST_DIR}"
    mkdir -p "${TEST_DIR}/shim"
}

teardown() {
    rm -rf "${THEMES}" "${TEST_DIR}"
}

# Create an unpacked theme in ${1}, with the stylesheet content in ${2}
make_theme() {
    mkdir -p "${1}"
    printf 'id=demo\nname=Demo\nversion=1.0.0\nbase=dark\n' > "${1}/theme.conf"
    printf '%s\n' "${2:-:root { --ph-main: #123456; \}}" > "${1}/theme.css"
    chmod -R a+rX "${1}"
}

theme() {
    run /opt/pihole/theme.sh "$@"
}

@test "theme.sh accepts a valid theme" {
    make_theme "${TEST_DIR}/ok" ':root { --ph-main: #123456; } /* @import url(https://x.example/a.css); */'
    theme validate "${TEST_DIR}/ok"
    assert_success
    assert_output --partial "is a valid theme"
}

@test "theme.sh accepts a url() to a file of the theme" {
    make_theme "${TEST_DIR}/ok" 'body { background: url("pattern.png"); }'
    printf 'x' > "${TEST_DIR}/ok/pattern.png"
    chmod a+r "${TEST_DIR}/ok/pattern.png"
    theme validate "${TEST_DIR}/ok"
    assert_success
}

@test "theme.sh refuses a stylesheet that loads or hides something from outside" {
    local css reason
    while IFS='|' read -r reason css; do
        rm -rf "${TEST_DIR}/bad"
        make_theme "${TEST_DIR}/bad" "${css}"
        theme validate "${TEST_DIR}/bad"
        assert_failure
        assert_output --partial "${reason}"
    done <<'EOF'
@import|@import url(https://tracker.example/x.css);
@import|@IMPORT "x.css";
://|body { background: url(https://tracker.example/pixel.png); }
//|body { background: url(//tracker.example/pixel.png); }
data:|body { background: url(data:image/png;base64,AAAA); }
not a file inside of the theme|body { background: url(/etc/passwd); }
not a file inside of the theme|body { background: url(../other/pixel.png); }
backslash|body { background: u\72l(x.png); }
expression(|body { width: expression(alert(1)); }
</style|body { } </style><script>alert(1)</script>
image-set(|body { background: image-set("a.png" 1x); }
-moz-binding|body { -moz-binding: url(x.xml); }
EOF
}

@test "theme.sh refuses control characters in a stylesheet" {
    make_theme "${TEST_DIR}/bad"
    printf 'body { color: red; }\000 @import "x";\n' > "${TEST_DIR}/bad/theme.css"
    theme validate "${TEST_DIR}/bad"
    assert_failure
    assert_output --partial "control characters"
}

@test "theme.sh refuses a theme.conf with unknown keys, bad values or a bad id" {
    local conf reason
    while IFS='|' read -r reason conf; do
        make_theme "${TEST_DIR}/bad"
        printf '%b' "${conf}" > "${TEST_DIR}/bad/theme.conf"
        theme validate "${TEST_DIR}/bad"
        assert_failure
        assert_output --partial "${reason}"
    done <<'EOF'
unknown key|id=demo\nname=Demo\nversion=1\nbase=dark\nexec=rm -rf /\n
invalid value|id=demo\nname=$(touch /tmp/x)\nversion=1\nbase=dark\n
invalid value|id=demo\nname=Demo;\nversion=1\nbase=dark\n
invalid id|id=../demo\nname=Demo\nversion=1\nbase=dark\n
invalid id|id=Demo\nname=Demo\nversion=1\nbase=dark\n
"base" is missing|id=demo\nname=Demo\nversion=1\n
base must be|id=demo\nname=Demo\nversion=1\nbase=blue\n
"id" is missing|name=Demo\nversion=1\nbase=dark\n
EOF
}

@test "theme.sh refuses symbolic links, hidden files and file types that are not allowed" {
    make_theme "${TEST_DIR}/a"
    ln -s /etc/passwd "${TEST_DIR}/a/link.css"
    theme validate "${TEST_DIR}/a"
    assert_failure
    assert_output --partial "symbolic links"

    make_theme "${TEST_DIR}/b"
    touch "${TEST_DIR}/b/.hidden"
    theme validate "${TEST_DIR}/b"
    assert_failure
    assert_output --partial "hidden files"

    make_theme "${TEST_DIR}/c"
    touch "${TEST_DIR}/c/logo.svg"
    chmod a+r "${TEST_DIR}/c/logo.svg"
    theme validate "${TEST_DIR}/c"
    assert_failure
    assert_output --partial "SVG is not allowed"

    make_theme "${TEST_DIR}/d"
    touch "${TEST_DIR}/d/run.php"
    chmod a+r "${TEST_DIR}/d/run.php"
    theme validate "${TEST_DIR}/d"
    assert_failure
}

@test "theme.sh installs a package, shows it and removes it" {
    theme install "${FIXTURES}/midnight-demo.zip" --yes
    assert_success
    assert_output --partial "Installed theme midnight-demo"

    # Installed by the pihole user, as plain files that everybody can read
    assert_equal "$(stat -c %U "${THEMES}/midnight-demo/theme.css")" "pihole"
    assert_equal "$(stat -c %a "${THEMES}/midnight-demo/theme.css")" "644"
    assert_equal "$(stat -c %a "${THEMES}/midnight-demo")" "755"
    # No temporary files are left behind
    assert_equal "$(ls -A "${THEMES}" | tr '\n' ' ')" "index.json midnight-demo "
    # The web interface learns about the theme from the index
    run cat "${THEMES}/index.json"
    assert_output --partial "\"id\":\"midnight-demo\",\"name\":\"Midnight Demo\",\"version\":\"1.0.0\""

    theme list
    assert_success
    assert_output --partial "midnight-demo  Midnight Demo 1.0.0 (dark)"

    theme info midnight-demo
    assert_success
    assert_output --partial "license: EUPL-1.2"

    theme validate midnight-demo
    assert_success

    theme remove midnight-demo
    assert_success
    assert_not_exists "${THEMES}/midnight-demo"

    theme list
    assert_output --partial "No community themes installed"
    run cat "${THEMES}/index.json"
    assert_output '{"themes":[]}'
}

@test "theme.sh does not overwrite an installed theme" {
    theme install "${FIXTURES}/midnight-demo.zip" --yes
    assert_success
    echo changed >> "${THEMES}/midnight-demo/theme.css"
    theme install "${FIXTURES}/midnight-demo.zip" --yes
    assert_failure
    assert_output --partial "already installed"
    run grep -c changed "${THEMES}/midnight-demo/theme.css"
    assert_output 1
}

@test "theme.sh needs the hash of the package or --yes" {
    local hash
    hash="$(sha256sum "${FIXTURES}/midnight-demo.zip" | cut -d' ' -f1)"

    theme install "${FIXTURES}/midnight-demo.zip"
    assert_failure
    assert_output --partial "SHA-256 of the package: ${hash}"
    assert_output --partial "Refusing to install"
    assert_not_exists "${THEMES}/midnight-demo"

    theme install "${FIXTURES}/midnight-demo.zip" --sha256 "$(printf '%064d' 0)"
    assert_failure
    assert_output --partial "SHA-256 mismatch"
    assert_not_exists "${THEMES}/midnight-demo"

    theme install "${FIXTURES}/midnight-demo.zip" --sha256 "${hash^^}"
    assert_success
    assert_output --partial "SHA-256 matches"
    assert_exists "${THEMES}/midnight-demo/theme.css"
}

@test "theme.sh refuses a malformed --sha256" {
    theme install "${FIXTURES}/midnight-demo.zip" --sha256 "abc"
    assert_failure
    assert_output --partial "64 hexadecimal characters"
}

@test "theme.sh refuses packages with a path that leaves the theme, a symbolic link or external CSS" {
    local package expected
    for package in traversal:"unsafe path" symlink:"symbolic links" external-css:"@import"; do
        expected="${package#*:}"
        theme install "${FIXTURES}/${package%%:*}.zip" --yes
        assert_failure
        assert_output --partial "${expected}"
        # Nothing was installed, nothing was left behind and nothing escaped
        assert_equal "$(ls -A "${THEMES}")" ""
        assert_not_exists "${THEMES}/escaped.css"
        assert_not_exists "/etc/pihole/escaped.css"
    done
}

@test "theme.sh only downloads over https, with limits" {
    # The shim keeps the arguments and answers with a package
    cat > "${TEST_DIR}/shim/curl" <<EOF
#!/bin/sh
echo "\$*" >> "${TEST_DIR}/curl.log"
while [ "\$#" -gt 0 ]; do
    if [ "\$1" = "--output" ]; then cp "${FIXTURES}/midnight-demo.zip" "\$2"; fi
    shift
done
EOF
    chmod 755 "${TEST_DIR}/shim/curl"
    touch "${TEST_DIR}/curl.log"
    chmod 666 "${TEST_DIR}/curl.log"
    export PATH="${TEST_DIR}/shim:${PATH}"

    theme install "http://themes.example/midnight.zip" --yes
    assert_failure
    assert_output --partial "Only https:// URLs"

    theme install 'https://themes.example/a;rm -rf.zip' --yes
    assert_failure
    assert_output --partial "characters that are not allowed"

    theme install "ftp://themes.example/midnight.zip" --yes
    assert_failure
    assert_equal "$(wc -l < "${TEST_DIR}/curl.log")" 0

    theme install "https://themes.example/midnight.zip" --yes
    assert_success
    assert_output --partial "Installed theme midnight-demo"
    run cat "${TEST_DIR}/curl.log"
    assert_output --partial "--proto =https"
    assert_output --partial "--proto-redir =https"
    assert_output --partial "--max-filesize"
    assert_output --partial "--max-time"
    assert_output --partial "https://themes.example/midnight.zip"
}

@test "theme.sh refuses ids that are not plain names" {
    local id
    for id in "../x" "a/b" ".hidden" "UPPER" "a b" "-rf"; do
        theme remove "${id}"
        assert_failure
    done
    # A symbolic link in the themes directory is not followed
    mkdir -p "${THEMES}" "${TEST_DIR}/target"
    chown pihole:pihole "${THEMES}"
    touch "${TEST_DIR}/target/keep"
    ln -s "${TEST_DIR}/target" "${THEMES}/linked"
    theme remove linked
    assert_failure
    assert_exists "${TEST_DIR}/target/keep"
}

@test "theme.sh changes themes as the pihole user, even when started as root" {
    # An installed theme is owned by pihole although this test runs as root
    theme install "${FIXTURES}/midnight-demo.zip" --yes
    assert_success
    assert_equal "$(stat -c %U "${THEMES}")" "pihole"
}

@test "pihole theme is part of the command line and its help" {
    run /opt/pihole/pihole help
    assert_output --partial "theme               Manage community themes"
    run /opt/pihole/pihole theme --help
    assert_success
    assert_output --partial "Usage: pihole theme <command>"
    run /opt/pihole/pihole theme list
    assert_success
    assert_output --partial "No community themes installed"
}

@test "bash completion knows the theme commands" {
    run bash -c '
        source /etc/.pihole/advanced/bash-completion/pihole.bash
        COMP_WORDS=(pihole theme ""); COMP_CWORD=2
        _pihole
        echo "${COMPREPLY[*]}"
    '
    assert_success
    assert_output "list info validate install remove"
}
